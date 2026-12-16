// MiniMax TTS — the default network voice engine.
//
// One request per utterance, the renderer already prefetches the next clip
// while the current one plays, which gets the same perceived latency as a
// streaming socket without the moving parts. The renderer only ever sees
// opaque mp3 bytes — the API key never leaves this process.
//
// TTS endpoint:       POST https://api.minimax.io/v1/t2a_v2   (sync, ≤10K chars)
// Voice list:         POST https://api.minimax.io/v1/get_voice
// Cloned voice list:  merged into GET /api/tts/voices from local file
// Voice clone:        POST https://api.minimax.io/v1/voice_clone
// File upload:        POST https://api.minimax.io/v1/files/upload
//
// Native contract (not OpenAI-compatible shape):
//   body: { model, text, stream:false, output_format:"hex",
//           voice_setting:{voice_id, speed, vol, pitch},
//           audio_setting:{sample_rate, bitrate, format, channel},
//           language_boost }
//   response: { data:{audio:"<hex>"}, base_resp:{status_code, status_msg} }
// An error response surfaces base_resp.status_msg verbatim.

import {
  fetchProvider,
  PROVIDER_ERROR_MAX_BYTES,
  PROVIDER_MODELS_MAX_BYTES,
  readProviderJson,
} from "../drivers/provider-http.ts";
import { existsSync, readFileSync, writeFileSync, renameSync, mkdirSync } from "node:fs";
import { join } from "node:path";

import { z } from "zod";

import type { Audio, VerifyResult, Voice } from "./types.ts";
import { recordSpeechUsage } from "./usage.ts";
import { dataDir } from "../data-dir.ts";

// ── Re-export shared types ────────────────────────────────────────────────────
export type { Audio, VerifyResult, Voice };

const API = process.env.MINIMAX_API_URL || "https://api.minimax.io";
const MODEL = process.env.MINIMAX_SPEECH_MODEL || "speech-2.8-turbo";
const MAX_CHARS = 10_000;
// Hex uses two response bytes per audio byte. The success limits leave over
// 20 minutes for a full utterance at 320 kbps MP3 or 48 kHz mono 16-bit PCM.
const T2A_MP3_RESPONSE_MAX_BYTES = 96 * 1024 * 1024;
const T2A_PCM_RESPONSE_MAX_BYTES = 256 * 1024 * 1024;

const DATA_DIR = dataDir();
const CLONED_VOICES_FILE = join(DATA_DIR, "tts-cloned-voices.json");
/** The clones MiniMax reported, kept apart from the workspace's own store.
 *
 *  They are not the workspace's to delete, so they do not go in the file the
 *  delete route owns. */
const UPSTREAM_CLONES_FILE = join(DATA_DIR, "tts-upstream-clones.json");

// ── Documented starter voices ────────────────────────────────────────────────
// MiniMax's published T2A HTTP reference lists these English voice IDs.
// The live catalog comes from POST /v1/get_voice for this account.
export const CANNED_VOICES: Voice[] = [
  { id: "English_Graceful_Lady", label: "Graceful Lady", description: "Standard · Female" },
  { id: "English_Insightful_Speaker", label: "Insightful Speaker", description: "Standard · Male" },
  { id: "English_Persuasive_Man", label: "Persuasive Man", description: "Standard · Male" },
  { id: "English_radiant_girl", label: "Radiant Girl", description: "Standard · Female" },
  { id: "English_Lucky_Robot", label: "Lucky Robot", description: "Standard · Playful" },
];

// ── Cloned voice persistence ──────────────────────────────────────────────────

interface ClonedVoiceRecord {
  voiceId: string;
  label: string;
  createdAt: number; // Unix ms
}

function readClonedVoices(): ClonedVoiceRecord[] {
  try {
    if (!existsSync(CLONED_VOICES_FILE)) return [];
    const raw = readFileSync(CLONED_VOICES_FILE, "utf8");
    return JSON.parse(raw) as ClonedVoiceRecord[];
  } catch {
    return [];
  }
}

/** Persist cloned voice records atomically (write → rename) so a concurrent
 * read never sees a partial file.  The file is chmod 600. */
function writeClonedVoices(records: ClonedVoiceRecord[]): void {
  mkdirSync(DATA_DIR, { recursive: true, mode: 0o700 });
  const tmp = `${CLONED_VOICES_FILE}.tmp`;
  writeFileSync(tmp, JSON.stringify(records, null, 2), { mode: 0o600 });
  renameSync(tmp, CLONED_VOICES_FILE);
}

/** The cloned voice ids this workspace knows, kept in memory so a request
 *  does not read the clone store from disk every time.
 *
 *  The store is the answer for a clone made here;  the upstream listing is
 *  the answer for a clone made elsewhere. */
let localClonedVoiceIds = new Set<string>();
let localClonedVoiceIdsLoaded = false;
let upstreamClonedVoiceIds = new Set<string>();
let upstreamClonesLoaded = false;

/** The ids in the local clone store, read once and kept. */
function localClonedIds(): Set<string> {
  if (!localClonedVoiceIdsLoaded) {
    localClonedVoiceIds = new Set(readClonedVoices().map((record) => record.voiceId));
    localClonedVoiceIdsLoaded = true;
  }
  return localClonedVoiceIds;
}

/** List cloned voices as Voice objects, newest first. */
export function listClonedVoices(): Voice[] {
  return readClonedVoices()
    .sort((a, b) => b.createdAt - a.createdAt)
    .map((r) => ({ id: r.voiceId, label: r.label, description: "Custom", cloned: true }));
}

/** The clone ids MiniMax reported, read once and kept. */
function readUpstreamClones(): string[] {
  try {
    if (!existsSync(UPSTREAM_CLONES_FILE)) return [];
    const raw = readFileSync(UPSTREAM_CLONES_FILE, "utf8");
    const parsed = z.array(z.string()).safeParse(JSON.parse(raw));
    return parsed.success ? parsed.data : [];
  } catch {
    return [];
  }
}

/** Keep the clones MiniMax reported.
 *
 *  A clone made elsewhere — in another machine, or before this workspace
 *  existed — is in no local store, so the store alone cannot answer "is this
 *  id a clone" after the process restarts.  Keeping the reported clones means
 *  the answer survives the restart, and the gate that keeps clones out of
 *  the default slot works from the first request rather than from the first
 *  voice listing. */
function rememberUpstreamClones(clones: Voice[]): void {
  const ids = clones.map((clone) => clone.id);
  const known = new Set(readUpstreamClones());
  const missing = ids.filter((id) => !known.has(id));
  // The learned ids are merged with what is already known and with what the
  // file holds, never replaced by it:  a write that failed leaves the file
  // behind, and the clone it knew about is still a clone.
  upstreamClonedVoiceIds = new Set([...upstreamClonedVoiceIds, ...known, ...ids]);
  upstreamClonesLoaded = true;
  if (!missing.length) return;
  try {
    mkdirSync(DATA_DIR, { recursive: true, mode: 0o700 });
    const tmp = `${UPSTREAM_CLONES_FILE}.tmp`;
    writeFileSync(tmp, JSON.stringify([...upstreamClonedVoiceIds], null, 2), { mode: 0o600 });
    renameSync(tmp, UPSTREAM_CLONES_FILE);
  } catch {
    // The in-memory answer still holds for this process.
  }
}

/** True when this id names one of the workspace's cloned voices.
 *
 *  Voice clone is MiniMax-only, so the local store and the upstream listing
 *  are the only places a clone can be. */
export function isClonedVoiceId(voiceId: string | null | undefined): boolean {
  const id = voiceId?.trim();
  if (!id) return false;
  if (upstreamClonedVoiceIds.has(id)) return true;
  if (localClonedIds().has(id)) return true;
  // A clone MiniMax reported before this process started is still a clone.
  if (!upstreamClonesLoaded) {
    upstreamClonedVoiceIds = new Set(readUpstreamClones());
    upstreamClonesLoaded = true;
  }
  return upstreamClonedVoiceIds.has(id);
}

/** Whether this id names a clone that only the upstream listing knows.
 *
 *  A clone made elsewhere — in another machine, or before this workspace
 *  existed — is in no local store, so the local answer is not the whole
 *  answer.  The upstream listing is the answer for it. */
export function isUpstreamClonedVoiceId(voiceId: string): boolean {
  return upstreamClonedVoiceIds.has(voiceId.trim());
}

/** Add a custom voice record by identifier/label. */
export function addCustomVoice(voiceId: string, label?: string): Voice {
  const trimmed = voiceId.trim();
  if (!trimmed) throw new Error("Voice ID is required.");
  const displayLabel = label?.trim() || trimmed;
  const records = readClonedVoices().filter((r) => r.voiceId !== trimmed);
  records.push({ voiceId: trimmed, label: displayLabel, createdAt: Date.now() });
  writeClonedVoices(records);
  // The cached ids follow the store, so the next read is not a disk read.
  localClonedVoiceIds = new Set(records.map((record) => record.voiceId));
  localClonedVoiceIdsLoaded = true;
  return { id: trimmed, label: displayLabel, description: "Custom", cloned: true };
}

/** Delete a custom voice record by identifier. */
export function deleteCustomVoice(voiceId: string): boolean {
  const trimmed = voiceId.trim();
  const records = readClonedVoices();
  const filtered = records.filter((r) => r.voiceId !== trimmed);
  if (filtered.length === records.length) return false;
  writeClonedVoices(filtered);
  localClonedVoiceIds = new Set(filtered.map((record) => record.voiceId));
  localClonedVoiceIdsLoaded = true;
  return true;
}

// ── Voice cloning ─────────────────────────────────────────────────────────────

interface CloneApiResponse {
  voice_id?: string;
  voice_name?: string;
  base_resp?: { status_code: number; status_msg?: string };
}

interface UploadApiResponse {
  file?: { file_id?: string | number };
  file_id?: string | number;
  base_resp?: { status_code: number; status_msg?: string };
}

/** Clone a voice from a ShortAudio clip (10s–5m, MP3/M4A/WAV, ≤20 MB).
 * The `name` parameter becomes the selected voice ID and its picker label.  Throws on any API or I/O error.
 *
 * MiniMax clone flow:
 *   1. POST /v1/files/upload  → file_id
 *   2. POST /v1/voice_clone  → voice_id
 *   3. Persist { voiceId, label, createdAt } to tts-cloned-voices.json */
export async function cloneVoice(
  audioBuffer: Buffer,
  filename: string,
  name: string,
  key: string,
): Promise<Voice> {
  // Validate the voice id before we persist anything.
  const trimmed = name.trim();
  if (!/^[A-Za-z][A-Za-z0-9_-]{6,62}[A-Za-z0-9]$/.test(trimmed)) throw new Error("Voice ID must be 8–64 characters, start with a letter, and contain only letters, numbers, - or _ (not at the end).");
  if (!/\.(mp3|m4a|wav)$/i.test(filename)) throw new Error("Use MP3, M4A or WAV audio.");
  if (audioBuffer.byteLength > 20 * 1024 * 1024) throw new Error("Audio clip must be 20 MB or less.");

  // Step 1 — upload the audio clip.
  const form = new FormData();
  const lowerName = filename.toLowerCase();
  const file = new File([new Uint8Array(audioBuffer)], filename, {
    type: lowerName.endsWith(".wav") ? "audio/wav" : lowerName.endsWith(".m4a") ? "audio/mp4" : "audio/mpeg",
  });
  form.append("file", file);
  form.append("purpose", "voice_clone");

  let uploadRes: UploadApiResponse | null = null;
  try {
    const res = await fetchProvider(`${API}/v1/files/upload`, {
      method: "POST",
      headers: { authorization: `Bearer ${key}` },
      body: form,
      signal: AbortSignal.timeout(60_000),
    });
    uploadRes = (await safeJson(res)) as UploadApiResponse | null;
    if (!res.ok || uploadRes?.base_resp?.status_code !== 0) {
      throw new Error(upstreamMessage(res.status, "uploading audio clip", uploadRes));
    }
  } catch (e) {
    if (e instanceof Error && !e.message.includes("reached")) {
      throw e;
    }
    throw new Error("Couldn't reach MiniMax to upload the audio clip — check your connection.");
  }

  const fileId = uploadRes?.file?.file_id ?? uploadRes?.file_id;
  if (!fileId) throw new Error("MiniMax returned no file_id after upload.");

  // Step 2 — trigger the clone.
  let cloneRes: CloneApiResponse | null = null;
  try {
    const res = await fetchProvider(`${API}/v1/voice_clone`, {
      method: "POST",
      headers: {
        authorization: `Bearer ${key}`,
        "content-type": "application/json",
      },
      body: JSON.stringify({
        file_id: fileId,
        voice_id: trimmed,
        model: MODEL,
        need_noise_reduction: false,
        need_volume_normalization: true,
      }),
      signal: AbortSignal.timeout(120_000),
    });
    cloneRes = (await safeJson(res)) as CloneApiResponse | null;
    if (!res.ok || cloneRes?.base_resp?.status_code !== 0) {
      throw new Error(upstreamMessage(res.status, "cloning voice", cloneRes));
    }
  } catch (e) {
    if (e instanceof Error && !e.message.includes("reached")) {
      throw e;
    }
    throw new Error("Couldn't reach MiniMax to clone the voice — check your connection.");
  }

  const voiceId = cloneRes?.voice_id || trimmed;

  // Step 3 — persist locally.
  const records = readClonedVoices();
  records.push({ voiceId, label: trimmed, createdAt: Date.now() });
  writeClonedVoices(records);
  // The cached ids follow the store, so the gate that keeps clones out of the
  // default slot knows about this clone at once.
  localClonedVoiceIds = new Set(records.map((record) => record.voiceId));
  localClonedVoiceIdsLoaded = true;

  return { id: voiceId, label: trimmed };
}

// ── Helpers ───────────────────────────────────────────────────────────────────

interface BaseResponse {
  status_code: number;
  status_msg?: string;
}

async function safeJson(res: Response, maxSuccessBytes = PROVIDER_MODELS_MAX_BYTES): Promise<unknown> {
  return readProviderJson(res, res.ok ? maxSuccessBytes : PROVIDER_ERROR_MAX_BYTES).catch(() => null);
}

/** Pull the human-readable error out of a MiniMax response. */
function upstreamMessage(status: number, what: string, body: unknown): string {
  const theirs =
    (typeof (body as any)?.base_resp?.status_msg === "string"
      ? (body as any).base_resp.status_msg.trim()
      : "") ||
    (typeof (body as any)?.message === "string" ? (body as any).message.trim() : "") ||
    "";
  if (status === 401 || status === 403) {
    return theirs
      ? `MiniMax rejected that key: ${theirs}`
      : "MiniMax rejected that key. Get a fresh one from platform.minimax.io/user/basic-information/interface-key.";
  }
  if (status === 429) return theirs || "MiniMax is rate-limiting this account — wait a moment and try again.";
  if (status === 402) return theirs || "MiniMax says this account is out of credit.";
  return theirs ? `${what} failed: ${theirs}` : `${what} failed (${status})`;
}

// ── verifyKey ────────────────────────────────────────────────────────────────

/** Check a key before we store it: a rejected credential must fail at the
 * paste, not hours later in another panel with nothing to act on.
 *
 * We probe /v1/get_voice — it returns the account catalog, so a successful
 * response also confirms the voice-list permission. */
export async function verifyKey(key: string): Promise<VerifyResult> {
  try {
    const res = await fetchProvider(`${API}/v1/get_voice`, {
      method: "POST",
      headers: { authorization: `Bearer ${key}`, "content-type": "application/json" },
      body: JSON.stringify({ voice_type: "all" }),
      signal: AbortSignal.timeout(20_000),
    });
    const raw = await safeJson(res);
    const parsed = voiceListResponseSchema.safeParse(raw);
    const body = parsed.success ? parsed.data : null;
    if (res.ok && body?.base_resp?.status_code === 0) return { ok: true };
    return { ok: false, message: upstreamMessage(res.status, "checking that key", body) };
  } catch {
    return { ok: false, message: "Couldn't reach MiniMax to check that key — check your connection." };
  }
}

/** One voice as MiniMax lists it. */
const voiceListItemSchema = z
  .object({
    voice_id: z.string().optional(),
    voice_name: z.string().optional(),
    description: z.array(z.string()).optional(),
  })
  .passthrough();

/** The entries of one list that can be read.
 *
 *  A malformed entry drops itself and the rest of the list survives:  one
 *  unreadable voice must not empty the picker. */
function readableVoices(items: unknown[]): z.infer<typeof voiceListItemSchema>[] {
  return items.flatMap((item) => {
    const parsed = voiceListItemSchema.safeParse(item);
    return parsed.success ? [parsed.data] : [];
  });
}

/** The voice listing as MiniMax returns it.
 *
 *  The list is upstream output, so it is parsed before anything reads it:  a
 *  malformed entry drops itself and never reaches the clone classification
 *  or the picker. */
const voiceListResponseSchema = z
  .object({
    system_voice: z.array(z.unknown()).optional().catch([]),
    voice_cloning: z.array(z.unknown()).optional().catch([]),
    voice_generation: z.array(z.unknown()).optional().catch([]),
    base_resp: z
      .object({
        status_code: z.number().optional(),
        status_msg: z.string().optional(),
      })
      .passthrough()
      .optional(),
  })
  .passthrough();

/** Get Voice accepts POST /v1/get_voice with voice_type: all. Recently cloned
 * voices may not be listed upstream until first synthesis, so merge local
 * records too. The documented starter voices remain available offline. */
export async function listVoices(key: string): Promise<Voice[]> {
  const res = await fetchProvider(`${API}/v1/get_voice`, {
    method: "POST",
    headers: { authorization: `Bearer ${key}`, "content-type": "application/json" },
    body: JSON.stringify({ voice_type: "all" }),
    signal: AbortSignal.timeout(20_000),
  });
  const raw = await safeJson(res);
  const parsed = voiceListResponseSchema.safeParse(raw);
  const body = parsed.success ? parsed.data : null;
  if (!res.ok || !body || body.base_resp?.status_code !== 0) {
    throw new Error(upstreamMessage(res.status, "listing voices", body));
  }
  // Only the cloning list holds clones:  a system voice and a generated
  // voice are not one, and the clone gate has to tell them apart.
  const upstream = [
    ...readableVoices(body?.system_voice ?? []).map((v) => ({ voice: v, cloned: false })),
    ...readableVoices(body?.voice_cloning ?? []).map((v) => ({ voice: v, cloned: true })),
    ...readableVoices(body?.voice_generation ?? []).map((v) => ({ voice: v, cloned: false })),
  ].map(({ voice: v, cloned }): Voice => {
    const listed: Voice = {
      id: String(v.voice_id ?? ""),
      label: String(v.voice_name ?? v.voice_id ?? "Voice"),
      description: v.description?.join(" · ") || undefined,
    };
    // Only the cloning list holds clones, and the gate that keeps a clone
    // out of the default slot has to be able to see that.
    if (cloned) listed.cloned = true;
    return listed;
  }).filter((v) => v.id);
  rememberUpstreamClones(upstream.filter((v) => v.cloned));
  const catalog = [...listClonedVoices(), ...upstream, ...CANNED_VOICES];
  return catalog.filter((voice, index) => catalog.findIndex((other) => other.id === voice.id) === index);
}

export interface SynthesizeOptions {
  voiceId: string;
  /** Voice id can be a system voice_id OR a cloned voice_id. */
  speed?: number;
  vol?: number;
  pitch?: number;
  format?: "mp3" | "pcm" | "flac";
  sampleRate?: number;
  bitrate?: number;
  languageBoost?: string;
}

interface T2AResponse {
  data?: { audio?: string; status?: number };
  extra_info?: { audio_format?: string; audio_length?: number; usage_characters?: number };
  base_resp?: BaseResponse;
}

/**
 * MiniMax TTS acoustic model (t2a_v2) drops pauses on em-dashes, en-dashes,
 * and isolated hyphens, slurring words together without breaths.  Deterministically
 * normalize dashes to natural pauses (comma/space) and clean up ellipses.
 */
export function sanitizeForTTS(text: string): string {
  if (!text) return "";
  return sanitizeForTTSLine(text);
}

/** Acoustic dash/ellipsis cleanup on one line (no newline folding). */
function sanitizeForTTSLine(text: string): string {
  if (!text) return "";
  return text
    // Collapse whitespace runs first to prevent regex backtracking on long runs
    .replace(/\s+/g, " ")
    // Replace em-dashes (—) and en-dashes (–) with a comma and space for natural breathing pause
    .replace(/ ?[—–] ?/g, ", ")
    // Replace floating/isolated hyphens (" - ") with a comma and space, but
    // keep the operator in "5 - 3 = 2" — a minus sign between two numbers is
    // arithmetic, not a clause dash, and reads as "five, three" otherwise
    .replace(
      /(\S) - (?=(\S))/g,
      (_m, before: string, after: string) =>
        (/\d/.test(before) && /\d/.test(after)) ? `${before} - ` : `${before}, `,
    )
    // Replace ellipses (ASCII "..." and the Unicode "…") with a single period
    .replace(/(?:\.{2,}|…+)/g, ".")
    // Clean up multiple consecutive commas or comma-periods
    .replace(/,\s*,+/g, ",")
    .replace(/,\s*\./g, ".")
    .replace(/\.\s*,/g, ".")
    // Clean up multiple spaces
    .replace(/[ \t]+/g, " ")
    .trim();
}

/** Like {@link sanitizeForTTS}, but keeps `\n` so `speakable()` / `toUtterances()`
 * can still turn headings and lists into separate sentences before clip split. */
export function sanitizeForTTSByLine(text: string): string {
  if (!text) return "";
  if (!text.includes("\n")) return sanitizeForTTS(text);
  return text
    .split("\n")
    .map((line) => sanitizeForTTSLine(line))
    .join("\n");
}

/** Synthesize one utterance to mp3 bytes.  Throws if MiniMax returns a
 * non-zero status_code or the audio payload is empty. */
export async function synthesize(
  text: string,
  voiceId: string,
  key: string,
  options: SynthesizeOptions = { voiceId: "" },
): Promise<Audio> {
  const trimmed = sanitizeForTTS(text);
  if (!trimmed || !/[\p{L}\p{N}]/u.test(trimmed)) return { bytes: new Uint8Array(), mime: "audio/mpeg" };
  if (trimmed.length > MAX_CHARS) {
    throw new Error(`utterance is ${trimmed.length} chars; MiniMax accepts at most ${MAX_CHARS} per request`);
  }
  const body = {
    model: MODEL,
    text: trimmed,
    stream: false,
    output_format: "hex",
    voice_setting: {
      voice_id: voiceId,
      speed: options.speed ?? 1.0,
      vol: options.vol ?? 1.0,
      pitch: options.pitch ?? 0,
    },
    audio_setting: {
      sample_rate: options.sampleRate ?? 24_000,
      bitrate: options.bitrate ?? 64_000,
      format: options.format ?? "mp3",
      channel: 1,
    },
    language_boost: options.languageBoost ?? "auto",
  };
  const res = await fetchProvider(`${API}/v1/t2a_v2`, {
    method: "POST",
    headers: { authorization: `Bearer ${key}`, "content-type": "application/json" },
    body: JSON.stringify(body),
    signal: AbortSignal.timeout(60_000),
  }).catch(() => {
    throw new Error("Couldn't reach MiniMax to speak — check your connection.");
  });
  const maxBytes = body.audio_setting.format === "mp3" ? T2A_MP3_RESPONSE_MAX_BYTES : T2A_PCM_RESPONSE_MAX_BYTES;
  const parsed = (await safeJson(res, maxBytes)) as T2AResponse | null;
  if (!res.ok || parsed?.base_resp?.status_code !== 0 || !parsed.data?.audio) {
    throw new Error(upstreamMessage(res.status, "speaking", parsed));
  }
  // output_format "hex" — decode each pair of hex chars into a byte.
  const hex = parsed.data.audio;
  if (hex.length % 2 !== 0) {
    throw new Error("MiniMax returned odd-length hex audio");
  }
  const bytes = Buffer.from(hex, "hex");
  if (bytes.length * 2 !== hex.length) {
    throw new Error("MiniMax returned invalid hex audio");
  }
  const format = parsed.extra_info?.audio_format ?? body.audio_setting.format;
  const mime = format === "wav" ? "audio/wav" : format === "pcm" ? "audio/pcm" : "audio/mpeg";
  if (bytes.length) recordSpeechUsage("minimax", parsed.extra_info?.usage_characters ?? trimmed.length,
    Number.isSafeInteger(parsed.extra_info?.usage_characters) ? "provider" : "submitted", { service: MODEL });
  return { bytes, mime };
}
