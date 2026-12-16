// Unit test for the DeepSeek balance fetcher. We don't want to hit the real
// API in tests, so global fetch is stubbed before the module loads.
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { PROVIDER_MODELS_MAX_BYTES } from "./drivers/provider-http.ts";

const fetchMock = vi.fn<(input: string | URL, init?: RequestInit) => Promise<Response>>();

beforeEach(() => {
  // The module captures `fetch` at call time, so stubbing globalThis.fetch
  // before each test is enough.
  vi.stubGlobal("fetch", fetchMock);
  fetchMock.mockReset();
  // Reset the module-level cache between tests so different (key, url) pairs
  // don't leak across cases.
  vi.resetModules();
});

afterEach(() => {
  vi.unstubAllGlobals();
  vi.restoreAllMocks();
});

async function loadModule() {
  // Re-import with the current fetch stub in place.
  return await import("./deepseek-balance.ts");
}

describe("getDeepSeekBalance", () => {
  it("returns a 'no key configured' snapshot when the key is empty", async () => {
    const mod = await loadModule();
    const result = await mod.getDeepSeekBalance("", "https://api.deepseek.com");
    expect(result.error).toBe("no key configured");
    expect(result.balanceUsd).toBeNull();
    expect(fetchMock).not.toHaveBeenCalled();
  });

  it("parses the USD balance_infos entry and reports availability", async () => {
    fetchMock.mockResolvedValueOnce(
      Response.json({
        is_available: true,
        balance_infos: [
          { currency: "CNY", total_balance: "1.00", granted_balance: "1.00", topped_up_balance: "0.00" },
          { currency: "USD", total_balance: "12.34", granted_balance: "10.00", topped_up_balance: "2.34" },
        ],
      }),
    );
    const mod = await loadModule();
    const result = await mod.getDeepSeekBalance("sk-test", "https://api.deepseek.com");
    expect(result.error).toBeNull();
    expect(result.balanceUsd).toBeCloseTo(12.34);
    expect(result.grantedUsd).toBeCloseTo(10);
    expect(result.toppedUpUsd).toBeCloseTo(2.34);
    expect(result.availability).toBe("available");
  });

  it("returns an error snapshot on a non-2xx response", async () => {
    fetchMock.mockResolvedValueOnce(new Response(null, { status: 401 }));
    const mod = await loadModule();
    const result = await mod.getDeepSeekBalance("sk-bad", "https://api.deepseek.com");
    expect(result.error).toBe("HTTP 401");
    expect(result.balanceUsd).toBeNull();
    expect(result.httpStatus).toBe(401);
  });

  it("reports a throttled balance read without treating the plan as exhausted", async () => {
    fetchMock.mockResolvedValueOnce(Response.json({ is_available: false }, { status: 429 }));
    const mod = await loadModule();
    const result = await mod.getDeepSeekBalance("fixture-only", "https://deepseek.example.test");
    expect(result).toMatchObject({
      availability: "unknown", balanceUsd: null, httpStatus: 429,
      error: "DeepSeek is rate limiting balance requests (HTTP 429).",
    });
    expect(fetchMock).toHaveBeenCalledOnce();
  });

  it("normalizes a host without a scheme to https", async () => {
    fetchMock.mockResolvedValueOnce(Response.json({ is_available: false, balance_infos: [] }));
    const mod = await loadModule();
    await mod.getDeepSeekBalance("sk-test", "proxy.example.test");
    const calledWith = fetchMock.mock.calls[0][0] as string;
    expect(calledWith.startsWith("https://proxy.example.test/user/balance")).toBe(true);
  });

  it("falls back to 'unknown' when the API does not include is_available or balance_infos", async () => {
    fetchMock.mockResolvedValueOnce(Response.json({ unrelated: true }));
    const mod = await loadModule();
    const result = await mod.getDeepSeekBalance("sk-test", "https://api.deepseek.com");
    expect(result.availability).toBe("unknown");
    expect(result.balanceUsd).toBeNull();
  });

  it("times out a hanging fetch instead of blocking /api/quotas forever", async () => {
    vi.useFakeTimers();
    try {
      // Simulates an unresponsive api.deepseek.com: the promise never
      // settles on its own, only when the module's own AbortController
      // fires — proving the 4s timeout, not the mock, ends the call.
      fetchMock.mockImplementationOnce(
        (_input, init) =>
          new Promise<Response>((_resolve, reject) => {
            init?.signal?.addEventListener("abort", () => {
              const err = new Error("This operation was aborted");
              err.name = "AbortError";
              reject(err);
            });
          }),
      );
      const mod = await loadModule();
      const pending = mod.getDeepSeekBalance("sk-test", "https://api.deepseek.com");
      await vi.advanceTimersByTimeAsync(4_000);
      const result = await pending;
      expect(result.error).toBe("timeout");
      expect(result.balanceUsd).toBeNull();
    } finally {
      vi.useRealTimers();
    }
  });

  it.each([
    { status: 200, error: "malformed response" },
    { status: 429, error: "DeepSeek is rate limiting balance requests (HTTP 429)." },
  ])("cancels a rejected balance body (HTTP $status)", async ({ status, error }) => {
    const cancel = vi.fn();
    fetchMock.mockResolvedValueOnce(new Response(new ReadableStream({
      pull(controller) {
        controller.enqueue(new Uint8Array(PROVIDER_MODELS_MAX_BYTES + 1));
      },
      cancel,
    }, { highWaterMark: 0 }), { status }));
    const mod = await loadModule();
    await expect(mod.getDeepSeekBalance("test", "https://api.deepseek.com"))
      .resolves.toMatchObject({ error, balanceUsd: null, availability: "unknown" });
    expect(cancel).toHaveBeenCalledOnce();
  });
});
