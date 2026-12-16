import { z } from "zod";

// Chat-completions servers sometimes omit the blank line between JSON
// events. Emit complete JSON objects as they arrive, while joining data
// lines that together form one object. The HTTP stream owns the byte pace.
const MAX_FRAME_CHARS = 1_048_576;

// Framing is shared across compatible providers. Preserve provider-owned
// metadata and validate the fields a consumer uses in that consumer's schema.
const FrameSchema = z.looseObject({});
export type CompletionSseFrame = z.infer<typeof FrameSchema>;

function parseFrame(data: string): CompletionSseFrame | undefined {
  try {
    const parsed = FrameSchema.safeParse(JSON.parse(data));
    if (!parsed.success) return undefined;
    return parsed.data;
  } catch {
    // A malformed frame contributes no provider output.
  }
}

export async function readCompletionSse(
  body: ReadableStream<Uint8Array>,
  { signal, onBytes, onFrame, onInvalidFrame }: {
    signal: AbortSignal;
    onBytes: () => void;
    onFrame: (frame: CompletionSseFrame) => void;
    onInvalidFrame?: () => void;
  },
): Promise<void> {
  const reader = body.getReader();
  const decoder = new TextDecoder();
  const cancel = () => { void reader.cancel().catch(() => undefined); };
  signal.addEventListener("abort", cancel, { once: true });

  let lineTail = "";
  let skipLF = false;
  let dataLines: string[] = [];
  let dataChars = 0;
  let depth = 0;
  let quoted = false;
  let escaped = false;

  const reset = () => {
    dataLines = [];
    dataChars = 0;
    depth = 0;
    quoted = false;
    escaped = false;
  };
  const discardIncompleteFrame = () => {
    if (dataLines.length) onInvalidFrame?.();
    reset();
  };
  const limit = (length: number) => {
    if (length > MAX_FRAME_CHARS) throw new Error("upstream SSE frame is too large");
  };
  const takeLine = (line: string): boolean => {
    signal.throwIfAborted();
    const field = line.trim();
    if (!field) discardIncompleteFrame();
    if (!field.startsWith("data:")) return true;
    const data = field.slice(5).trim();
    if (data === "[DONE]") {
      discardIncompleteFrame();
      return false;
    }
    if (!dataLines.length && !data.startsWith("{")) return true;
    dataChars += data.length + 1;
    limit(dataChars);
    dataLines.push(data);

    // Count structure once, including braces inside quoted strings and
    // escaped quotes. Re-running JSON.parse on each incomplete line would
    // be quadratic for one event made of many small data fields.
    for (const char of data) {
      if (escaped) escaped = false;
      else if (quoted && char === "\\") escaped = true;
      else if (char === '"') quoted = !quoted;
      else if (!quoted && (char === "{" || char === "[")) depth++;
      else if (!quoted && (char === "}" || char === "]")) depth--;
    }
    if (depth > 0) return true;
    const frame = parseFrame(dataLines.join("\n"));
    reset();
    if (frame) onFrame(frame);
    else onInvalidFrame?.();
    return true;
  };
  const takeChunk = (chunk: string): boolean => {
    if (!chunk) return true;
    let start = skipLF && chunk[0] === "\n" ? 1 : 0;
    skipLF = false;
    const breaks = /\r\n|\r|\n/g;
    breaks.lastIndex = start;
    for (let match = breaks.exec(chunk); match; match = breaks.exec(chunk)) {
      limit(lineTail.length + match.index - start);
      if (!takeLine(lineTail + chunk.slice(start, match.index))) return false;
      lineTail = "";
      start = breaks.lastIndex;
      skipLF = start === chunk.length && match[0] === "\r";
    }
    limit(lineTail.length + chunk.length - start);
    lineTail += chunk.slice(start);
    return true;
  };
  try {
    for (;;) {
      signal.throwIfAborted();
      const { done, value } = await reader.read();
      signal.throwIfAborted();
      if (done) {
        if (takeChunk(decoder.decode()) && lineTail) takeLine(lineTail);
        discardIncompleteFrame();
        return;
      }
      onBytes();
      if (!takeChunk(decoder.decode(value, { stream: true }))) return;
    }
  } finally {
    signal.removeEventListener("abort", cancel);
    await reader.cancel().catch(() => undefined);
    reader.releaseLock();
  }
}
