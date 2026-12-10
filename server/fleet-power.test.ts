// Fleet power: Power All Down snapshots the powered-on set and turns it off;
// Power All Up restores exactly that set — never a bot that was already off.
// The snapshot persists beside the roster, so it survives a server restart
// between the down and the up.
import { existsSync, readFileSync, rmSync } from "node:fs";
import { join } from "node:path";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";

import {
  FLEET_POWER_DOWN_LABEL,
  FLEET_POWER_NO_SNAPSHOT,
  FLEET_POWER_UP_LABEL,
  parseFleetPowerSnapshot,
} from "../shared/bot-power.ts";
import { DATA_DIR } from "./config.ts";
import type { ModelSelection } from "./contracts.ts";
import { Store } from "./store.ts";

const selection = (): ModelSelection => ({ instanceId: "claude", model: "claude-sonnet-5" });

// Same harness contract as store.test.ts: one fixed DATA_DIR wiped per test,
// fake timers scoped to setTimeout/clearTimeout so the save debounce never
// fires on its own.
beforeEach(() => {
  vi.useFakeTimers({ toFake: ["setTimeout", "clearTimeout"] });
  rmSync(DATA_DIR, { recursive: true, force: true });
});

afterEach(() => {
  vi.useRealTimers();
});

const SNAPSHOT_FILE = join(DATA_DIR, "fleet-power.json");

function seedMixedRoster(store: Store) {
  const alpha = store.createBot({ name: "Alpha" });
  const bravo = store.createBot({ name: "Bravo" });
  const charlie = store.createBot({ name: "Charlie" });
  store.patchBot(bravo.id, { off: true });
  store.flushBotsNow();
  return { alpha, bravo, charlie };
}

const onIds = (store: Store) => store.bots.filter((b) => b.off !== true).map((b) => b.id);

describe("parseFleetPowerSnapshot", () => {
  it("accepts a well-formed snapshot and dedupes ids in order", () => {
    expect(
      parseFleetPowerSnapshot({ version: 1, takenAt: "2026-12-09T23:19:00.000Z", botIds: ["a", "b", "a"] }),
    ).toEqual({ version: 1, takenAt: "2026-12-09T23:19:00.000Z", botIds: ["a", "b"] });
  });

  it("refuses anything malformed instead of throwing", () => {
    for (const bad of [
      null,
      undefined,
      [],
      "snapshot",
      { version: 2, takenAt: "2026-12-09T23:19:00.000Z", botIds: [] },
      { version: 1, takenAt: "not a date", botIds: [] },
      { version: 1, takenAt: "2026-12-09T23:19:00.000Z", botIds: "a" },
      { version: 1, takenAt: "2026-12-09T23:19:00.000Z", botIds: ["a", 7] },
      { version: 1, takenAt: "2026-12-09T23:19:00.000Z", botIds: [""] },
    ]) {
      expect(parseFleetPowerSnapshot(bad)).toBeNull();
    }
  });
});

describe("fleet power copy", () => {
  it("labels are Title Case and the refusal uses the real sentence gap", () => {
    expect(FLEET_POWER_DOWN_LABEL).toBe("Power All Down");
    expect(FLEET_POWER_UP_LABEL).toBe("Power All Up");
    expect(FLEET_POWER_NO_SNAPSHOT).toContain("\u00A0 ");
    expect(FLEET_POWER_NO_SNAPSHOT).not.toContain("&nbsp;");
  });
});

describe("Store fleet power", () => {
  it("power-down snapshots exactly the powered-on set and turns it off", () => {
    const store = new Store(selection);
    const { alpha, bravo, charlie } = seedMixedRoster(store);
    const before = onIds(store);
    expect([...before].sort()).toEqual([alpha.id, charlie.id].sort());

    const { snapshot, turnedOff } = store.powerDownFleet("2026-12-09T23:19:00.000Z");

    expect(snapshot).toEqual({ version: 1, takenAt: "2026-12-09T23:19:00.000Z", botIds: before });
    expect(turnedOff.map((b) => b.id)).toEqual(before);
    expect(onIds(store)).toEqual([]);
    expect(store.bot(bravo.id)?.off).toBe(true);
    // The snapshot is on disk, not just in memory.
    expect(JSON.parse(readFileSync(SNAPSHOT_FILE, "utf8"))).toEqual(snapshot);
  });

  it("the snapshot survives a restart, and power-up restores the identical powered-on set", () => {
    const store = new Store(selection);
    const { bravo } = seedMixedRoster(store);
    const before = onIds(store);
    store.powerDownFleet("2026-12-09T23:19:00.000Z");

    // A new Store over the same data dir is the restart.
    const restarted = new Store(selection);
    expect(restarted.fleetPowerSnapshot()?.botIds).toEqual(before);
    expect(onIds(restarted)).toEqual([]);

    const result = restarted.powerUpFleet();
    expect(result?.restored.map((b) => b.id)).toEqual(before);
    expect(result?.skippedIds).toEqual([]);
    expect(onIds(restarted)).toEqual(before);
    // Bravo was off before the power-down and stays off.
    expect(restarted.bot(bravo.id)?.off).toBe(true);
    // The snapshot is consumed: the file is gone and a second up has nothing.
    expect(existsSync(SNAPSHOT_FILE)).toBe(false);
    expect(restarted.powerUpFleet()).toBeNull();
  });

  it("power-up never turns anything off, and skips bots deleted while down", () => {
    const store = new Store(selection);
    const { alpha, bravo, charlie } = seedMixedRoster(store);
    store.powerDownFleet("2026-12-09T23:19:00.000Z");
    // While the fleet is down: Bravo is turned on by hand, Charlie is deleted.
    store.patchBot(bravo.id, { off: false });
    store.bots = store.bots.filter((b) => b.id !== charlie.id);

    const result = store.powerUpFleet();
    expect(result?.restored.map((b) => b.id)).toEqual([alpha.id]);
    expect(result?.skippedIds).toEqual([charlie.id]);
    // Bravo's manual turn-on is untouched — power-up only ever turns on.
    expect(store.bot(bravo.id)?.off).toBe(false);
  });

  it("a second power-down replaces the snapshot with the then-running set", () => {
    const store = new Store(selection);
    const { alpha, charlie } = seedMixedRoster(store);
    store.powerDownFleet("2026-12-09T23:19:00.000Z");
    store.powerUpFleet();
    store.patchBot(charlie.id, { off: true });

    const { snapshot } = store.powerDownFleet("2026-12-10T08:00:00.000Z");
    expect(snapshot.botIds).toEqual([alpha.id]);
    expect(store.fleetPowerSnapshot()?.takenAt).toBe("2026-12-10T08:00:00.000Z");
  });

  it("power-down with nobody running still records an empty snapshot", () => {
    const store = new Store(selection);
    const { alpha } = seedMixedRoster(store);
    store.patchBot(alpha.id, { off: true });
    store.patchBot(store.bots.find((b) => b.name === "Charlie")!.id, { off: true });

    const { snapshot, turnedOff } = store.powerDownFleet("2026-12-09T23:19:00.000Z");
    expect(snapshot.botIds).toEqual([]);
    expect(turnedOff).toEqual([]);
    const result = store.powerUpFleet();
    expect(result?.restored).toEqual([]);
    expect(store.powerUpFleet()).toBeNull();
  });
});
