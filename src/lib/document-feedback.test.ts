import { afterEach, describe, expect, it, vi } from "vitest";
import { FILE_COMMENT_LIMITS } from "../../shared/file-comment";
import {
  attachedDocuments,
  buildDocumentComment,
  createDocumentFeedbackSession,
  MAX_DOCUMENT_BYTES,
  readAttachedDocument,
  selectedDocumentText,
} from "./document-feedback";

const name = "123e4567-e89b-42d3-a456-426614174000.txt";
const route = `/api/attachments/${name}`;
const path = `/fixture/store/attachments/${name}`;
const prompt = (file: string) => ({ role: "user", kind: "text", text: `<attached-file path="${file}" />` });
const signal = () => new AbortController().signal;

afterEach(() => vi.unstubAllGlobals());

describe("attachments eligible for document feedback", () => {
  it("retains exact recorded paths and ignores bot, mirrored, and queued copies", () => {
    expect(attachedDocuments([
      prompt(route),
      prompt(path),
      prompt(path),
      { ...prompt(route.replace("4000", "4001")), role: "bot" },
      { ...prompt(route.replace("4000", "4002")), from: { botId: "peer" } },
      { ...prompt(route.replace("4000", "4003")), queued: true },
    ])).toEqual([{ name, path: route }, { name, path }]);
  });

  it("requires a generated text id inside the attachment namespace", () => {
    const unsafe = [
      `https://example.invalid${route}`,
      `file://${path}`,
      `//example.invalid${route}`,
      `/some/source/${name}`,
      `/some/../attachments/${name}`,
      `${route}?version=1`,
      `/api/attachments/%2e%2e/${name}`,
      "/api/attachments/report.txt",
      route.replace(".txt", ".svg"),
      route.replace(".txt", ".pdf"),
      ...["\t", "\r", "\n", "\u0085", "\u2028", "\u2029"].map((separator) =>
        path.replace("store", "sto" + separator + "re")),
    ];
    expect(attachedDocuments(unsafe.map(prompt))).toEqual([]);
  });
});

describe("reading bounded text", () => {
  it("reads literal text with a same-origin id and refuses to follow redirects", async () => {
    const content = "<script>document.write('blocked')</script>\r\n😀";
    const request = vi.fn(async () => new Response(content, { headers: { "content-type": "text/plain; charset=utf-8" } }));
    vi.stubGlobal("fetch", request);
    const active = signal();
    await expect(readAttachedDocument(name, active)).resolves.toBe(content);
    await expect(readAttachedDocument("../outside.txt", active)).rejects.toThrow("cannot be opened");
    expect(request).toHaveBeenCalledExactlyOnceWith(route, {
      mode: "same-origin", redirect: "error", cache: "no-store", signal: active,
    });
  });

  it("refuses stale, partial and active content responses", async () => {
    const request = vi.fn()
      .mockResolvedValueOnce(new Response(null, { status: 404 }))
      .mockResolvedValueOnce(new Response("partial", { status: 206, headers: { "content-type": "text/plain" } }))
      .mockResolvedValueOnce(new Response("<iframe>", { headers: { "content-type": "text/html" } }));
    vi.stubGlobal("fetch", request);
    await expect(readAttachedDocument(name, signal())).rejects.toThrow("no longer available");
    await expect(readAttachedDocument(name, signal())).rejects.toThrow("no longer available");
    await expect(readAttachedDocument(name, signal())).rejects.toThrow("unavailable as plain text");
  });

  it("enforces byte limits for advertised and streamed content", async () => {
    const stream = new ReadableStream<Uint8Array>({
      start(controller) {
        controller.enqueue(new Uint8Array(MAX_DOCUMENT_BYTES).fill(65));
        controller.enqueue(new Uint8Array([65]));
        controller.close();
      },
    });
    const request = vi.fn()
      .mockResolvedValueOnce(new Response("x", {
        headers: { "content-type": "text/plain", "content-length": String(MAX_DOCUMENT_BYTES + 1) },
      }))
      .mockResolvedValueOnce(new Response(stream, { headers: { "content-type": "text/plain" } }));
    vi.stubGlobal("fetch", request);
    await expect(readAttachedDocument(name, signal())).rejects.toThrow("too large");
    await expect(readAttachedDocument(name, signal())).rejects.toThrow("too large");
  });
});

describe("document selections and session drafts", () => {
  it("quotes exact UTF-16 offsets after CRLF and through astral characters", () => {
    const text = "😀 heading\r\nselect 😀\r\nthis\rlast";
    const shown = text.replace(/\r\n?/g, "\n");
    const start = shown.indexOf("select");
    const end = shown.indexOf("\nlast");
    expect(start).toBe(11);
    const selection = selectedDocumentText(text, start, end);
    const quote = "select 😀\r\nthis";
    expect(selection).toEqual({ offset: 12, length: quote.length, quote });
    expect(buildDocumentComment({ name, path }, text, { note: "  Check this  ", selection })).toEqual({
      kind: "file", name, path, anchor: { kind: "passage", offset: 12, length: quote.length }, quote, note: "Check this",
    });
    expect(buildDocumentComment({ name, path }, text.replace("select", "change"), { note: "Check this", selection })).toBeUndefined();
  });

  it("rejects empty notes and passages beyond the shared limit", () => {
    const text = "a".repeat(FILE_COMMENT_LIMITS.maxQuote + 1);
    const selection = selectedDocumentText(text, 0, text.length);
    expect(buildDocumentComment({ name, path }, text, { note: "Look", selection })).toBeUndefined();
    expect(buildDocumentComment({ name, path }, text, { note: " ", selection: selectedDocumentText(text, 0, 1) })).toBeUndefined();
  });

  it("invalidates an old connection without losing its unsent draft", () => {
    const session = createDocumentFeedbackSession();
    session.drafts.set("file", { note: "Keep the note" });
    const caller = new AbortController();
    const before = session.signal(caller.signal);
    session.reconnect();
    expect(before.aborted).toBe(true);
    expect(session.drafts.get("file")).toEqual({ note: "Keep the note" });
    const after = session.signal(caller.signal);
    expect(after.aborted).toBe(false);
    caller.abort();
    expect(after.aborted).toBe(true);
  });
});
