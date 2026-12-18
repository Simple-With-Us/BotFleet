import { z } from "zod";
import { cancelProviderBody, ProviderResponseTooLargeError, readProviderJson } from "./drivers/provider-http.ts";
import type { ProjectProfile } from "./project-scout.ts";

export const BOT_DIRECTORY_URL = "https://botdirectory.ai";
export const BOT_DIRECTORY_API_URL = "https://api.botdirectory.ai/api/bots";

const MAX_DIRECTORY_BYTES = 1_000_000;
const MAX_DIRECTORY_BOTS = 200;

export interface DirectoryBot {
  slug: string;
  name: string;
  category: string;
  integrations: string[];
  /** the community-written setup prompt — shown to the human, and only ever
   * imported as a bot description through the same persona-only boundary as
   * any shared team file */
  prompt: string;
  detailUrl: string;
}

export interface MatchedDirectoryBot extends DirectoryBot {
  /** the profile terms this bot matched on, for the human reviewing it */
  matched: string[];
}

type Fetcher = typeof fetch;

const DIRECTORY_TOO_LARGE = "The bot directory response is too large";

export const BotDirectoryResponseSchema = z.looseObject({
  version: z.literal(1),
  // Bound the work before copying an array of untrusted submissions.
  bots: z.preprocess(
    (items) => Array.isArray(items) ? items.slice(0, MAX_DIRECTORY_BOTS) : items,
    z.array(z.unknown()),
  ),
});
export type BotDirectoryResponse = z.infer<typeof BotDirectoryResponseSchema>;

const directoryText = (limit: number) => z.string().trim().min(1).max(limit);
const directoryEntry = z.object({
  slug: directoryText(100).regex(/^[a-z0-9][a-z0-9-]*$/),
  name: directoryText(100),
  prompt: directoryText(4_000),
  detailUrl: directoryText(300).startsWith(`${BOT_DIRECTORY_URL}/`),
  category: directoryText(80).catch("").default(""),
  integrations: z.unknown().transform((items) => {
    const names: string[] = [];
    if (Array.isArray(items)) {
      for (const item of items) {
        if (typeof item !== "string") continue;
        const name = item.trim();
        if (name && name.length <= 80) names.push(name);
        if (names.length === 20) break;
      }
    }
    return names;
  }).default([]),
});

function directoryBots(response: BotDirectoryResponse): DirectoryBot[] {
  const bots: DirectoryBot[] = [];
  const seen = new Set<string>();
  for (const raw of response.bots) {
    const entry = directoryEntry.safeParse(raw);
    if (!entry.success || seen.has(entry.data.slug)) continue;
    seen.add(entry.data.slug);
    bots.push(entry.data);
  }
  return bots;
}

/** One bad submission should leave the rest of the community directory usable. */
export function parseBotDirectory(value: unknown): DirectoryBot[] {
  const response = BotDirectoryResponseSchema.safeParse(value);
  if (!response.success) throw new Error("The bot directory response is not supported");
  return directoryBots(response.data);
}

export async function fetchBotDirectory(fetcher: Fetcher = fetch): Promise<DirectoryBot[]> {
  const response = await fetcher(BOT_DIRECTORY_API_URL, {
    headers: { accept: "application/json" },
    redirect: "error",
    signal: AbortSignal.timeout(10_000),
  });
  if (!response.ok) {
    cancelProviderBody(response);
    throw new Error(`The bot directory returned HTTP ${response.status}`);
  }
  if (Number(response.headers.get("content-length")) > MAX_DIRECTORY_BYTES) {
    cancelProviderBody(response);
    throw new Error(DIRECTORY_TOO_LARGE);
  }
  // The shared reader also limits unannounced bytes and decodes split UTF-8 markers.
  try {
    return parseBotDirectory(await readProviderJson(response, MAX_DIRECTORY_BYTES));
  } catch (error) {
    if (error instanceof ProviderResponseTooLargeError) throw new Error(DIRECTORY_TOO_LARGE, { cause: error });
    throw error;
  }
}

/** Rank directory bots against a scouted project: overlap between the
 * project's stacks/summary words and a bot's name, category and
 * integrations. Purely lexical on purpose — deterministic, explainable,
 * and honest about being a hint rather than a verdict. */
// Words that appear in nearly every project blurb and would match nearly
// every directory entry. A match on one of these is noise, not affinity —
// measured live: "Your own team of AI bots" matched a home-value tracker
// purely on "your".
const STOPWORDS = new Set([
  "your", "with", "that", "this", "from", "have", "what", "when", "where", "will",
  "them", "then", "than", "only", "also", "into", "over", "about", "after", "before",
  "every", "some", "most", "much", "many", "very", "just", "like", "each", "other",
  "their", "there", "these", "those", "using", "based", "open", "free", "fast",
  "simple", "easy", "apps", "tool", "tools", "project", "team", "chat", "bots",
]);

export function matchDirectoryBots(
  profile: ProjectProfile,
  bots: DirectoryBot[],
  limit = 5,
): MatchedDirectoryBot[] {
  const terms = new Set<string>();
  for (const stack of profile.stacks) {
    const term = stack.toLowerCase();
    // a two- or three-letter stack ("go", "php") substring-matches half the
    // directory — "google", "django", "logo" are not Go affinity
    if (term.length >= 4) terms.add(term);
  }
  for (const signal of profile.signals) terms.add(signal.role);
  // "." and "#" stay word-internal for the likes of next.js and C#, but a
  // sentence-final "payments." must still match "Payments"
  for (const raw of `${profile.name} ${profile.summary}`.toLowerCase().split(/[^a-z0-9+.#-]+/)) {
    const word = raw.replace(/^[.#+-]+|[.#+-]+$/g, "");
    if (word.length >= 4 && !STOPWORDS.has(word)) terms.add(word);
  }

  const scored = bots.flatMap((bot) => {
    const haystackParts = [bot.name, bot.category, ...bot.integrations].map((part) => part.toLowerCase());
    const matched = [...terms].filter((term) => haystackParts.some((part) => part.includes(term)));
    return matched.length > 0 ? [{ ...bot, matched }] : [];
  });
  return scored.sort((a, b) => b.matched.length - a.matched.length).slice(0, limit);
}
