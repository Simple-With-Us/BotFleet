// What the Local VM card shows for the status payloads the harness really
// sends.  Static markup cannot run the card's own status poll, so this mounts
// it in a happy-dom document (the suite stays on the node environment because
// the store graph imports node:sqlite) with `/api/local-computer` answered by a
// fetch stub.  The payloads are the live harness's, not hand-tidied ones.

import { createElement } from "react";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { afterEach, describe, expect, it, vi } from "vitest";

vi.hoisted(() => {
  const happy = require("happy-dom");
  const win = new happy.Window({ url: "http://127.0.0.1:5199/" });
  const install: Array<[string, unknown]> = [
    ["window", win],
    ["document", win.document],
    ["HTMLElement", win.HTMLElement],
    ["Element", win.Element],
    ["Node", win.Node],
    ["Event", win.Event],
    ["MouseEvent", win.MouseEvent],
    ["MutationObserver", win.MutationObserver],
    ["DOMException", win.DOMException],
    ["getComputedStyle", win.getComputedStyle.bind(win)],
    ["requestAnimationFrame", win.requestAnimationFrame.bind(win)],
    ["cancelAnimationFrame", win.cancelAnimationFrame.bind(win)],
    ["IS_REACT_ACT_ENVIRONMENT", true],
  ];
  for (const [key, value] of install) Reflect.set(globalThis, key, value);
});

import { LocalVmRuntimeCard } from "./LocalVmRuntimeCard";
import { initialState, StoreContext, type ConfigStatus } from "@/state/store";

// The real store context with a hand-built config, the way
// RuntimeCardsVisualFixture mounts these cards: shared mode, Local VM on.
const config: ConfigStatus = {
  host: { platform: "darwin" },
  composio: { configured: false },
  box: { configured: false },
  rooms: { turnTimeoutMinutes: 60 },
  vps: { configured: false, sshAlias: "" },
  botDefaults: {
    computers: ["vm" as const],
    cloudBackend: "box",
    allowedComputers: ["vm" as const],
    computerProviders: { asciiBox: false, selfHostedVps: true, localVm: true, localMac: false },
  },
  localVm: { mode: "shared", maxInstances: 1, shareCliCredentials: false, allowHostTerminal: false },
};
const storeValue = {
  state: { ...initialState, config },
  dispatch: () => {},
  flushBotPatches: async () => {},
  refreshInstances: async () => {},
};
const mountCard = (
  providers: NonNullable<NonNullable<ConfigStatus["botDefaults"]>["computerProviders"]> = config.botDefaults!.computerProviders!,
) => {
  const botDefaults = config.botDefaults!;
  const testConfig: ConfigStatus = {
    ...config,
    botDefaults: {
      ...botDefaults,
      computers: botDefaults.computers,
      cloudBackend: botDefaults.cloudBackend,
      allowedComputers: botDefaults.allowedComputers,
      computerProviders: providers,
    },
  };
  return createElement(StoreContext.Provider, { value: { ...storeValue, state: { ...initialState, config: testConfig } } }, createElement(LocalVmRuntimeCard));
};

/** The status the live harness answered with on 2026-10-08, with OrbStack up:
 * the daemon answers, the BotFleet desktop image has never been built, and no
 * container exists yet.  `runtime` is "docker" (OrbStack's CLI); the harness's
 * answer also named it. */
const DAEMON_UP_NO_IMAGE = {
  platform: "darwin",
  runtime: "docker",
  available: ["docker"],
  daemonUp: true,
  image: false,
  imageMatches: false,
  managed: false,
  container: "missing",
  network: "unknown",
  security: "unknown",
  persistence: "unknown",
  desktopReady: false,
  ready: false,
  problem: "Prepare the CUA desktop image with Driver 0.20.0",
};

const realFetch = globalThis.fetch;
let root: Root | undefined;
let host: HTMLDivElement | undefined;

afterEach(() => {
  act(() => {
    root?.unmount();
  });
  host?.remove();
  root = undefined;
  host = undefined;
  globalThis.fetch = realFetch;
  vi.useRealTimers();
});

async function flush() {
  await act(async () => {
    await new Promise((resolve) => setTimeout(resolve, 0));
  });
}

/** Mount the card against `payload` and return what a person can read. */
async function readCard(payload: Record<string, unknown> | null, providers?: NonNullable<NonNullable<ConfigStatus["botDefaults"]>["computerProviders"]>) {
  globalThis.fetch = async () =>
    new Response(JSON.stringify(payload), {
      status: 200,
      headers: { "content-type": "application/json" },
    });
  host = document.createElement("div");
  document.body.appendChild(host);
  root = createRoot(host);
  await act(async () => {
    root!.render(mountCard(providers));
  });
  await flush();
  await flush();
  return {
    text: host.textContent ?? "",
    buttons: [...host.querySelectorAll("button")].map((button) => (button.textContent ?? "").trim()),
    pill: host.querySelector("span.rounded-full")?.textContent?.trim() ?? "",
  };
}

describe("LocalVmRuntimeCard with the daemon up and no image yet", () => {
  it("renders without throwing and offers the real next step", async () => {
    const card = await readCard(DAEMON_UP_NO_IMAGE);
    expect(card.buttons).toContain("Prepare Linux Desktop");
    expect(card.text).not.toMatch(/Something Went Wrong/i);
  });

  it("never says to start the runtime, because it is already running", async () => {
    const card = await readCard(DAEMON_UP_NO_IMAGE);
    expect(card.text).not.toMatch(/start docker first/i);
    expect(card.text).not.toMatch(/Open and start/i);
    expect(card.pill).not.toMatch(/^Start /);
  });

  it("names both steps in order: prepare the desktop, then create the VM", async () => {
    const card = await readCard(DAEMON_UP_NO_IMAGE);
    expect(card.pill).toBe("Next: prepare the Linux desktop, then create the VM");
    expect(card.text).toContain("Prepare the Linux desktop above first");
    expect(card.text).toContain("Then create the VM here");
    // Creating the VM is not offered until the image exists.
    expect(card.buttons).not.toContain("Create Local VM");
  });

  it("ignores a contradictory server problem that says to start a runtime the daemon is already running", async () => {
    const card = await readCard({ ...DAEMON_UP_NO_IMAGE, problem: "Start docker first" });
    expect(card.pill).toBe("Next: prepare the Linux desktop, then create the VM");
    expect(card.text).not.toMatch(/start docker first/i);
  });
});

describe("LocalVmRuntimeCard when the status check itself fails", () => {
  it("says the status is unavailable and shows the real reason, never a generic headline", async () => {
    globalThis.fetch = async () => {
      throw new TypeError("Load failed");
    };
    host = document.createElement("div");
    document.body.appendChild(host);
    root = createRoot(host);
    await act(async () => {
      root!.render(mountCard());
    });
    await flush();
    await flush();
    const text = host.textContent ?? "";
    expect(text).toContain("Status unavailable");
    expect(text).toContain("Load failed");
    expect(text).not.toMatch(/Something Went Wrong|start docker first/i);
    expect(text).toContain("BotFleet could not confirm whether a Local VM exists.");
    expect(text).toContain("Durable workspace: status unavailable");
    expect(text).toContain("Local image: status unavailable");
    expect(text).not.toContain("Delete VM");
    expect(text).not.toContain("Open the Podman installation guide");
    expect(text).not.toContain("Start the container runtime above first.");
  });

  it("treats a successful null status body as unknown and never shows delete or create controls", async () => {
    const card = await readCard(null);
    expect(card.text).toContain("Status unavailable");
    expect(card.text).toContain("Re-check status before creating or removing a VM.");
    expect(card.text).toContain("Durable workspace: status unavailable");
    expect(card.text).toContain("Local image: status unavailable");
    expect(card.buttons).not.toContain("Delete VM");
    expect(card.buttons).not.toContain("Create Local VM");
    expect(card.text).not.toContain("Open the Podman installation guide");
  });
});

describe("LocalVmRuntimeCard when the VM is confirmed missing", () => {
  it("shows image preparation before creation and directs an off provider to its settings toggle", async () => {
    const providers = { ...config.botDefaults!.computerProviders!, localVm: false };
    const card = await readCard(DAEMON_UP_NO_IMAGE, providers);
    expect(card.buttons).toContain("Prepare Linux Desktop");
    expect(card.buttons).not.toContain("Create Local VM");
    expect(card.text).toContain("Prepare the Linux desktop above first.");
    expect(card.text).toContain("Local VM is turned off in Computer settings.");
    expect(host?.querySelector('a[href="#setting-computers-providers"]')?.textContent).toBe("Enable Local VM in Computer settings");
    expect(card.buttons).not.toContain("Delete VM");
    expect(card.text).toContain("Durable workspace: not created");
    expect(card.text).toContain("Local image: not prepared");
  });

  it("offers creation only after the image is prepared and the provider is enabled", async () => {
    const card = await readCard({ ...DAEMON_UP_NO_IMAGE, image: true });
    expect(card.buttons).toContain("Create Local VM");
    expect(card.buttons).not.toContain("Delete VM");
  });

  it("starts a verified Docker container that has never booted without offering replacement", async () => {
    const card = await readCard({
      ...DAEMON_UP_NO_IMAGE,
      image: true,
      imageMatches: true,
      managed: true,
      container: "created",
      network: "loopback",
      security: "hardened",
      persistence: "durable",
      ready: false,
      problem: "Start the Local VM",
    });
    expect(card.pill).toBe("Ready to start");
    expect(card.buttons).toContain("Start Local VM");
    expect(card.buttons).toContain("Delete VM");
    expect(card.buttons).not.toContain("Delete and Recreate");
    expect(card.buttons).not.toContain("Create Local VM");
  });

  it("keeps a previously-started stopped VM on the confirmed replace path", async () => {
    const card = await readCard({
      ...DAEMON_UP_NO_IMAGE,
      image: true,
      imageMatches: true,
      managed: true,
      container: "stopped",
      network: "loopback",
      security: "hardened",
      persistence: "durable",
      problem: "This VM was previously stopped",
    });
    expect(card.text).toContain("Replace the Older or Unsafe VM");
    expect(card.buttons).toContain("Delete and Recreate");
    expect(card.buttons).not.toContain("Start Local VM");
  });

  it("does not offer first start when a never-started container fails a safety check", async () => {
    const card = await readCard({
      ...DAEMON_UP_NO_IMAGE,
      image: true,
      imageMatches: true,
      managed: true,
      container: "created",
      network: "unsafe",
      security: "hardened",
      persistence: "durable",
      problem: "The VM network is unsafe",
    });
    expect(card.buttons).toContain("Delete and Recreate");
    expect(card.buttons).not.toContain("Start Local VM");
  });
});

describe("LocalVmRuntimeCard header for the other setup states", () => {
  it("says to start the runtime only while its daemon is down", async () => {
    const card = await readCard({
      ...DAEMON_UP_NO_IMAGE,
      daemonUp: false,
      problem: "Start docker first",
    });
    expect(card.pill).toBe("Start docker first");
    expect(card.text).toContain("Open and start docker");
  });

  // 2026-10-08: with the load average in the hundreds the harness's runtime
  // health probe timed out while OrbStack was running, and this header told the
  // owner to start it.  The harness now reports `daemonSlow` for that case.
  // The problem string is the stale "Start docker first" on purpose: the pill
  // and the body have to follow daemonSlow, not that string.
  it("says the runtime is slow, never to start it, while its health check is only timing out", async () => {
    const card = await readCard({
      ...DAEMON_UP_NO_IMAGE,
      daemonUp: false,
      daemonSlow: true,
      problem: "Start docker first",
    });
    expect(card.pill).toBe("Docker is slow to respond right now; try again in a moment");
    expect(card.pill).not.toMatch(/start docker first/i);
    expect(card.text).toContain("Waiting for docker to respond");
    expect(card.text).toContain("The container runtime (docker) is installed but did not answer in time");
    expect(card.text).toContain("because this Mac is busy");
    // The two sentences are joined by a real U+00A0 plus a space, which HTML
    // keeps; two ASCII spaces would collapse to one.
    expect(card.text).toContain("is busy.\u00a0 BotFleet keeps checking.");
    expect(card.text).toContain("Waiting for the container runtime to respond.");
    expect(card.text).not.toMatch(/start docker first/i);
    expect(card.text).not.toMatch(/Open and start/i);
    expect(card.text).not.toMatch(/start the container runtime above first/i);
    expect(card.buttons).not.toContain("Prepare Linux Desktop");
  });

  it("capitalizes the slow-runtime sentence when the harness sends no problem", async () => {
    const card = await readCard({
      ...DAEMON_UP_NO_IMAGE,
      daemonUp: false,
      daemonSlow: true,
      problem: null,
    });
    expect(card.pill).toBe("Docker is slow to respond right now; try again in a moment");
    expect(card.pill).not.toMatch(/^docker\b/);
  });

  it("still says to start the runtime when the daemon refused rather than timed out", async () => {
    const card = await readCard({
      ...DAEMON_UP_NO_IMAGE,
      daemonUp: false,
      daemonSlow: false,
      problem: "Start docker first",
    });
    expect(card.pill).toBe("Start docker first");
    expect(card.text).toContain("Open and start docker");
  });

  it("points at creating the VM once the image exists", async () => {
    const card = await readCard({
      ...DAEMON_UP_NO_IMAGE,
      image: true,
      problem: "Create the Local VM",
    });
    expect(card.pill).toBe("Create the Local VM");
    expect(card.buttons).toContain("Create Local VM");
  });

  it("keeps the server's wording for a VM problem", async () => {
    const card = await readCard({
      ...DAEMON_UP_NO_IMAGE,
      image: true,
      container: "running",
      imageMatches: true,
      managed: true,
      network: "loopback",
      security: "hardened",
      persistence: "durable",
      problem: "Couldn't reach the Local VM desktop just now; retrying",
    });
    expect(card.pill).toBe("Couldn't reach the Local VM desktop just now; retrying");
    expect(card.buttons).toContain("Restart");
    expect(card.buttons).toContain("Stop");
  });
});
