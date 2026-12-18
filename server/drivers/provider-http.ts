import type { JsonValue } from "../schema.ts";

export const PROVIDER_MODELS_MAX_BYTES = 2 * 1024 * 1024;
export const PROVIDER_COMPLETION_MAX_BYTES = 16 * 1024 * 1024;
export const PROVIDER_ERROR_MAX_BYTES = 64 * 1024;
export const PROVIDER_SSE_FRAME_MAX_BYTES = 2 * 1024 * 1024;

interface ProviderResponse {
  status: number;
  body: { cancel(): Promise<void> } | null;
}

export class ProviderResponseTooLargeError extends Error {
  constructor() {
    super("Provider response is too large");
    this.name = "ProviderResponseTooLargeError";
  }
}

export class ProviderRedirectError extends Error {
  readonly status: number;

  constructor(status: number) {
    super(`Provider redirect refused (HTTP ${status})`);
    this.name = "ProviderRedirectError";
    this.status = status;
  }
}

export function cancelProviderBody(response: Pick<ProviderResponse, "body">): void {
  void response.body?.cancel().catch(() => undefined);
}

/** Also accepts the original response from the custom Undici dispatcher. */
export function requireDirectProviderResponse<T extends ProviderResponse>(response: T): T {
  if (response.status >= 300 && response.status < 400) {
    cancelProviderBody(response);
    throw new ProviderRedirectError(response.status);
  }
  return response;
}

export async function fetchProvider(
  url: string | URL,
  init: RequestInit = {},
  fetcher: typeof fetch = globalThis.fetch,
): Promise<Response> {
  const response = await fetcher(url, { ...init, redirect: "manual" });
  return requireDirectProviderResponse(response);
}

export async function readProviderText(response: Response, maxBytes: number): Promise<string> {
  const reader = response.body?.getReader();
  if (!reader) return "";

  const decoder = new TextDecoder();
  let bytes = 0;
  let text = "";
  try {
    for (;;) {
      const { value, done } = await reader.read();
      if (done) return text + decoder.decode();
      bytes += value.byteLength;
      if (bytes > maxBytes) throw new ProviderResponseTooLargeError();
      text += decoder.decode(value, { stream: true });
    }
  } finally {
    void reader.cancel().catch(() => undefined);
    reader.releaseLock();
  }
}

export async function readProviderJson(response: Response, maxBytes: number): Promise<JsonValue> {
  return JSON.parse(await readProviderText(response, maxBytes));
}

/** Read an unlimited number of individually bounded SSE lines while retaining
 *  byte progress and the caller's idle deadline. */
export async function readProviderSseLines(
  body: ReadableStream<Uint8Array> | null,
  onLine: (line: string) => void,
  onChunk?: () => void,
  readChunk = (reader: ReadableStreamDefaultReader<Uint8Array>) => reader.read(),
): Promise<void> {
  if (!body) throw new Error("Provider returned no streaming response body");
  const reader = body.getReader();
  const decoder = new TextDecoder();
  let line = "";
  let lineBytes = 0;
  try {
    for (;;) {
      const { value, done } = await readChunk(reader);
      if (done) {
        const lastLine = (line + decoder.decode()).trim();
        if (lastLine) onLine(lastLine);
        return;
      }

      onChunk?.();
      let offset = 0;
      while (offset < value.length) {
        const newline = value.indexOf(10, offset);
        const end = newline === -1 ? value.length : newline;
        lineBytes += end - offset;
        if (lineBytes > PROVIDER_SSE_FRAME_MAX_BYTES) {
          throw new Error("Provider stream frame is too large");
        }

        line += decoder.decode(value.subarray(offset, end), { stream: newline === -1 });
        if (newline === -1) break;
        onLine(line.trim());
        line = "";
        lineBytes = 0;
        offset = end + 1;
      }
    }
  } finally {
    void reader.cancel().catch(() => undefined);
    reader.releaseLock();
  }
}
