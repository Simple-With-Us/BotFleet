import { mkdtempSync } from "node:fs";
import { createServer } from "node:net";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { setTimeout as delay } from "node:timers/promises";
import { fileURLToPath } from "node:url";
import { expect, it } from "vitest";
import { z } from "zod";

import type { JsonValue } from "./schema.ts";
import { removeTempDir, spawnDetached, waitForExit } from "./testing/cleanup.ts";
import { harnessReady } from "./testing/harness-ready.ts";

async function freePort(): Promise<number> {
  const listener = createServer();
  await new Promise<void>((resolve, reject) => {
    listener.once("error", reject);
    listener.listen(0, "127.0.0.1", resolve);
  });
  const address = listener.address();
  await new Promise<void>((resolve, reject) => {
    listener.close((error) => error ? reject(error) : resolve());
  });
  if (!address || typeof address === "string") throw new Error("Missing fixture port");
  return address.port;
}

const botRecord = z.object({ id: z.string(), chiefOfStaff: z.boolean().optional(), hidden: z.boolean().optional() });
const botResponse = z.object({ bot: botRecord });
const fleetResponse = z.object({ bots: z.array(botRecord), groups: z.array(z.object({ id: z.string() })) });
const playbookResponse = z.object({ markdown: z.string() });

it("previews without writes, imports the same playbook, and preserves a newer chief on undo", { timeout: 60_000 }, async () => {
  const port = await freePort();
  const base = `http://127.0.0.1:${port}`;
  const home = mkdtempSync(join(tmpdir(), "bf-team-preview-"));
  const child = spawnDetached(process.execPath, [fileURLToPath(new URL("./index.ts", import.meta.url))], {
    cwd: fileURLToPath(new URL("../", import.meta.url)),
    env: {
      PATH: process.env.PATH,
      SystemRoot: process.env.SystemRoot,
      HOME: home,
      USERPROFILE: home,
      OMB_PORT: String(port),
      OMB_WEBHOOK_PORT: "0",
      OMB_STATIC_DIR: home,
      OMB_DISABLE_ANTIGRAVITY_QUOTA: "1",
    },
    stdio: "ignore",
  });
  try {
    const deadline = Date.now() + 45_000;
    while (!await harnessReady(base, 1_000)) {
      if (child.exitCode !== null || Date.now() >= deadline) throw new Error("Preview fixture failed to start");
      await delay(150);
    }
    async function post(path: string, body: JsonValue) {
      return fetch(`${base}${path}`, {
        method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify(body),
        signal: AbortSignal.timeout(5_000),
      });
    }
    async function counts() {
      const response = await fetch(`${base}/api/bots`, { signal: AbortSignal.timeout(5_000) });
      expect(response.status).toBe(200);
      const fleet = fleetResponse.parse(await response.json());
      return { bots: fleet.bots.length, rooms: fleet.groups.length };
    }
    expect((await post("/api/bots", {})).status).toBe(201);
    const before = await counts();
    const exported = await post("/api/teams/export", { format: "package", name: "Sample Team" });
    expect(exported.status).toBe(200);
    const { markdown } = playbookResponse.parse(await exported.json());
    const preview = await post("/api/teams/preview", markdown);
    expect(preview.status).toBe(200);
    expect(await preview.json()).toMatchObject({ kind: "package", name: "Sample Team", rooms: 0 });
    const invalid = { format: "botfleet.team", version: 999 };
    const refusal = await post("/api/teams/preview", invalid);
    expect(refusal.status).toBe(400);
    expect(await refusal.json()).toEqual({ error: "Team file version is not supported" });
    expect(await counts()).toEqual(before);
    expect((await post("/api/teams/import?mode=add", markdown)).status).toBe(201);
    expect(await counts()).toEqual({ bots: before.bots * 2, rooms: before.rooms });

    // Restoring a former chief must not displace one elected since import.
    const previous = await post("/api/bots", {});
    const { bot: formerChief } = botResponse.parse(await previous.json());
    async function patchBot(id: string, body: JsonValue, preserveChief = false) {
      const response = await fetch(`${base}/api/bots/${id}${preserveChief ? "?preserveSectionChief=true" : ""}`, {
        method: "PATCH", headers: { "content-type": "application/json" }, body: JSON.stringify(body),
        signal: AbortSignal.timeout(5_000),
      });
      expect(response.status).toBe(200);
      return botResponse.parse(await response.json()).bot;
    }
    expect(await patchBot(formerChief.id, { chiefOfStaff: true })).toMatchObject({ chiefOfStaff: true });
    expect((await post("/api/teams/import?mode=replace", markdown)).status).toBe(201);
    const created = await post("/api/bots", {});
    const { bot: currentChief } = botResponse.parse(await created.json());
    await patchBot(currentChief.id, { chiefOfStaff: true });
    const restored = await patchBot(formerChief.id, { hidden: false, chiefOfStaff: true }, true);
    expect(restored).toMatchObject({ hidden: false, chiefOfStaff: false });
    const response = await fetch(`${base}/api/bots`, { signal: AbortSignal.timeout(5_000) });
    const fleet = fleetResponse.parse(await response.json());
    expect(fleet.bots).toContainEqual(expect.objectContaining({ id: currentChief.id, chiefOfStaff: true }));
    await patchBot(currentChief.id, { chiefOfStaff: false });
    expect(await patchBot(formerChief.id, { hidden: false, chiefOfStaff: true }, true)).toMatchObject({ chiefOfStaff: true });
  } finally {
    await waitForExit(child, { signal: "SIGTERM" });
    removeTempDir(home);
  }
});
