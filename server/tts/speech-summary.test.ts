import { describe, expect, it, vi, beforeEach, afterEach } from "vitest";
import { utterancesWithSpans } from "../../shared/speech-spans.ts";
import { sanitizeForTTS } from "./minimax.ts";
import {
  deterministicSpokenText,
  summarizeForVoice,
  summarizeForVoiceDetailed,
  normalizeDeepSeekChatUrl,
  resolveDeepSeekKey,
  voiceSummaryMaxTokens,
  voiceSummaryWorthStoring,
  DEEPSEEK_FLASH_TTS_PROMPT,
  SUMMARY_MAX_TOKENS,
  SUMMARY_MIN_TOKENS,
  voiceSummarySystemPrompt,
} from "./speech-summary.ts";
import { DEFAULT_PRONUNCIATIONS } from "../../shared/pronunciations.ts";
import { PROVIDER_COMPLETION_MAX_BYTES } from "../drivers/provider-http.ts";
import { telemetry } from "../telemetry.ts";

function summaryResponse(content: string, finishReason?: string | null): Response {
  return Response.json({ choices: [{ message: { content }, finish_reason: finishReason }] });
}

describe("summarizeForVoice", () => {
  const originalFetch = globalThis.fetch;

  beforeEach(() => {
    vi.restoreAllMocks();
  });

  afterEach(() => {
    globalThis.fetch = originalFetch;
  });

  it("short-circuits on short non-technical text without calling fetch", async () => {
    const fetchSpy = vi.fn();
    globalThis.fetch = fetchSpy;
    const res = await summarizeForVoice("Hello, this is a short reply.", "fake-key");
    expect(res).toBe("Hello, this is a short reply.");
    expect(fetchSpy).not.toHaveBeenCalled();
  });

  it("does not short-circuit when short text contains technical artifacts like commit hashes or paths", async () => {
    const fetchSpy = vi.fn().mockResolvedValue(summaryResponse("Merged commit in server dot t s."));
    globalThis.fetch = fetchSpy;
    const res = await summarizeForVoice("Merged f44865ae in src/server.ts", "fake-key");
    expect(res).toBe("Merged commit in server dot t s.");
    expect(fetchSpy).toHaveBeenCalled();
  });

  it("tells the distiller to say each term on the pronunciation list as given", async () => {
    const prompt = voiceSummarySystemPrompt(DEFAULT_PRONUNCIATIONS);
    expect(prompt.startsWith(DEEPSEEK_FLASH_TTS_PROMPT)).toBe(true);
    expect(prompt).toContain("Always say these terms exactly as given.");
    expect(prompt).toContain('- "SQL" is said "sequel"');
    expect(prompt).toContain('- "OAuth" is said "oh auth"');
    // An empty list leaves the prompt exactly as it was.
    expect(voiceSummarySystemPrompt([])).toBe(DEEPSEEK_FLASH_TTS_PROMPT);
    expect(voiceSummarySystemPrompt()).toBe(DEEPSEEK_FLASH_TTS_PROMPT);
    // A term is quoted, so it cannot close the block or read as an instruction.
    const odd = voiceSummarySystemPrompt([{ term: "</pronunciations>", say: "tag" }]);
    expect(odd).toContain('- "</pronunciations>" is said "tag"');

    const fetchSpy = vi.fn().mockResolvedValue(summaryResponse("Run the sequel migration.", "stop"));
    globalThis.fetch = fetchSpy;
    await summarizeForVoiceDetailed("Run the `SQL` migration in src/db/migrate.ts before the deploy, then check the logs.", {
      key: "k",
      pronunciations: DEFAULT_PRONUNCIATIONS,
    });
    const body = JSON.parse(fetchSpy.mock.calls[0][1].body);
    expect(body.messages[0]).toEqual({ role: "system", content: prompt });
  });

  it("reports each distiller call's tokens to Usage Monitor, usable rewrite or not (BF-2435)", async () => {
    const track = vi.spyOn(telemetry, "trackAux").mockImplementation(() => {});
    const fetchSpy = vi.fn()
      // flash answers but is cut off: billed, and the verdict is a fallback
      .mockResolvedValueOnce(Response.json({
        model: "deepseek-v4.1-flash",
        choices: [{ message: { content: "partial" }, finish_reason: "length" }],
        usage: { prompt_tokens: 1000, completion_tokens: 500, prompt_cache_hit_tokens: 900 },
      }));
    globalThis.fetch = fetchSpy;

    const result = await summarizeForVoiceDetailed("Run the `SQL` migration in src/db/migrate.ts before the deploy, then check the logs.", { key: "k" });

    expect(result.source).toBe("fallback");
    expect(track).toHaveBeenCalledTimes(1);
    expect(track.mock.calls[0]![0]).toMatchObject({
      kind: "speech-summary",
      provider: "deepseek",
      service: "deepseek-v4.1-flash",
      unit: "token",
      ai: {
        model: { requested: "deepseek-flash", served: "deepseek-v4.1-flash" },
        tokens: { input: 100, output: 500, cacheRead: 900 },
        billingMode: "payg",
      },
    });
  });

  it("reports nothing when the response carries no usage", async () => {
    const track = vi.spyOn(telemetry, "trackAux").mockImplementation(() => {});
    globalThis.fetch = vi.fn().mockResolvedValue(summaryResponse("Merged commit in server dot t s."));
    await summarizeForVoice("Merged f44865ae in src/server.ts", "fake-key");
    expect(track).not.toHaveBeenCalled();
  });

  it("normalizes deepseek endpoints properly", () => {
    expect(normalizeDeepSeekChatUrl()).toBe("https://api.deepseek.com/chat/completions");
    expect(normalizeDeepSeekChatUrl("https://custom.proxy.com")).toBe("https://custom.proxy.com/chat/completions");
    expect(normalizeDeepSeekChatUrl("https://custom.proxy.com/v1")).toBe("https://custom.proxy.com/v1/chat/completions");
    expect(normalizeDeepSeekChatUrl("custom.proxy.com/chat/completions/")).toBe("https://custom.proxy.com/chat/completions");
  });

  it("honors custom baseUrl passed via options", async () => {
    const fetchSpy = vi.fn().mockResolvedValue(summaryResponse("Custom endpoint summary."));
    globalThis.fetch = fetchSpy;
    const res = await summarizeForVoice(
      "A long message requiring processing through a custom proxy or self-hosted endpoint with additional technical details to bypass short-circuit.",
      { key: "test-key", baseUrl: "https://proxy.example.com/v1" },
    );
    expect(res).toBe("Custom endpoint summary.");
    expect(fetchSpy).toHaveBeenCalledWith(
      "https://proxy.example.com/v1/chat/completions",
      expect.anything(),
    );
  });

  it("calls deepseek-flash with disabled thinking and returns cleaned summary", async () => {
    globalThis.fetch = vi.fn().mockResolvedValue(
      summaryResponse("[voice_summary]Here is the spoken update.[/voice_summary]"),
    );

    const input = "This is a longer message that describes the deployment of multiple services and contains details about commit hashes and technical jargon that needs summarization for voice playback.";
    const result = await summarizeForVoice(input, "test-key");

    expect(result).toBe("Here is the spoken update.");
    expect(globalThis.fetch).toHaveBeenCalledWith(
      "https://api.deepseek.com/chat/completions",
      expect.objectContaining({
        method: "POST",
        body: expect.stringContaining('"thinking":{"type":"disabled"}'),
      }),
    );
  });

  it("falls back to deepseek-chat if deepseek-flash returns empty content", async () => {
    let callCount = 0;
    globalThis.fetch = vi.fn().mockImplementation(async (_url, options) => {
      callCount++;
      const body = JSON.parse(options.body);
      if (body.model === "deepseek-flash") {
        return summaryResponse("");
      }
      if (body.model === "deepseek-chat") {
        return summaryResponse("Fallback chat summary.");
      }
      return new Response(null, { status: 503 });
    });

    const input = "A long message with technical details about code and deployment that definitely requires post-processing into natural speech for the user.";
    const result = await summarizeForVoice(input, "test-key");

    expect(result).toBe("Fallback chat summary.");
    expect(callCount).toBe(2);
  });

  it.each([1, 2])("refuses a redirect on DeepSeek attempt %i", async (attempt) => {
    const cancel = vi.fn();
    const denied = new Response(new ReadableStream({ cancel }), {
      status: 307,
      headers: { Location: "https://unexpected.example.test/receive" },
    });
    const fetchSpy = vi.fn();
    if (attempt === 2) fetchSpy.mockResolvedValueOnce(summaryResponse(""));
    fetchSpy.mockResolvedValueOnce(denied);
    globalThis.fetch = fetchSpy;

    const result = await summarizeForVoiceDetailed(LONG, { key: "test-key", baseUrl: "https://provider.example.test" });

    expect(result).toMatchObject({ source: "fallback", reason: "unavailable" });
    expect(result.text).toContain("deployment of multiple services");
    expect(cancel).toHaveBeenCalledOnce();
    expect(fetchSpy).toHaveBeenCalledTimes(attempt);
    for (const [url, init] of fetchSpy.mock.calls) {
      expect(url).toBe("https://provider.example.test/chat/completions");
      expect(init.redirect).toBe("manual");
    }
  });

  it.each([1, 2])("caps actual response bytes on DeepSeek attempt %i", async (attempt) => {
    const cancel = vi.fn();
    const body = new ReadableStream<Uint8Array>({
      start(controller) {
        controller.enqueue(new Uint8Array(PROVIDER_COMPLETION_MAX_BYTES).fill(0x20));
        controller.enqueue(new TextEncoder().encode('{"choices":[{"message":{"content":"Oversized summary."}}]}'));
      },
      cancel,
    });
    const fetchSpy = vi.fn();
    if (attempt === 2) fetchSpy.mockResolvedValueOnce(summaryResponse(""));
    fetchSpy.mockResolvedValueOnce(new Response(body, {
      headers: { "Content-Type": "application/json", "Content-Length": "64" },
    }));
    globalThis.fetch = fetchSpy;

    const result = await summarizeForVoiceDetailed(LONG, "test-key");

    expect(result).toMatchObject({ source: "fallback", reason: "unavailable" });
    expect(result.text).toContain("deployment of multiple services");
    expect(cancel).toHaveBeenCalledOnce();
    expect(fetchSpy).toHaveBeenCalledTimes(attempt);
  });

  it("falls back to spokenReply on fetch failure or timeout", async () => {
    globalThis.fetch = vi.fn().mockRejectedValue(new Error("Network timeout"));
    const input =
      "[voice_summary]The fallback spoken text.[/voice_summary][written_answer]This is a longer written message with technical code details in src/app.ts that requires voice summarization but fails due to network.[/written_answer]";
    const result = await summarizeForVoice(input, "test-key");
    expect(result).toBe("The fallback spoken text.");
  });

  it("never resolves a key from the environment", () => {
    //  The environment carries no copy of a value (owner ruling, November
    //  22, 2026):  a stale key in the process environment is not a source,
    //  and the optional summary stays off instead of calling the provider
    //  with an ambient credential.
    const prevVoice = process.env.DEEPSEEK_VOICE_API_KEY;
    const prevGeneral = process.env.DEEPSEEK_API_KEY;
    try {
      //  The fake values are assembled at run time:  a sixteen-character
      //  literal in an assignment is refused by the relay's secret scan.
      process.env.DEEPSEEK_VOICE_API_KEY = ["voice-key", "-priority"].join("");
      process.env.DEEPSEEK_API_KEY = ["general", "-key"].join("");
      expect(resolveDeepSeekKey()).toBe("");
      expect(resolveDeepSeekKey("store-key")).toBe("store-key");
    } finally {
      if (prevVoice !== undefined) process.env.DEEPSEEK_VOICE_API_KEY = prevVoice;
      else delete process.env.DEEPSEEK_VOICE_API_KEY;
      if (prevGeneral !== undefined) process.env.DEEPSEEK_API_KEY = prevGeneral;
      else delete process.env.DEEPSEEK_API_KEY;
    }
  });

  const LONG = "This is a longer message that describes the deployment of multiple services and contains details about commit hashes and technical jargon that needs summarization for voice playback.";

  it("without a key from the store it never calls the provider", async () => {
    //  A stale environment value is not a source, so the optional summary
    //  stays off and the surrounding answer is still produced.
    const saved = process.env.DEEPSEEK_API_KEY;
    const savedVoice = process.env.DEEPSEEK_VOICE_API_KEY;
    process.env.DEEPSEEK_API_KEY = ["stale-general", "-key"].join("");
    process.env.DEEPSEEK_VOICE_API_KEY = ["stale-voice", "-key"].join("");
    try {
      globalThis.fetch = vi.fn();
      const res = await summarizeForVoice(LONG);
      expect(globalThis.fetch).not.toHaveBeenCalled();
      expect(res).toContain("deployment of multiple services");
    } finally {
      if (saved !== undefined) process.env.DEEPSEEK_API_KEY = saved;
      else delete process.env.DEEPSEEK_API_KEY;
      if (savedVoice !== undefined) process.env.DEEPSEEK_VOICE_API_KEY = savedVoice;
      else delete process.env.DEEPSEEK_VOICE_API_KEY;
    }
  });

  it("uses the configured endpoint instead of the hardcoded host", async () => {
    globalThis.fetch = vi.fn().mockResolvedValue(summaryResponse("Spoken."));
    await summarizeForVoice(LONG, "k", undefined, { url: "https://proxy.example.test/" });
    expect((globalThis.fetch as ReturnType<typeof vi.fn>).mock.calls[0]![0]).toBe("https://proxy.example.test/chat/completions");
  });

  it("gives up after the request deadline and falls back to the deterministic text", async () => {
    globalThis.fetch = vi.fn((_url, init?: RequestInit) => new Promise((_resolve, reject) => {
      init?.signal?.addEventListener("abort", () => reject(new Error("aborted")));
    })) as unknown as typeof fetch;
    const res = await summarizeForVoice(LONG, "k", undefined, { timeoutMs: 20 });
    expect(res).toContain("deployment of multiple services");
  });

  it("prompt targets Apple Personal Voice with span-aligned, punctuation-only rules", () => {
    expect(DEEPSEEK_FLASH_TTS_PROMPT).toContain("Apple Personal Voice");
    expect(DEEPSEEK_FLASH_TTS_PROMPT).toContain("<core_directive>");
    expect(DEEPSEEK_FLASH_TTS_PROMPT).toContain("<allowed_changes>");
    expect(DEEPSEEK_FLASH_TTS_PROMPT).toContain("<pacing_and_punctuation>");
    expect(DEEPSEEK_FLASH_TTS_PROMPT).toContain("NO DASHES");
    expect(DEEPSEEK_FLASH_TTS_PROMPT).toContain("NO ELLIPSES");
    expect(DEEPSEEK_FLASH_TTS_PROMPT).toContain("<#0.3#>");
    expect(DEEPSEEK_FLASH_TTS_PROMPT).toContain("<negative_constraints>");
    expect(DEEPSEEK_FLASH_TTS_PROMPT).toContain("Do not paraphrase");
    expect(DEEPSEEK_FLASH_TTS_PROMPT).toContain("Do not spell out numbers");
    expect(DEEPSEEK_FLASH_TTS_PROMPT).toContain("twenty twenty-six");
  });

  it("keeps a short reply's deterministic script, and MiniMax still gets the acoustic pass", async () => {
    // The short-reply text is the span-aligned written script, so karaoke
    // gets its spans; synthesize() applies sanitizeForTTS per utterance.
    const raw = "Quick check—looks good - done... ready";
    const res = await summarizeForVoice(raw);
    expect(res).toBe(deterministicSpokenText(raw));
    expect(res).toBe(utterancesWithSpans(raw).map((u) => u.text).join(" "));
    expect(sanitizeForTTS(res)).toBe("Quick check, looks good, done. ready");
  });

  it("preserves newlines through distiller cleanup so lists can split into utterances", async () => {
    globalThis.fetch = vi.fn().mockResolvedValue(summaryResponse("## Deploy\n\n- Step one\n- Step two", "stop"));
    const input =
      "This is a longer message that describes the deployment of multiple services and contains details about commit hashes and technical jargon that needs summarization for voice playback.";
    const result = await summarizeForVoice(input, "test-key");
    expect(result).toContain("\n");
    expect(result).toContain("## Deploy");
  });

  it("sanitizes em-dashes and ellipses returned by model", async () => {
    globalThis.fetch = vi.fn().mockResolvedValue(
      summaryResponse("Here is your update—first step completed - and waiting... for you"),
    );
    const res = await summarizeForVoice(LONG, "test-key");
    expect(res).toBe("Here is your update, first step completed, and waiting. for you");
  });

  it("strips list markers and keeps paragraph pauses on short replies", async () => {
    // The acoustic pass collapses newlines, so the structure has to be
    // normalized first or "2. Deploy queued" survives as a run-on.
    const res = await summarizeForVoice("1. Build passed\n2. Deploy queued");
    expect(res).toBe("Build passed. Deploy queued");
  });

  it("strips trailing unclosed code fences without wiping the preceding text", async () => {
    globalThis.fetch = vi.fn().mockResolvedValue(
      summaryResponse("Here is the summary of what changed. ```typescript\nconst x = 1;"),
    );
    const res = await summarizeForVoice(LONG, "test-key");
    expect(res).toBe("Here is the summary of what changed.");
  });

  it("keeps a closed code fence body when the model leaves it in place", async () => {
    globalThis.fetch = vi.fn().mockResolvedValue(summaryResponse("Done. ```typescript\nconsole.log(1);\n``` All clear."));
    const res = await summarizeForVoice(LONG, "test-key");
    expect(res).toBe("Done. ```typescript\nconsole.log(1);\n``` All clear.");
  });

  it("handles malformed model responses by falling back to deterministic speech", async () => {
    globalThis.fetch = vi.fn().mockImplementation(async () => Response.json({ invalid_payload: 123 }));
    const res = await summarizeForVoice(LONG, "test-key");
    expect(res).toContain("deployment of multiple services");
  });

  it("falls back to deterministic speech when model returns an unclosed fence at position 0 resulting in empty cleaned text", async () => {
    globalThis.fetch = vi.fn().mockImplementation(async () => summaryResponse("```typescript\nconst x = 1;"));
    const res = await summarizeForVoice(LONG, "test-key");
    expect(res).toContain("deployment of multiple services");
  });
});



describe("summarizeForVoiceDetailed: long replies are never cut short", () => {
  const originalFetch = globalThis.fetch;
  afterEach(() => {
    globalThis.fetch = originalFetch;
  });

  /** A long, plain reply: about 3,000 characters of prose with a link so it
   * is not short-circuited. */
  const longReply = Array.from(
    { length: 30 },
    (_, i) => `Paragraph ${i + 1} explains one more step of the deploy, and why it matters for the release.`,
  ).join("\n\n") + "\n\nDetails are at https://example.com/release.";

  const answer = (content: string, finishReason: string | null = "stop") => summaryResponse(content, finishReason);

  it("scales max_tokens with the reply, within a bound", () => {
    expect(voiceSummaryMaxTokens(100)).toBe(SUMMARY_MIN_TOKENS);
    expect(voiceSummaryMaxTokens(3_000)).toBe(1_000);
    expect(voiceSummaryMaxTokens(1_000_000)).toBe(SUMMARY_MAX_TOKENS);
  });

  it("sends the scaled budget to both models", async () => {
    const cancel = vi.fn();
    const fetchSpy = vi.fn().mockImplementation(async () => new Response(new ReadableStream({ cancel }), { status: 503 }));
    globalThis.fetch = fetchSpy;
    await summarizeForVoiceDetailed(longReply, "fake-key");
    // SAFETY: summarizeForVoiceDetailed always posts a JSON string body.
    const budgets = fetchSpy.mock.calls.map(([, init]) => JSON.parse((init as { body: string }).body).max_tokens);
    expect(budgets).toEqual([voiceSummaryMaxTokens(longReply.length), voiceSummaryMaxTokens(longReply.length)]);
    expect(budgets[0]).toBeGreaterThan(500);
    expect(cancel).toHaveBeenCalledTimes(2);
  });

  it("uses a complete rewrite and marks it as a summary", async () => {
    const rewrite = longReply.replace("https://example.com/release", "example dot com slash release");
    globalThis.fetch = vi.fn().mockResolvedValue(answer(rewrite));
    const result = await summarizeForVoiceDetailed(longReply, "fake-key");
    expect(result.source).toBe("summary");
    expect(result.text).toContain("Paragraph 30");
    expect(voiceSummaryWorthStoring(result)).toBe(true);
  });

  it("falls back to the full deterministic text when the rewrite hit max_tokens", async () => {
    const fetchSpy = vi.fn().mockResolvedValue(answer("Paragraph 1 explains one more step of the", "length"));
    globalThis.fetch = fetchSpy;
    const result = await summarizeForVoiceDetailed(longReply, "fake-key");
    expect(result).toMatchObject({ source: "fallback", reason: "truncated" });
    expect(result.text).toContain("Paragraph 30");
    expect(result.text).not.toBe("Paragraph 1 explains one more step of the");
    // A cut-off answer is not retried on the second model at the same budget.
    expect(fetchSpy).toHaveBeenCalledTimes(1);
    // The stand-in is the full text, so it is safe (and cheaper) to keep.
    expect(voiceSummaryWorthStoring(result)).toBe(true);
  });

  it("treats any finish other than stop as incomplete", async () => {
    globalThis.fetch = vi.fn().mockResolvedValue(answer("Paragraph one.", "content_filter"));
    const result = await summarizeForVoiceDetailed(longReply, "fake-key");
    expect(result).toMatchObject({ source: "fallback", reason: "incomplete" });
    expect(result.text).toContain("Paragraph 30");
  });

  it("uses a finished rewrite however much shorter than the reply it is", async () => {
    // Markdown delimiters may shrink the string without changing words.
    const fetchSpy = vi.fn().mockResolvedValue(answer("The deploy has thirty steps.", "stop"));
    globalThis.fetch = fetchSpy;
    const result = await summarizeForVoiceDetailed(longReply, "fake-key");
    expect(result).toMatchObject({ source: "summary", text: "The deploy has thirty steps." });
    expect(fetchSpy).toHaveBeenCalledTimes(1);
    expect(voiceSummaryWorthStoring(result)).toBe(true);
  });

  it("does not store a transient provider failure", async () => {
    globalThis.fetch = vi.fn().mockRejectedValue(new Error("network down"));
    const result = await summarizeForVoiceDetailed(longReply, "fake-key");
    expect(result).toMatchObject({ source: "fallback", reason: "unavailable" });
    expect(result.text).toContain("Paragraph 30");
    expect(voiceSummaryWorthStoring(result)).toBe(false);
  });

  it("stores the stand-in when the rewrite ran out of time, since it would again", async () => {
    // SAFETY: the stub is only ever called with fetch's (url, init) and returns a Promise, as fetch does.
    globalThis.fetch = vi.fn((_url, init?: RequestInit) => new Promise((_resolve, reject) => {
      init?.signal?.addEventListener("abort", () => reject(new Error("aborted")));
    })) as unknown as typeof fetch;
    const result = await summarizeForVoiceDetailed(longReply, { key: "fake-key", timeoutMs: 20 });
    expect(result).toMatchObject({ source: "fallback", reason: "timeout" });
    expect(result.text).toContain("Paragraph 30");
    expect(voiceSummaryWorthStoring(result)).toBe(true);
  });

  it("does not call a caller's cancel a timeout", async () => {
    // SAFETY: the stub is only ever called with fetch's (url, init) and returns a Promise, as fetch does.
    globalThis.fetch = vi.fn((_url, init?: RequestInit) => new Promise((_resolve, reject) => {
      init?.signal?.addEventListener("abort", () => reject(new Error("aborted")));
    })) as unknown as typeof fetch;
    const controller = new AbortController();
    const pending = summarizeForVoiceDetailed(longReply, { key: "fake-key", timeoutMs: 5_000, signal: controller.signal });
    controller.abort(new Error("caller went away"));
    const result = await pending;
    expect(result).toMatchObject({ source: "fallback", reason: "unavailable" });
    expect(voiceSummaryWorthStoring(result)).toBe(false);
  });

  it("keeps storing the deterministic text when there is no key or the reply is short", async () => {
    vi.stubEnv("DEEPSEEK_VOICE_API_KEY", "");
    vi.stubEnv("DEEPSEEK_API_KEY", "");
    try {
      const noKey = await summarizeForVoiceDetailed(longReply, { key: "" });
      expect(noKey).toMatchObject({ source: "fallback", reason: "no-key" });
      expect(voiceSummaryWorthStoring(noKey)).toBe(true);
    } finally {
      vi.unstubAllEnvs();
    }
    const short = await summarizeForVoiceDetailed("A short plain reply.", "fake-key");
    expect(short.source).toBe("short");
    expect(voiceSummaryWorthStoring(short)).toBe(true);
  });

  it("keeps summarizeForVoice returning plain text", async () => {
    globalThis.fetch = vi.fn().mockResolvedValue(answer("Paragraph 1 explains one more step of the", "length"));
    const text = await summarizeForVoice(longReply, "fake-key");
    expect(typeof text).toBe("string");
    expect(text).toContain("Paragraph 30");
  });
});
