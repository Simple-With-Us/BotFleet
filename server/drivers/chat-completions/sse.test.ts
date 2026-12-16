import { describe, expect, it, vi } from "vitest";
import { readCompletionSse } from "./sse.ts";

const encoder = new TextEncoder();

function fromChunks(chunks: readonly Uint8Array[]): ReadableStream<Uint8Array> {
  return new ReadableStream({
    start(controller) {
      for (const chunk of chunks) controller.enqueue(chunk);
      controller.close();
    },
  });
}

async function collect(body: ReadableStream<Uint8Array>) {
  const frames: unknown[] = [];
  const onBytes = vi.fn();
  await readCompletionSse(body, {
    signal: new AbortController().signal,
    onBytes,
    onFrame: (frame) => frames.push(frame),
  });
  return { frames, onBytes };
}

describe("chat-completions SSE framing", () => {
  it("keeps JSON order across single and double separators, multiline data, CRLF, CR and split UTF-8", async () => {
    const text = [
      ": ping\r\n",
      "event: message\r\n",
      'data: {"content":"a😀"}\n',
      `data: ${JSON.stringify({ content: 'b"} [\\' })}\r\n\r\n`,
      "data: {\r\n",
      'data: "choices": [\r\n',
      'data: {"delta":{"content":"c"}}\r\n',
      "data: ]\r\n",
      "data: }\r",
      'data: {"usage":{"prompt_tokens":12}}\r\n',
      "data: [DONE]\n",
      'data: {"content":"too late"}\n',
    ].join("");
    const bytes = encoder.encode(text);
    const { frames, onBytes } = await collect(fromChunks(Array.from(bytes, (byte) => Uint8Array.of(byte))));
    expect(frames).toEqual([
      { content: "a😀" },
      { content: 'b"} [\\' },
      { choices: [{ delta: { content: "c" } }] },
      { usage: { prompt_tokens: 12 } },
    ]);
    expect(onBytes).toHaveBeenCalledTimes(bytes.length - encoder.encode('data: {"content":"too late"}\n').length);
  });

  it("accepts a final un-terminated line and discards malformed frames at the next blank separator", async () => {
    const text = 'data: {"no":\n\ndata: garbage\ndata: null\ndata: {"last":true}';
    expect((await collect(fromChunks([encoder.encode(text)]))).frames).toEqual([{ last: true }]);
  });

  it("delivers only validated objects after invalid and non-object input", async () => {
    const text = 'data: {bad}\n\ndata: []\n\ndata: null\n\ndata: 42\n\ndata: {"ok":true}\n\n';
    expect((await collect(fromChunks([encoder.encode(text)]))).frames).toEqual([{ ok: true }]);
  });

  it("preserves provider-owned object metadata for the frame consumer", async () => {
    const text = 'data: {"choices":[],"vendor":{"id":"fixture","details":[{"count":3},null]}}\n';
    const { frames } = await collect(fromChunks([encoder.encode(text)]));
    expect(frames).toEqual([{ choices: [], vendor: { id: "fixture", details: [{ count: 3 }, null] } }]);
  });

  it("reports discarded JSON objects separately from compatible metadata and sentinels", async () => {
    const text = 'data: {bad}\n\ndata: {\ndata: [DONE]\n';
    const onInvalidFrame = vi.fn();
    const onFrame = vi.fn();
    await readCompletionSse(fromChunks([encoder.encode(text)]), {
      signal: new AbortController().signal, onBytes: vi.fn(), onFrame, onInvalidFrame,
    });
    expect(onFrame).not.toHaveBeenCalled();
    expect(onInvalidFrame).toHaveBeenCalledTimes(2);
  });

  it("settles on the done sentinel even when the upstream socket stays open", async () => {
    const cancel = vi.fn();
    const body = new ReadableStream<Uint8Array>({
      start(controller) {
        controller.enqueue(encoder.encode('data: {"content":"settled"}\r\n\r\ndata: [DONE]\r\ndata: {"content":"stray"}\r\n'));
      },
      cancel,
    });
    expect((await collect(body)).frames).toEqual([{ content: "settled" }]);
    expect(cancel).toHaveBeenCalledOnce();
    expect(body.locked).toBe(false);
  });

  it("releases a pending read immediately on cancellation and keeps abort semantics", async () => {
    const abort = new AbortController();
    const canceled = vi.fn();
    const body = new ReadableStream<Uint8Array>({ cancel: canceled });
    const onFrame = vi.fn();
    const read = readCompletionSse(body, { signal: abort.signal, onBytes: vi.fn(), onFrame });
    abort.abort();
    await expect(read).rejects.toMatchObject({ name: "AbortError" });
    expect(onFrame).not.toHaveBeenCalled();
    expect(canceled).toHaveBeenCalledOnce();
    expect(body.locked).toBe(false);
  });

  it.each([
    ["line", ['data: {"value":"', "x".repeat(1_048_576)]],
    ["event", ["data: {\n", ...Array.from({ length: 10 }, () => `data: ${"x".repeat(120_000)}\n`)]],
  ] as const)("bounds buffered data in a long %s without exposing its contents", async (_label, chunks) => {
    const body = fromChunks(chunks.map((part) => encoder.encode(part)));
    await expect(collect(body)).rejects.toThrow(/^upstream SSE frame is too large$/);
    expect(body.locked).toBe(false);
  });
});
