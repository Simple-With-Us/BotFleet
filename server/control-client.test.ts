import { describe, expect, it } from "vitest";

import {
  CONTROL_REFUSAL_PLAIN,
  CONTROL_UNCONFIRMED,
  controlRefusal,
  createControlClient,
} from "./control-client.ts";

describe("createControlClient", () => {
  function control(fetchImpl: typeof fetch) {
    return createControlClient({ url: "http://127.0.0.1:9/control", token: "fixture", fetchImpl });
  }

  it("counts streamed bytes even if a small Content-Length is advertised", async () => {
    let cancelled = 0;
    let pulls = 0;
    const client = control(async () => {
      let chunk = 0;
      const stream = new ReadableStream<Uint8Array>({
        pull(controller) {
          pulls++;
          if (chunk++ === 0) {
            controller.enqueue(new TextEncoder().encode('{"held":false,"helpOpen":false,"requestId":"ok","note":"'));
          } else if (chunk === 2) {
            controller.enqueue(new TextEncoder().encode("é".repeat(33_000) + '"}'));
          } else {
            controller.close();
          }
        },
        cancel() { cancelled++; },
      }, { highWaterMark: 0 });
      return new Response(stream, { headers: { "content-length": "32" } });
    });
    await expect(client.state(true)).resolves.toEqual({
      held: true, helpOpen: false, blockedReason: CONTROL_UNCONFIRMED,
    });
    await expect(client.requestHelp("Need help")).resolves.toBeNull();
    expect(pulls).toBe(4);
    expect(cancelled).toBe(2);
  });

  it.each([302, 503])("releases ignored replies for state, help and expiry at HTTP %i", async (status) => {
    const cancelled: string[] = [];
    const client = control(async (_url, init) => new Response(new ReadableStream({
      cancel() { cancelled.push(init?.method ?? "GET"); },
    }), { status }));
    await expect(client.state(true)).resolves.toMatchObject({ held: true, blockedReason: CONTROL_UNCONFIRMED });
    await expect(client.requestHelp("Need help")).resolves.toBeNull();
    await client.expireHelp("request");
    expect(cancelled).toEqual(["GET", "POST", "DELETE"]);
  });

  it("reads a bounded UTF-8 reply and drops the expiry body even on success", async () => {
    let released = false;
    const client = control(async (_url, init) => {
      if (init?.method === "DELETE") {
        return new Response(new ReadableStream({ cancel() { released = true; } }));
      }
      const state = { held: false, helpOpen: true };
      const payload = JSON.stringify(init?.method === "POST" ? { ...state, requestId: "aç" } : state);
      const bytes = new TextEncoder().encode("\uFEFF" + payload);
      const body = new Uint8Array(64 * 1024).fill(32);
      body.set(bytes);
      const split = init?.method === "POST" ? bytes.indexOf(0xc3) + 1 : bytes.length;
      return new Response(new ReadableStream({
        start(controller) {
          controller.enqueue(body.slice(0, split));
          controller.enqueue(body.slice(split));
          controller.close();
        },
      }));
    });
    await expect(client.state(true)).resolves.toEqual({ held: false, helpOpen: true });
    await expect(client.requestHelp("Need help")).resolves.toBe("aç");
    await client.expireHelp("aç");
    expect(released).toBe(true);
  });

  it("stays disengaged when URL or token is missing", async () => {
    const client = createControlClient({
      url: "",
      token: "",
      fetchImpl: async () => {
        throw new Error("must not fetch when unconfigured");
      },
    });
    expect(client.configured).toBe(false);
    await expect(client.state(true)).resolves.toEqual({ held: false, helpOpen: false });
  });

  it("fails closed as unconfirmed when the harness fetch throws", async () => {
    const client = createControlClient({
      url: "http://127.0.0.1:9/control",
      token: "test-token",
      fetchImpl: async () => {
        throw new Error("harness down");
      },
    });
    const state = await client.state(true);
    expect(state).toEqual({ held: true, helpOpen: false, blockedReason: CONTROL_UNCONFIRMED });
    expect(controlRefusal(state)).toBe(CONTROL_UNCONFIRMED);
    expect(controlRefusal(state)).not.toBe(CONTROL_REFUSAL_PLAIN);
  });

  it("fails closed as unconfirmed when the harness returns non-ok", async () => {
    const client = createControlClient({
      url: "http://127.0.0.1:9/control",
      token: "test-token",
      fetchImpl: async () => new Response("nope", { status: 503 }),
    });
    await expect(client.state(true)).resolves.toEqual({
      held: true,
      helpOpen: false,
      blockedReason: CONTROL_UNCONFIRMED,
    });
  });

  it("fails closed as unconfirmed when the body is not a hold", async () => {
    const client = createControlClient({
      url: "http://127.0.0.1:9/control",
      token: "test-token",
      fetchImpl: async () => new Response("not-json", { status: 200 }),
    });
    await expect(client.state(true)).resolves.toEqual({
      held: true,
      helpOpen: false,
      blockedReason: CONTROL_UNCONFIRMED,
    });
  });

  it.each([
    ["a missing flag", { held: false }],
    ["a coerced flag", { held: "false", helpOpen: false }],
    ["an unknown reason", { held: false, helpOpen: false, reason: "busy" }],
    ["a malformed explanation", { held: false, helpOpen: false, blockedReason: {} }],
    ["a person's hold on a free computer", { held: false, helpOpen: false, reason: "person" }],
    ["a blocking explanation on a free computer", { held: false, helpOpen: false, blockedReason: "busy" }],
    ["competing explanations", { held: true, helpOpen: false, reason: "person", blockedReason: "busy" }],
    ["a help request reply", { held: false, helpOpen: true, requestId: "help-1" }],
  ])("fails closed when the state reply has %s", async (_description, body) => {
    const client = control(async () => Response.json(body));
    await expect(client.state(true)).resolves.toEqual({
      held: true, helpOpen: false, blockedReason: CONTROL_UNCONFIRMED,
    });
  });

  it.each([
    ["no lease ID", { held: false, helpOpen: true }],
    ["only a lease ID", { requestId: "help-1" }],
    ["a closed help request", { held: false, helpOpen: false, requestId: "help-1" }],
    ["a malformed flag", { held: "false", helpOpen: true, requestId: "help-1" }],
    ["a blank lease ID", { held: false, helpOpen: true, requestId: "  " }],
    ["a state-only reason", { held: true, helpOpen: true, requestId: "help-1", reason: "person" }],
  ])("ignores a help reply with %s", async (_description, body) => {
    const client = control(async () => Response.json(body));
    await expect(client.requestHelp("Need help")).resolves.toBeNull();
  });

  it("does not call a hold a person unless the harness says so", async () => {
    const client = createControlClient({
      url: "http://127.0.0.1:9/control",
      token: "test-token",
      fetchImpl: async () =>
        new Response(JSON.stringify({ held: true, helpOpen: false }), {
          status: 200,
          headers: { "content-type": "application/json" },
        }),
    });
    const state = await client.state(true);
    expect(state.reason).toBeUndefined();
    expect(controlRefusal(state)).toBe(CONTROL_UNCONFIRMED);
  });

  it("keeps a person's hold in the harness's own words", async () => {
    const client = createControlClient({
      url: "http://127.0.0.1:9/control",
      token: "test-token",
      fetchImpl: async () =>
        new Response(JSON.stringify({ held: true, helpOpen: true, reason: "person" }), {
          status: 200,
          headers: { "content-type": "application/json" },
        }),
    });
    const state = await client.state(true);
    expect(state).toEqual({ held: true, helpOpen: true, reason: "person" });
    expect(controlRefusal(state)).toBe(CONTROL_REFUSAL_PLAIN);
  });

  it("returns the harness hold when the read succeeds", async () => {
    const client = createControlClient({
      url: "http://127.0.0.1:9/control",
      token: "test-token",
      fetchImpl: async () =>
        new Response(JSON.stringify({ held: false, helpOpen: true }), {
          status: 200,
          headers: { "content-type": "application/json" },
        }),
    });
    await expect(client.state(true)).resolves.toEqual({ held: false, helpOpen: true });
  });

  it("waits out a slow honest answer instead of calling it a person", async () => {
    const client = createControlClient({
      url: "http://127.0.0.1:9/control",
      token: "test-token",
      timeoutMs: 1_000,
      fetchImpl: async () => {
        await new Promise((resolve) => setTimeout(resolve, 40));
        return new Response(JSON.stringify({ held: true, helpOpen: false, blockedReason: " busy " }), {
          status: 200,
          headers: { "content-type": "application/json" },
        });
      },
    });
    const state = await client.state(true);
    expect(state).toEqual({ held: true, helpOpen: false, blockedReason: "busy" });
    expect(controlRefusal(state)).not.toBe(CONTROL_REFUSAL_PLAIN);
  });

  it("asks for an immediate read when a help poll must not wait out a hold", async () => {
    const seen: string[] = [];
    const client = createControlClient({
      url: "http://127.0.0.1:9/api/internal/computer-control?botId=b1",
      token: "test-token",
      fetchImpl: async (input) => {
        seen.push(String(input));
        return new Response(JSON.stringify({ held: true, helpOpen: false, reason: "person" }), {
          status: 200,
          headers: { "content-type": "application/json" },
        });
      },
    });
    await client.state(true, false);
    await client.state(true);
    expect(seen[0]).toContain("immediate=1");
    expect(seen[1]).not.toContain("immediate=1");
  });
});
