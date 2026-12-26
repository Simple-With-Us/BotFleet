import type { ModelCatalog } from "./contracts.ts";

// Static FALLBACK catalog for the Antigravity driver — never the primary
// source.  readAntigravityModelCatalog() reads the person's own `agy`
// settings first and only lands here when that read fails, and
// mergeLocalInject() layers any host::model routes on top.
//
// Aligned 2026-09-24 with the `agy` build the driver itself documents and was
// measured against, 1.1.26 (see the header of drivers/antigravity.ts).  The
// list below is every model id the driver and its tests name today: the
// `gemini-3.8-flash-high` default, the `gemini-3.8-flash-low` the utility
// path spawns, and the ids antigravityQuotaCatalogId() has to resolve back
// to catalog identities.  The September 18 refresh (PR #485) updated four
// driver catalogs and missed this one, which is how the header came to claim
// 1.1.23 — whoever refreshes the fleet's catalogs next, this file is the
// fifth, and the version in this note moves with it.
export const STATIC_ANTIGRAVITY_MODELS: ModelCatalog = {
  default: "gemini-4-hydrogen-high",
  options: [
    { id: "gemini-4-neon-xhigh", label: "Gemini 4 Neon (XHigh)" },
    { id: "gemini-4-neon-high", label: "Gemini 4 Neon (High)" },
    { id: "gemini-4-neon-medium", label: "Gemini 4 Neon (Medium)" },
    { id: "gemini-4-neon-low", label: "Gemini 4 Neon (Low)" },
    { id: "gemini-4-hydrogen-xhigh", label: "Gemini 4 Hydrogen (XHigh)" },
    { id: "gemini-4-hydrogen-high", label: "Gemini 4 Hydrogen (High)" },
    { id: "gemini-4-hydrogen-medium", label: "Gemini 4 Hydrogen (Medium)" },
    { id: "gemini-4-hydrogen-low", label: "Gemini 4 Hydrogen (Low)" },
    { id: "gemini-2.5-flash-lite", label: "Gemini 2.5 Flash Lite" },
    { id: "claude-opus-5-6-high", label: "Claude Opus 5.6 (High)" },
    { id: "claude-opus-5-6-medium", label: "Claude Opus 5.6 (Medium)" },
    { id: "claude-opus-5-6-low", label: "Claude Opus 5.6 (Low)" },
    { id: "claude-sonnet-5-6-high", label: "Claude Sonnet 5.6 (High)" },
    { id: "claude-sonnet-5-6-medium", label: "Claude Sonnet 5.6 (Medium)" },
    { id: "claude-sonnet-5-6-low", label: "Claude Sonnet 5.6 (Low)" },
    { id: "gpt-oss-120b-medium", label: "GPT-OSS 120B (Medium)" },
  ],
};


/** Match reported names to catalog identities; opaque upstream IDs are not routes. */
/** Utility calls (titles, summaries) ride the catalog's low Flash (Hydrogen). */
export const ANTIGRAVITY_UTILITY_MODEL = "gemini-4-hydrogen-low";

/** Retired ids kept only so quota cooldown reports for them still resolve to
 *  themselves; the active catalog above stays the dispatch set. */
export const LEGACY_ANTIGRAVITY_QUOTA_IDS: ReadonlySet<string> = new Set([
  "gemini-2.5-pro",
  "gemini-2.5-flash",
  "gemini-3.1-pro-high",
  "gemini-3.1-pro-low",
  "gemini-3.6-flash-low",
  "gemini-3.8-flash-high",
  "gemini-3.8-flash-medium",
  "gemini-3.8-flash-low",
  "claude-opus-5-5-high",
  "claude-opus-5-5-medium",
  "claude-opus-5-5-low",
  "claude-sonnet-5-5-high",
  "claude-sonnet-5-5-medium",
  "claude-sonnet-5-5-low",
]);

export function antigravityQuotaCatalogId(model: { modelId: string; label: string }): string | undefined {
  const normalize = (value: string) => value.toLowerCase().replace(/[^a-z0-9]/g, "");
  const id = normalize(model.modelId);
  const label = normalize(model.label);
  const hit = STATIC_ANTIGRAVITY_MODELS.options.find((option) =>
    normalize(option.id) === id || normalize(option.label) === label || normalize(option.id) === label
  )?.id;
  if (hit) return hit;
  for (const legacy of LEGACY_ANTIGRAVITY_QUOTA_IDS) {
    const legacyNorm = normalize(legacy);
    if (legacyNorm === id || legacyNorm === label) return legacy;
  }
  return undefined;
}
