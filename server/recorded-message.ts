// Inbound microphone recordings are a saved WAV attachment plus the
// recognizer's original transcript.  Corrections are annotations on that
// pair; they never rewrite the audio or the original text.

import { z } from "zod";

const WAV_ATTACHMENT = /^\/api\/attachments\/[\w-]+\.wav$/;
const REVIEW_TEXT_MAX = 12_000;
const RECORDING_ENGINE = "apple-on-device" as const;

export type IncomingRecording = {
  path: string;
  mime: "audio/wav";
  transcript: string;
  engine: typeof RECORDING_ENGINE;
};

export type RecordingReview = {
  correction?: string;
  comment?: string;
  updatedAt: number;
};

const scopedReviewText = z.string().refine((value) => value.length <= REVIEW_TEXT_MAX);
const timestamp = z.number().nonnegative().max(Number.MAX_SAFE_INTEGER);
export const scopedRecordingEditSchema = z.strictObject({
  recordingEdit: z.strictObject({
    expectedAt: timestamp,
    expectedPath: z.string().max(256).regex(WAV_ATTACHMENT),
    expectedReview: z.strictObject({
      correction: scopedReviewText.optional(),
      comment: scopedReviewText.optional(),
      updatedAt: timestamp,
    }).optional(),
    correction: scopedReviewText,
    comment: scopedReviewText,
  }),
});

export type ScopedRecordingEdit = z.infer<typeof scopedRecordingEditSchema>;

// Legacy clients may omit either field.
// A malformed scoped edit must never fall back to a legacy patch.
const legacyReviewSchema = z.strictObject({
  correction: scopedReviewText.optional(),
  comment: scopedReviewText.optional(),
}).refine((value) => value.correction !== undefined || value.comment !== undefined);

export const recordingReviewRequestSchema = z.union([scopedRecordingEditSchema, legacyReviewSchema]);
export type RecordingReviewRequest = z.infer<typeof recordingReviewRequestSchema>;

export function sameRecordingReview(current: RecordingReview | undefined, expected: RecordingReview | undefined): boolean {
  if (!current || !expected) return current === expected;
  return current.updatedAt === expected.updatedAt
    && current.correction === expected.correction && current.comment === expected.comment;
}

function reviewText(value: unknown): string | undefined | null {
  if (value === undefined) return undefined;
  if (typeof value !== "string" || value.length > REVIEW_TEXT_MAX) return null;
  return value;
}

/** Accept a client-supplied recording only when it names a saved WAV
 *  attachment and an on-device recognizer transcript. */
export function incomingRecording(value: unknown): IncomingRecording | null {
  if (value === null || typeof value !== "object" || Array.isArray(value)) return null;
  const rec = value as Record<string, unknown>;
  if (typeof rec.path !== "string" || !WAV_ATTACHMENT.test(rec.path)) return null;
  if (rec.mime !== "audio/wav") return null;
  if (typeof rec.transcript !== "string") return null;
  if (rec.engine !== RECORDING_ENGINE) return null;
  return {
    path: rec.path,
    mime: "audio/wav",
    transcript: rec.transcript,
    engine: RECORDING_ENGINE,
  };
}

/** Merge a PATCH body onto an existing review.  Either field may be omitted;
 *  present fields must be text up to 12 000 characters. */
export function recordingReview(
  existing: RecordingReview | undefined,
  body: unknown,
): RecordingReview | null {
  if (body === null || typeof body !== "object" || Array.isArray(body)) return null;
  const rec = body as Record<string, unknown>;
  const correction = reviewText(rec.correction);
  const comment = reviewText(rec.comment);
  if (correction === null || comment === null) return null;
  if (correction === undefined && comment === undefined) return null;
  // Both phone and desktop writes advance the same version, even if a note
  // is changed and immediately changed back within one clock tick.
  const updatedAt = Math.max(Date.now(), Math.floor(existing?.updatedAt ?? -1) + 1);
  if (!Number.isSafeInteger(updatedAt)) return null;
  const next: RecordingReview = { updatedAt };
  const nextCorrection = correction !== undefined ? correction : existing?.correction;
  const nextComment = comment !== undefined ? comment : existing?.comment;
  if (nextCorrection !== undefined) next.correction = nextCorrection;
  if (nextComment !== undefined) next.comment = nextComment;
  return next;
}
