import { afterEach, describe, expect, it, vi } from "vitest";
import { SseDeltaBatcher } from "./sse-delta-batcher.ts";

interface TestFrame {
  kind: string;
  event: {
    type: string;
    threadId: string;
    streamKind?: string;
    delta?: string;
    ok?: boolean;
  };
}

describe("BF-2091 SseDeltaBatcher", () => {
  afterEach(() => {
    vi.useRealTimers();
  });

  it("coalesces consecutive content.delta frames within 50ms into one emit", () => {
    vi.useFakeTimers();
    const emitted: TestFrame[] = [];
    const batcher = new SseDeltaBatcher<TestFrame>((frame) => emitted.push(frame), 50);

    batcher.push({
      kind: "runtime",
      event: { type: "content.delta", threadId: "t1", streamKind: "assistant_text", delta: "Hello " },
    });
    batcher.push({
      kind: "runtime",
      event: { type: "content.delta", threadId: "t1", streamKind: "assistant_text", delta: "world!" },
    });

    expect(emitted).toHaveLength(0);
    vi.advanceTimersByTime(50);
    expect(emitted).toHaveLength(1);
    expect(emitted[0]).toEqual({
      kind: "runtime",
      event: { type: "content.delta", threadId: "t1", streamKind: "assistant_text", delta: "Hello world!" },
    });
  });

  it("flushes buffered deltas before emitting a non-delta frame on the same thread", () => {
    vi.useFakeTimers();
    const emitted: TestFrame[] = [];
    const batcher = new SseDeltaBatcher<TestFrame>((frame) => emitted.push(frame), 50);

    batcher.push({
      kind: "runtime",
      event: { type: "content.delta", threadId: "t1", streamKind: "assistant_text", delta: "abc" },
    });
    batcher.push({
      kind: "runtime",
      event: { type: "turn.completed", threadId: "t1", ok: true },
    });

    expect(emitted).toHaveLength(2);
    expect(emitted[0]).toEqual({
      kind: "runtime",
      event: { type: "content.delta", threadId: "t1", streamKind: "assistant_text", delta: "abc" },
    });
    expect(emitted[1]).toEqual({
      kind: "runtime",
      event: { type: "turn.completed", threadId: "t1", ok: true },
    });
  });
  it("preserves arrival order when deltas for different streams interleave on one thread", () => {
    vi.useFakeTimers();
    const emitted: TestFrame[] = [];
    const batcher = new SseDeltaBatcher<TestFrame>((frame) => emitted.push(frame), 50);

    batcher.push({
      kind: "runtime",
      event: { type: "content.delta", threadId: "t1", streamKind: "assistant_text", delta: "A1" },
    });
    batcher.push({
      kind: "runtime",
      event: { type: "content.delta", threadId: "t1", streamKind: "reasoning", delta: "B1" },
    });
    batcher.push({
      kind: "runtime",
      event: { type: "content.delta", threadId: "t1", streamKind: "assistant_text", delta: "A2" },
    });

    vi.advanceTimersByTime(50);
    expect(emitted.map((f) => f.event.delta)).toEqual(["A1", "B1", "A2"]);
  });
});
