import { describe, expect, it, vi } from "vitest";

import {
  BOT_DIRECTORY_API_URL,
  fetchBotDirectory,
  matchDirectoryBots,
  parseBotDirectory,
  type DirectoryBot,
} from "./bot-directory.ts";
import type { ProjectProfile } from "./project-scout.ts";

const entry = (over: Partial<Record<string, unknown>> = {}) => ({
  slug: "release-scribe",
  name: "Release Scribe",
  category: "Docs",
  integrations: ["GitHub"],
  prompt: "Set up a bot that drafts release notes.",
  detailUrl: "https://botdirectory.ai/bots/release-scribe/",
  ...over,
});

describe("parseBotDirectory", () => {
  it("accepts the published shape and keeps only the fields we use", () => {
    const bots = parseBotDirectory({ version: 1, bots: [entry({ contributor: "someone", addedAt: "2026" })] });
    expect(bots).toEqual([
      {
        slug: "release-scribe",
        name: "Release Scribe",
        category: "Docs",
        integrations: ["GitHub"],
        prompt: "Set up a bot that drafts release notes.",
        detailUrl: "https://botdirectory.ai/bots/release-scribe/",
      },
    ]);
  });

  it("drops malformed entries instead of failing the whole directory", () => {
    const bots = parseBotDirectory({
      version: 1,
      bots: [
        entry(),
        entry({ slug: "UPPER CASE" }),
        entry({ slug: "no-prompt", prompt: "" }),
        entry({ slug: "elsewhere", detailUrl: "https://evil.example/bots/x/" }),
        entry(), // duplicate slug
        "not an object",
      ],
    });
    expect(bots.map((bot) => bot.slug)).toEqual(["release-scribe"]);
  });

  it("retains entries without optional metadata and limits the valid integration names", () => {
    const required = { slug: "first", name: "One", prompt: "Set up", detailUrl: "https://botdirectory.ai/first" };
    const integrations = [false, null, {}, " ".repeat(3), "x".repeat(81), " Chat ", ...Array(25).fill("Code")];
    const bots = parseBotDirectory({ version: 1, bots: [required, entry({ integrations, category: 42 })] });
    expect(bots[0]).toEqual({ ...required, category: "", integrations: [] });
    expect(bots[1]).toMatchObject({ category: "", integrations: ["Chat", ...Array(19).fill("Code")] });
  });

  it("rejects a response that is not the directory", () => {
    expect(() => parseBotDirectory({ version: 2, bots: [] })).toThrow("not supported");
    expect(() => parseBotDirectory([])).toThrow("not supported");
  });
});

describe("fetchBotDirectory", () => {
  it("accepts a split UTF-8 byte order mark and retains the bot name", async () => {
    const bytes = new TextEncoder().encode("\uFEFF" + JSON.stringify({
      version: 1, bots: [entry({ name: "Café" })],
    }));
    const response = new Response(new ReadableStream({
      start(controller) {
        for (const byte of bytes) controller.enqueue(Uint8Array.of(byte));
        controller.close();
      },
    }));
    await expect(fetchBotDirectory(async () => response)).resolves.toMatchObject([{ name: "Café" }]);
    expect(response.body?.locked).toBe(false);
  });

  it.each([
    [503, "HTTP 503"],
    [200, "The bot directory response is too large"],
  ] as const)("releases a rejected HTTP %i stream before reading it", async (status, error) => {
    const cancel = vi.fn();
    const pull = vi.fn(() => { throw new Error("body should be discarded"); });
    const body = new ReadableStream<Uint8Array>({ cancel, pull }, { highWaterMark: 0 });
    const response = new Response(body, {
      status, headers: { "content-length": "1000001" },
    });
    await expect(fetchBotDirectory(async () => response)).rejects.toThrow(error);
    expect(pull).not.toHaveBeenCalled();
    expect(cancel).toHaveBeenCalledTimes(1);
    expect(body.locked).toBe(false);
  });

  it("checks the envelope while isolating invalid entries and ignoring vendor additions", async () => {
    const fetchValue = (value: unknown) => fetchBotDirectory(async () => Response.json(value));
    for (const body of [null, [], { version: "1", bots: [] }, { version: 1, bots: {} }]) {
      await expect(fetchValue(body)).rejects.toThrow("The bot directory response is not supported");
    }
    const items = [null, entry({ name: 7 }), entry({ future: true }), ...Array(197).fill(null), entry({ slug: "late" })];
    await expect(fetchValue({ version: 1, bots: items, generatedAt: 123 })).resolves.toEqual([entry()]);
  });

  it("leaves unrelated read failures intact", async () => {
    const failure = new Error("Provider response is too large");
    const broken = new ReadableStream<Uint8Array>({ start(controller) { controller.error(failure); } });
    await expect(fetchBotDirectory(async () => new Response(broken))).rejects.toBe(failure);
  });

  it("fetches, validates, and passes errors through", async () => {
    const ok = vi.fn(async () => new Response(JSON.stringify({ version: 1, bots: [entry()] })));
    await expect(fetchBotDirectory(ok as unknown as typeof fetch)).resolves.toHaveLength(1);
    expect(ok).toHaveBeenCalledWith(BOT_DIRECTORY_API_URL, expect.objectContaining({ redirect: "error" }));

    const down = vi.fn(async () => new Response("nope", { status: 503 }));
    await expect(fetchBotDirectory(down as unknown as typeof fetch)).rejects.toThrow("HTTP 503");
  });

  it("rejects an oversized response while reading, not after buffering it whole", async () => {
    // no content-length header on purpose: the announced-size shortcut must
    // not be the only guard. The stream never ends on its own — the fetch
    // has to bail the moment the cap is crossed, or this test times out.
    const chunk = new TextEncoder().encode("x".repeat(64 * 1024));
    let sent = 0;
    let cancelled = false;
    const endless = new ReadableStream<Uint8Array>({
      pull(controller) {
        sent += chunk.byteLength;
        controller.enqueue(chunk);
      },
      cancel() {
        cancelled = true;
      },
    });
    const big = vi.fn(async () => new Response(endless));
    await expect(fetchBotDirectory(big as unknown as typeof fetch)).rejects.toThrow(/^The bot directory response is too large$/);
    expect(cancelled).toBe(true);
    // barely past the 1 MB cap — nowhere near what an unbounded read would take
    expect(sent).toBeLessThan(2_000_000);

    const announced = vi.fn(async () =>
      new Response("{}", { headers: { "content-length": String(50_000_000) } }),
    );
    await expect(fetchBotDirectory(announced as unknown as typeof fetch)).rejects.toThrow(/^The bot directory response is too large$/);
  });
});

describe("matchDirectoryBots", () => {
  const profile: ProjectProfile = {
    name: "Shop",
    summary: "A storefront with payments.",
    stacks: ["TypeScript", "React"],
    signals: [{ role: "frontend", evidence: ["react"] }],
  };
  const bots: DirectoryBot[] = [
    { ...entry(), slug: "react-reviewer", name: "React Reviewer", category: "Engineering", integrations: ["GitHub"] } as DirectoryBot,
    { ...entry(), slug: "payments-auditor", name: "Payments Auditor", category: "Finance", integrations: ["Stripe"] } as DirectoryBot,
    { ...entry(), slug: "gig-closer", name: "Gig Closer", category: "Ops", integrations: ["QuickBooks"] } as DirectoryBot,
  ];

  it("returns only bots that overlap the profile, best match first, with the matched terms", () => {
    const matched = matchDirectoryBots(profile, bots);
    expect(matched.map((bot) => bot.slug)).toEqual(["react-reviewer", "payments-auditor"]);
    expect(matched[0]!.matched).toContain("react");
    expect(matched[1]!.matched).toContain("payments");
  });

  it("honors the limit", () => {
    expect(matchDirectoryBots(profile, bots, 1)).toHaveLength(1);
  });

  it("ignores stack names too short to mean anything as substrings", () => {
    const goProfile: ProjectProfile = { name: "svc", summary: "", stacks: ["Go"], signals: [] };
    const google = { ...entry(), slug: "google-helper", name: "Google Helper", category: "Ops", integrations: [] } as DirectoryBot;
    expect(matchDirectoryBots(goProfile, [google])).toEqual([]);
  });
});
