import { once } from "node:events";
import { createServer, type RequestListener } from "node:http";
import type { AddressInfo } from "node:net";
import { gzipSync } from "node:zlib";
import { describe, expect, it, vi } from "vitest";

import { recordEvents } from "../testing/events.ts";
import { fetchProviderModels } from "./model-discovery.ts";
import { OpenAICompatDriver, watchLocalModelServer } from "./openai-compat.ts";
import {
  fetchProvider,
  PROVIDER_COMPLETION_MAX_BYTES,
  PROVIDER_ERROR_MAX_BYTES,
  PROVIDER_MODELS_MAX_BYTES,
  PROVIDER_SSE_FRAME_MAX_BYTES,
  readProviderSseLines,
  readProviderText,
} from "./provider-http.ts";

async function usingLoopback(handle: RequestListener, test: (origin: string) => Promise<void>) {
  const server = createServer(handle);
  server.listen(0, "127.0.0.1");
  await once(server, "listening");
  // SAFETY: listening on a loopback TCP port returns an address rather than a pipe name.
  const address = server.address() as AddressInfo;
  try {
    await test(`http://127.0.0.1:${address.port}`);
  } finally {
    server.closeAllConnections();
    await new Promise<void>((resolve) => server.close(() => resolve()));
  }
}

function openAiFixture(url: string, replyWaitMinutes?: number) {
  return OpenAICompatDriver.create({
    instanceId: "custom-private-provider-fixture",
    displayName: "Local Fixture",
    enabled: true,
    config: { url, apiKeyEnv: "FIXTURE_KEY", models: ["fixture"], replyWaitMinutes },
    environment: { FIXTURE_KEY: "synthetic-provider-key" },
  });
}

describe("private provider HTTP", () => {
  it("rejects a same-origin redirect while preserving the original request's signal and headers", async () => {
    const cancel = vi.fn();
    const controller = new AbortController();
    const fetcher = vi.fn(async () => new Response(new ReadableStream({ cancel }), {
      status: 307,
      headers: { location: "/target" },
    }));
    await expect(fetchProvider("https://fixture.invalid/start", {
      headers: { authorization: "Bearer synthetic-provider-key" },
      redirect: "follow",
      signal: controller.signal,
    }, fetcher)).rejects.toThrow("Provider redirect refused (HTTP 307)");
    expect(fetcher).toHaveBeenCalledWith("https://fixture.invalid/start", {
      headers: { authorization: "Bearer synthetic-provider-key" },
      redirect: "manual",
      signal: controller.signal,
    });
    expect(cancel).toHaveBeenCalledOnce();
  });

  it.each([undefined, 60])("does not follow a redirect from the custom streaming endpoint (%s minute configuration)", async (wait) => {
    const requests: string[] = [];
    await usingLoopback((req, res) => {
      requests.push(req.url ?? "");
      req.resume();
      if (req.url === "/v1/chat/completions") {
        res.writeHead(307, { location: "/redirect-target" });
        res.end("redirect");
        return;
      }
      res.end("data: [DONE]\n");
    }, async (origin) => {
      const instance = await openAiFixture(`${origin}/v1`, wait);
      const events = recordEvents(instance.adapter);
      try {
        await instance.adapter.sendTurn({ threadId: "thread", text: "fixture", model: "fixture" });
        const completion = await events.until((event) => event.type === "turn.completed", 2_500);
        expect(completion).toMatchObject({ ok: false });
        expect(requests).toEqual(["/v1/chat/completions"]);
      } finally {
        events.stop();
        await instance.dispose();
      }
    });
  });

  it("counts a refused redirect as liveness without following it", async () => {
    vi.useFakeTimers();
    const fetcher = vi.fn(async () => new Response(null, {
      status: 307,
      headers: { location: "/target" },
    }));
    vi.stubGlobal("fetch", fetcher);
    const stop = new AbortController();
    const alive = vi.fn();
    const cleanup = watchLocalModelServer("http://127.0.0.1:1234/v1", "fixture-key", stop, 100, undefined, alive);
    try {
      await vi.advanceTimersByTimeAsync(100);
      expect(alive).toHaveBeenCalledOnce();
      expect(fetcher).toHaveBeenCalledExactlyOnceWith("http://127.0.0.1:1234/v1/models", expect.objectContaining({
        headers: new Headers({ authorization: "Bearer fixture-key" }),
        redirect: "manual",
      }));
      expect(stop.signal.aborted).toBe(false);
    } finally {
      cleanup();
      vi.unstubAllGlobals();
      vi.useRealTimers();
    }
  });

  it("does not retry unsupported streaming fields mentioned only in an oversized rejection", async () => {
    let attempts = 0;
    await usingLoopback((req, res) => {
      attempts++;
      req.resume();
      res.writeHead(400);
      res.end(`unsupported stream_options ${"x".repeat(PROVIDER_ERROR_MAX_BYTES)}`);
    }, async (origin) => {
      const instance = await openAiFixture(`${origin}/v1`);
      const events = recordEvents(instance.adapter);
      try {
        await instance.adapter.sendTurn({ threadId: "thread", text: "fixture", model: "fixture" });
        const completion = await events.until((event) => event.type === "turn.completed", 2_500);
        expect(completion).toMatchObject({ ok: false });
        expect(attempts).toBe(1);
      } finally {
        events.stop();
        await instance.dispose();
      }
    });
  });

  it("bounds decoded model and non-stream completion bytes even with small compressed bodies", async () => {
    const models = gzipSync(JSON.stringify({ data: [{ id: "fixture", name: "x".repeat(PROVIDER_MODELS_MAX_BYTES) }] }));
    const completion = gzipSync(JSON.stringify({
      choices: [{ message: { content: "x".repeat(PROVIDER_COMPLETION_MAX_BYTES) } }],
    }));
    await usingLoopback((req, res) => {
      req.resume();
      const compressed = req.url === "/v1/models" ? models : completion;
      res.writeHead(200, {
        "content-encoding": "gzip",
        "content-length": compressed.length,
        "content-type": "application/json",
      });
      res.end(compressed);
    }, async (origin) => {
      expect(await fetchProviderModels({ baseUrl: `${origin}/v1`, apiKey: "synthetic-provider-key" })).toEqual({ ok: false });
      const instance = await openAiFixture(`${origin}/v1`);
      try {
        expect(instance.generateText).toBeTypeOf("function");
        await expect(instance.generateText?.("fixture")).rejects.toThrow("Provider response is too large");
      } finally {
        await instance.dispose();
      }
    });
  });

  it("cancels a bounded reader as soon as an open-ended body goes over its limit", async () => {
    const cancel = vi.fn();
    const response = new Response(new ReadableStream({
      start(controller) {
        controller.enqueue(new Uint8Array(8));
        controller.enqueue(new Uint8Array(1));
      },
      cancel,
    }));
    await expect(readProviderText(response, 8)).rejects.toThrow("Provider response is too large");
    expect(cancel).toHaveBeenCalledOnce();
    expect(response.body?.locked).toBe(false);
  });

  it("preserves caller cancellation while an accepted body is still open", async () => {
    await usingLoopback((req, res) => {
      req.resume();
      res.writeHead(200);
      res.write("part of a response");
    }, async (origin) => {
      const abort = new AbortController();
      const response = await fetchProvider(origin, { signal: abort.signal });
      const pending = readProviderText(response, PROVIDER_ERROR_MAX_BYTES);
      abort.abort();
      await expect(pending).rejects.toMatchObject({ name: "AbortError" });
      expect(response.body?.locked).toBe(false);
    });
  });

  it("delivers split UTF-8, CRLF and an unterminated final frame without waiting for more bytes", async () => {
    const bytes = new TextEncoder().encode("data: é\r\n\ndata: [DONE]");
    const receive = vi.fn();
    const progress = vi.fn();
    const body = new ReadableStream<Uint8Array>({
      start(controller) {
        controller.enqueue(bytes.subarray(0, 7));
        controller.enqueue(bytes.subarray(7));
        controller.close();
      },
    });
    await readProviderSseLines(body, receive, progress);
    expect(receive.mock.calls.flat()).toEqual(["data: é", "", "data: [DONE]"]);
    expect(progress).toHaveBeenCalledTimes(2);
  });

  it("delivers preceding frames and cancels an oversized pending SSE line before parsing it", async () => {
    const receive = vi.fn();
    const cancel = vi.fn();
    const body = new ReadableStream<Uint8Array>({
      start(controller) {
        controller.enqueue(new TextEncoder().encode("data: fixture\n"));
        controller.enqueue(new Uint8Array(PROVIDER_SSE_FRAME_MAX_BYTES));
        controller.enqueue(new Uint8Array(1));
      },
      cancel,
    });
    await expect(readProviderSseLines(body, receive)).rejects.toThrow("Provider stream frame is too large");
    expect(receive.mock.calls.flat()).toEqual(["data: fixture"]);
    expect(cancel).toHaveBeenCalledOnce();
    expect(body.locked).toBe(false);
  });
});
