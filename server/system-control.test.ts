import { describe, expect, it, vi } from "vitest";
import { ControlConflict, createSystemControl, reserveSystemShutdown } from "./system-control.ts";

const targets = [{ key: "shared", label: "Shared" }, { key: "bot:a", label: "Bot A" }];
function fixture() {
  const states = new Map([["shared", "running"], ["bot:a", "running"]]);
  let busy = false;
  let owner: string | undefined;
  const action = vi.fn(async (kind: "stop" | "run" | "start" | "restart", target: (typeof targets)[number]) => {
    states.set(target.key, kind === "stop" ? "stopped" : "running");
  });
  const control = createSystemControl({
    targets: () => targets,
    status: async (target) => ({ container: states.get(target.key) ?? "missing" }),
    owner: () => owner,
    busy: () => busy,
    action,
    afterStop: vi.fn(),
  });
  return { control, action, states, setBusy: (value: boolean) => { busy = value; }, setOwner: (value?: string) => { owner = value; } };
}

describe("system control", () => {
  it("fences new work before VM inspection and restores admission on failure", async () => {
    const f = fixture();
    let admitting = true;
    let enteredInspection = false;
    let releaseInspection!: () => void;
    const pause = new Promise<void>((resolve) => { releaseInspection = resolve; });
    const reservation = reserveSystemShutdown({
      guard: () => f.control.guard(),
      activeWorkCount: () => 0,
      fence: () => { admitting = false; },
      unfence: () => { admitting = true; },
    });
    const inspect = async () => {
      enteredInspection = true;
      await pause;
      if (admitting) f.setBusy(true);
      await f.control.stopAll();
    };
    const running = inspect();
    expect(enteredInspection).toBe(true);
    expect(admitting).toBe(false);
    releaseInspection();
    await running;
    reservation.release();
    expect(admitting).toBe(true);
  });

  it("refuses other admitted work without raising a shutdown fence", () => {
    const fence = vi.fn();
    expect(() => reserveSystemShutdown({
      guard: () => {}, activeWorkCount: () => 1, fence, unfence: () => {},
    })).toThrow(ControlConflict);
    expect(fence).not.toHaveBeenCalled();
  });

  // BF-2536: the owner asked for the bots that are working to be stopped and
  // the server to shut down afterwards, rather than for a refusal.  The count
  // is still the refusal whenever the caller cannot say what would happen to
  // the work, so the predicate is what decides it.
  it("reserves the shutdown when the caller can stop the work in flight", () => {
    const fence = vi.fn();
    const reservation = reserveSystemShutdown({
      guard: () => {},
      activeWorkCount: () => 2,
      canStopGracefully: () => true,
      fence,
      unfence: () => {},
    });
    expect(fence).toHaveBeenCalled();
    reservation.release();
  });

  it("still refuses when the caller cannot stop the work in flight", () => {
    const fence = vi.fn();
    expect(() => reserveSystemShutdown({
      guard: () => {},
      activeWorkCount: () => 2,
      canStopGracefully: () => false,
      fence,
      unfence: () => {},
    })).toThrow(/2 active operation\(s\) must finish/);
    expect(fence).not.toHaveBeenCalled();
  });

  // The owner's refusal on Oct 21, 2026 read "2 active operation(s) must
  // finish before the server can stop" while the Control app's confirmation
  // right above it said "0 bot turn(s) are active".  A bare total cannot be
  // acted on, so the refusal names the kinds instead.
  it("names the work that blocks a stop", () => {
    expect(() => reserveSystemShutdown({
      guard: () => {},
      activeWorkCount: () => 2,
      blockingWork: () => [
        { count: 1, label: "routine run" },
        { count: 1, label: "queued message" },
      ],
      fence: () => {}, unfence: () => {},
    })).toThrow(/2 active operation\(s\) must finish before the server can stop: 1 routine run, 1 queued message/);
  });

  it("pluralizes the blocking kinds", () => {
    expect(() => reserveSystemShutdown({
      guard: () => {},
      activeWorkCount: () => 3,
      blockingWork: () => [{ count: 3, label: "bot turn" }],
      fence: () => {}, unfence: () => {},
    })).toThrow(/: 3 bot turns$/);
  });

  // A caller that knows more than a count brings its own wording:  a graceful
  // stop knows which kinds it can carry across the restart, and the refusal
  // has to say why the server stays up rather than that something is busy.
  it("uses the caller's own refusal wording when it has one", () => {
    expect(() => reserveSystemShutdown({
      guard: () => {},
      activeWorkCount: () => 3,
      blockingWork: () => [{ count: 1, label: "room turn" }],
      canStopGracefully: () => false,
      refusal: () => "a room turn is in flight, so the server stays up",
      fence: () => {}, unfence: () => {},
    })).toThrow("a room turn is in flight, so the server stays up");
  });

  it("keeps the default refusal wording when the caller brings none", () => {
    expect(() => reserveSystemShutdown({
      guard: () => {},
      activeWorkCount: () => 2,
      fence: () => {}, unfence: () => {},
    })).toThrow("2 active operation(s) must finish before the server can stop");
  });

  it("keeps the bare count when the kinds are unknown", () => {
    expect(() => reserveSystemShutdown({
      guard: () => {},
      activeWorkCount: () => 2,
      fence: () => {}, unfence: () => {},
    })).toThrow("2 active operation(s) must finish before the server can stop");
  });

  it("does not name a kind it has no work for", () => {
    expect(() => reserveSystemShutdown({
      guard: () => {},
      activeWorkCount: () => 1,
      blockingWork: () => [
        { count: 0, label: "routine run" },
        { count: 1, label: "bot turn" },
      ],
      fence: () => {}, unfence: () => {},
    })).toThrow(/: 1 bot turn$/);
  });

  it("refuses active work before touching a VM", async () => {
    const f = fixture();
    f.setBusy(true);
    await expect(f.control.stopAll()).rejects.toBeInstanceOf(ControlConflict);
    expect(f.action).not.toHaveBeenCalled();
    f.setBusy(false);
    f.setOwner("bot-a");
    await expect(f.control.stopAll()).rejects.toBeInstanceOf(ControlConflict);
    expect(f.action).not.toHaveBeenCalled();
  });

  it("stops shared and per-bot VMs without removing disks", async () => {
    const f = fixture();
    await expect(f.control.stopAll()).resolves.toEqual({ stopped: true });
    expect(f.action.mock.calls.map(([kind, target]) => [kind, target.key])).toEqual([
      ["stop", "shared"], ["stop", "bot:a"],
    ]);
  });

  it("recreates a stopped shared desktop via restart when startShared is called", async () => {
    const f = fixture();
    f.states.set("shared", "stopped");
    await expect(f.control.startShared()).resolves.toMatchObject({ key: "shared", running: true, state: "running" });
    expect(f.action.mock.calls.map(([kind, target]) => [kind, target.key])).toEqual([["restart", "shared"]]);
  });

  it("restarts the shared VM via restartShared", async () => {
    const f = fixture();
    f.states.set("shared", "running");
    await expect(f.control.restartShared()).resolves.toMatchObject({ key: "shared", running: true, state: "running" });
    expect(f.action.mock.calls.map(([kind, target]) => [kind, target.key])).toEqual([["restart", "shared"]]);
  });

  it("starts a never-started shared VM without recreating it", async () => {
    const f = fixture();
    f.states.set("shared", "created");
    await expect(f.control.startShared()).resolves.toMatchObject({ key: "shared", running: true });
    expect(f.action.mock.calls.map(([kind]) => kind)).toEqual(["start"]);
  });

  it("reports a partial stop failure", async () => {
    const f = fixture();
    f.action.mockImplementationOnce(async () => { throw new Error("runtime unavailable"); });
    await expect(f.control.stopAll()).rejects.toThrow(/Shared: runtime unavailable/);
    expect(f.action).toHaveBeenCalledTimes(2);
  });

  it("re-checks admission between VM targets", async () => {
    const f = fixture();
    f.action.mockImplementationOnce(async (_kind, target) => {
      f.states.set(target.key, "stopped");
      f.setBusy(true);
    });
    await expect(f.control.stopAll()).rejects.toBeInstanceOf(ControlConflict);
    expect(f.action).toHaveBeenCalledTimes(1);
    expect(f.states.get("bot:a")).toBe("running");
  });

  it("reads every target in one shared pass when the caller can batch it", async () => {
    const status = vi.fn(async (_target: (typeof targets)[number]) => ({ container: "running" }));
    const statusAll = vi.fn(async (list: (typeof targets)[number][]) =>
      new Map(list.map((target) => [target.key, { container: "running" }])));
    const control = createSystemControl({
      targets: () => targets,
      status,
      statusAll,
      owner: () => undefined,
      busy: () => false,
      action: vi.fn(async () => {}),
      afterStop: vi.fn(),
    });

    await expect(control.list()).resolves.toEqual([
      { key: "shared", name: "Shared", running: true, state: "running" },
      { key: "bot:a", name: "Bot A", running: true, state: "running" },
    ]);
    expect(statusAll).toHaveBeenCalledTimes(1);
    expect(status).not.toHaveBeenCalled();
  });

  it("falls back to the per-target read for a target the shared pass did not answer", async () => {
    const status = vi.fn(async (target: (typeof targets)[number]) =>
      ({ container: target.key === "bot:a" ? "stopped" : "running" }));
    const control = createSystemControl({
      targets: () => targets,
      status,
      statusAll: async (list) => new Map([[list[0]!.key, { container: "running" }]]),
      owner: () => undefined,
      busy: () => false,
      action: vi.fn(async () => {}),
      afterStop: vi.fn(),
    });

    await expect(control.list()).resolves.toEqual([
      { key: "shared", name: "Shared", running: true, state: "running" },
      { key: "bot:a", name: "Bot A", running: false, state: "stopped" },
    ]);
    expect(status).toHaveBeenCalledTimes(1);
    expect(status).toHaveBeenCalledWith(targets[1]);
  });

  it("supports Remote VM targets with host metadata and custom kindLabel wording", async () => {
    const actions: string[] = [];
    const remoteTargets = [{ key: "shared", label: "Shared Remote VM" }];
    const remote = createSystemControl({
      kindLabel: "Remote VM",
      targets: () => remoteTargets,
      status: async () => ({
        container: "stopped",
        ready: false,
        desktopReady: false,
        container_name: "botfleet-vps-shared",
        runtime: "vps",
        host: "fleet-vps",
      }),
      owner: () => undefined,
      busy: () => false,
      action: async (verb, target) => { actions.push(`${verb}:${target.key}`); },
      afterStop: () => {},
    });

    await expect(remote.list()).resolves.toEqual([
      {
        key: "shared",
        name: "Shared Remote VM",
        running: false,
        state: "stopped",
        ready: false,
        desktopReady: false,
        containerName: "botfleet-vps-shared",
        runtime: "vps",
        host: "fleet-vps",
      },
    ]);
    await expect(remote.startShared()).resolves.toEqual({
      key: "shared",
      name: "Shared Remote VM",
      running: true,
      state: "running",
    });
    expect(actions).toEqual(["restart:shared"]);

    const busyRemote = createSystemControl({
      kindLabel: "Remote VM",
      targets: () => remoteTargets,
      status: async () => ({ container: "running" }),
      owner: () => "bot-1",
      busy: () => false,
      action: async () => {},
      afterStop: () => {},
    });
    await expect(busyRemote.stopAll()).rejects.toThrow("the Remote VM Shared Remote VM is being used by a bot");
  });
});
