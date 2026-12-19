import { afterEach, describe, expect, it, vi } from "vitest";

import { incomingRecording, recordingReview, recordingReviewRequestSchema, sameRecordingReview, scopedRecordingEditSchema } from "./recorded-message.ts";

describe("incomingRecording", () => {
  it("accepts a saved WAV attachment with the on-device transcript", () => {
    expect(incomingRecording({
      path: "/api/attachments/one.wav",
      mime: "audio/wav",
      transcript: "hello",
      engine: "apple-on-device",
    })).toEqual({
      path: "/api/attachments/one.wav",
      mime: "audio/wav",
      transcript: "hello",
      engine: "apple-on-device",
    });
  });

  it("rejects anything that is not a saved WAV attachment", () => {
    const valid = {
      path: "/api/attachments/one.wav",
      mime: "audio/wav",
      transcript: "hello",
      engine: "apple-on-device",
    };
    expect(incomingRecording(undefined)).toBeNull();
    expect(incomingRecording("one.wav")).toBeNull();
    expect(incomingRecording({ ...valid, path: "/api/attachments/one.mp3" })).toBeNull();
    expect(incomingRecording({ ...valid, path: "/tmp/one.wav" })).toBeNull();
    expect(incomingRecording({ ...valid, mime: "audio/mpeg" })).toBeNull();
    expect(incomingRecording({ ...valid, engine: "cloud" })).toBeNull();
    expect(incomingRecording({ ...valid, transcript: 1 })).toBeNull();
  });
});

describe("scoped recording review", () => {
  const edit = {
    expectedAt: 123,
    expectedPath: "/api/attachments/one.wav",
    correction: "Corrected transcript",
    comment: "Review note",
  };

  it("keeps exact bounded text and is safely rejected by the old flat parser", () => {
    const text = "🧪".repeat(6_000);
    const body = { recordingEdit: { ...edit, correction: text, comment: " note " } };
    expect(scopedRecordingEditSchema.parse(body)).toEqual(body);
    expect(recordingReviewRequestSchema.parse(body)).toEqual(body);
    expect(recordingReview(undefined, body)).toBeNull();
  });

  it.each([
    { recordingEdit: edit, correction: "A mixed legacy edit" },
    { recordingEdit: { ...edit, expectedAt: "123" } },
    { recordingEdit: { ...edit, expectedAt: Infinity } },
    { recordingEdit: { ...edit, expectedPath: "/api/attachments/../one.wav" } },
    { recordingEdit: { ...edit, expectedPath: "/api/attachments/one.wav\n" } },
    { recordingEdit: { ...edit, expectedPath: `/api/attachments/${"x".repeat(257)}.wav` } },
    { recordingEdit: { ...edit, expectedReview: null } },
    { recordingEdit: { ...edit, expectedReview: { correction: "No timestamp" } } },
    { recordingEdit: { ...edit, expectedReview: { updatedAt: 123, extraneous: true } } },
    { recordingEdit: { ...edit, expectedReview: { updatedAt: 123, comment: "x".repeat(12_001) } } },
    { recordingEdit: { ...edit, correction: "🧪".repeat(6_001) } },
    { recordingEdit: { ...edit, comment: "x".repeat(12_001) } },
    { recordingEdit: { ...edit, comment: undefined } },
  ])("rejects malformed or mixed scoped edits", (payload) => {
    expect(scopedRecordingEditSchema.safeParse(payload).success).toBe(false);
    expect(recordingReviewRequestSchema.safeParse(payload).success).toBe(false);
  });

  it("keeps a legacy patch separate from malformed scoped requests", () => {
    expect(recordingReviewRequestSchema.safeParse({ comment: "note", oldFlag: true }).success).toBe(false);
    expect(recordingReviewRequestSchema.parse({ comment: "note" })).toEqual({ comment: "note" });
    expect(recordingReviewRequestSchema.parse({ correction: "" })).toEqual({ correction: "" });
    for (const body of [null, [], {}, "text", { recordingEdit: null, comment: "no" }, { comment: 1 }]) {
      expect(recordingReviewRequestSchema.safeParse(body).success).toBe(false);
    }
  });

  it("compares timestamp, text spelling and missing fields exactly", () => {
    const existing = { correction: "caf\u00e9", updatedAt: 123 };
    expect(sameRecordingReview(undefined, undefined)).toBe(true);
    expect(sameRecordingReview(existing, undefined)).toBe(false);
    expect(sameRecordingReview(existing, { ...existing })).toBe(true);
    expect(sameRecordingReview(existing, { ...existing, correction: "cafe\u0301" })).toBe(false);
    expect(sameRecordingReview(existing, { ...existing, comment: "" })).toBe(false);
    expect(sameRecordingReview(existing, { ...existing, updatedAt: 124 })).toBe(false);
  });
});

describe("recordingReview", () => {
  afterEach(() => {
    vi.useRealTimers();
  });

  it("stamps a correction without rewriting omitted fields", () => {
    vi.useFakeTimers();
    vi.setSystemTime(1_000);
    expect(recordingReview(
      { comment: "keep me", updatedAt: 1 },
      { correction: "what I meant" },
    )).toEqual({
      correction: "what I meant",
      comment: "keep me",
      updatedAt: 1_000,
    });
  });

  it("cannot reuse a review version when the clock stalls or moves backward", () => {
    vi.useFakeTimers();
    vi.setSystemTime(1_000);
    const before = { correction: "A", updatedAt: 1_000 };
    const middle = recordingReview(before, { correction: "B" });
    expect(middle?.updatedAt).toBe(1_001);
    vi.setSystemTime(999);
    const back = recordingReview(middle ?? undefined, { correction: "A" });
    expect(back).toEqual({ correction: "A", updatedAt: 1_002 });
    expect(sameRecordingReview(before, back ?? undefined)).toBe(false);
    expect(recordingReview({ updatedAt: Number.MAX_SAFE_INTEGER }, { comment: "Stop" })).toBeNull();
  });

  it("rejects overlong or non-text fields", () => {
    expect(recordingReview(undefined, {})).toBeNull();
    expect(recordingReview(undefined, { correction: 1 })).toBeNull();
    expect(recordingReview(undefined, { comment: "x".repeat(12_001) })).toBeNull();
  });
});
