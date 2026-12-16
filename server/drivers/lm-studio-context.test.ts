import { afterEach, expect, it, vi } from "vitest";
import { fetchLmStudioContextWindows } from "./lm-studio-context.ts";
import { probeLocalInjects } from "./local-inject.ts";

afterEach(() => { vi.unstubAllGlobals(); });

it.each([null, {}, { models: "not-an-array" }, { models: [{ key: 3 }] }])(
  "stops at a malformed native response without another authenticated probe (%j)",
  async (body) => {
    const fetchMock = vi.fn(async () => Response.json(body));
    vi.stubGlobal("fetch", fetchMock);
    const windows = await fetchLmStudioContextWindows(new URL("http://127.0.0.1:1234/v1"), "fixture", new AbortController().signal);
    expect(windows.size).toBe(0);
    expect(fetchMock).toHaveBeenCalledTimes(1);
  },
);

it("preserves the independent catalog but rejects loaded flags and models from invalid native metadata", async () => {
  const fetchMock = vi.fn(async (input: string | URL | Request) => {
    const url = new URL(String(input));
    if (url.port !== "1234") return new Response(null, { status: 404 });
    if (url.pathname === "/v1/models") return Response.json({ data: [{ id: "local" }] });
    return Response.json({ data: [{ id: "local", state: "loaded" }, { id: "ghost" }], models: "invalid" });
  });
  const found = await probeLocalInjects({}, fetchMock);
  expect(found.filter((m) => m.host === "lmstudio")).toEqual([
    expect.objectContaining({ model: "local", loaded: false }),
  ]);
});
