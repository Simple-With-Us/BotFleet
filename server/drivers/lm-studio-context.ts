import { z } from "zod";
import { cancelProviderBody, fetchProvider, PROVIDER_MODELS_MAX_BYTES, readProviderJson } from "./provider-http.ts";

export const LmStudioContextLengthSchema = z.number().int().positive().optional().catch(undefined);
const ModelIdSchema = z.string().min(1);
// LM Studio can extend either metadata format independently. Preserve
// vendor fields throughout the response and use only typed fields below.
const V0ModelSchema = z.looseObject({
  id: ModelIdSchema,
  max_context_length: LmStudioContextLengthSchema,
  state: z.string().optional(),
  loaded: z.boolean().optional(),
});
const LoadedInstanceSchema = z.looseObject({
  id: ModelIdSchema,
  config: z.looseObject({ context_length: LmStudioContextLengthSchema }),
});
const V1ModelSchema = z.looseObject({
  key: ModelIdSchema,
  max_context_length: LmStudioContextLengthSchema,
  loaded_instances: z.array(LoadedInstanceSchema.optional().catch(undefined)).catch([]),
});
export const LmStudioModelListSchema = z.looseObject({
  data: z.array(V0ModelSchema).optional(),
  models: z.array(V1ModelSchema).optional(),
}).refine((value) => value.data !== undefined || value.models !== undefined);
export type LmStudioModelList = z.infer<typeof LmStudioModelListSchema>;

/** v0 gives a model's maximum. v1 also gives the configured window of each
 * loaded instance, which can be much smaller than the model maximum. */
export function lmStudioContextWindows(payload: LmStudioModelList): Map<string, number> {
  const result = new Map<string, number>();
  const remember = (id: string, length: number | undefined) => {
    if (length === undefined) return;
    result.set(id, Math.min(result.get(id) ?? length, length));
  };
  for (const model of payload.data ?? []) {
    remember(model.id, model.max_context_length);
  }
  for (const model of payload.models ?? []) {
    const max = model.max_context_length;
    let minimumLoaded: number | undefined;
    for (const instance of model.loaded_instances) {
      const length = instance?.config.context_length;
      if (!instance || length === undefined) continue;
      const configured = Math.min(max ?? length, length);
      remember(instance.id, configured);
      minimumLoaded = Math.min(minimumLoaded ?? configured, configured);
    }
    // When the base key is itself a loaded instance, its exact setting
    // wins. Otherwise the key can resolve to any loaded variant.
    if (!result.has(model.key)) remember(model.key, minimumLoaded ?? max);
  }
  return result;
}

/** Probe native metadata only on the usual local LM Studio listener. Keep
 * the credential on the already configured origin, with no redirects. */
export async function fetchLmStudioContextWindows(baseUrl: URL, apiKey: string, signal: AbortSignal): Promise<Map<string, number>> {
  const headers = new Headers();
  if (apiKey) headers.set("authorization", `Bearer ${apiKey}`);
  for (const path of ["/api/v1/models", "/api/v0/models"]) {
    try {
      const response = await fetchProvider(new URL(path, baseUrl.origin), { headers, signal });
      if (!response.ok) {
        cancelProviderBody(response);
        // A missing v1 endpoint is expected on 0.3.x. Other refusals should
        // not provoke a second authenticated request to the same server.
        if (response.status === 404 || response.status === 405) continue;
        break;
      }
      const parsed = LmStudioModelListSchema.safeParse(await readProviderJson(response, PROVIDER_MODELS_MAX_BYTES));
      if (!parsed.success) break;
      const windows = lmStudioContextWindows(parsed.data);
      if (windows.size > 0) return windows;
    } catch {
      break;
    }
  }
  return new Map();
}
