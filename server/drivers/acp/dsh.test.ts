import { chmodSync, existsSync, mkdirSync, mkdtempSync, readFileSync, readdirSync, rmSync, statSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { basename, dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";

import { ensureDirs } from "../../config.ts";
import type { ProviderInstance } from "../../contracts.ts";
import { SPAWNED_PROXIES } from "../../proxy-paths.ts";
import { removeTempDir } from "../../testing/cleanup.ts";
import { recordEvents, type EventRecorder } from "../../testing/events.ts";
import { parseAdvertisedDshModels } from "clutch/dsh/acp";
import { createPatchCleanup, dshMcpPatchPaths } from "../dsh-acp-bridge.ts";
import {
  classifyDshError,
  DshModelNotOfferedError,
  dshCredentialCandidates,
  dshCanonicalFlashWireValue,
  dshSupport,
  dshModelIdFromOptionValue,
  dshModelOptionValue,
  dshSpawnArgs,
  dshVersionCompatibilityReason,
  dshWrapSpawn,
  DshAgentDriver,
  DSH_INIT_TIMEOUT_MS,
  DSH_MINIMUM_ACP_VERSION,
  readDshModelCatalog,
  STATIC_DSH_MODELS,
} from "./dsh.ts";
import { resolveInitDeadline } from "./init-deadline.ts";
import type { AcpStdioMcpServer } from "./core.ts";
import { dshMcpPatchYaml, isDshEngineCli, writeDshMcpPatch } from "./dsh-mcp.ts";

const FAKE_CLI = join(dirname(fileURLToPath(import.meta.url)), "..", "..", "testing", "fake-acp-cli.ts");

/** Remove a written patch overlay and the private directory it lives in.
 *
 * Guarded on the directory's own name rather than trusting whatever
 * `writeDshMcpPatch` returned: a regression that puts the overlay back in the
 * shared temp root must fail an assertion, never make this teardown delete
 * that root.  The same guard the bridge's cleanup uses, for the same reason. */
function removeWrittenPatch(patch: string): void {
  rmSync(patch, { force: true });
  const directory = dirname(patch);
  if (basename(directory).startsWith("botfleet-dsh-mcp-")) {
    rmSync(directory, { recursive: true, force: true });
  }
}

describe("DshAgentDriver config", () => {
  it("uses the published ACP profile and current package setup", () => {
    expect(DshAgentDriver.defaultConfig().cli).toBe("dsh");
    expect(dshSpawnArgs({ cli: "dsh", fullAuto: false }, { integrations: undefined })).toEqual([
      "--profile",
      "acp",
    ]);
    expect(DshAgentDriver.install).toMatchObject({
      command: {
        darwin: "npm install -g @deepseek-ai/dsh@latest",
        linux: "npm install -g @deepseek-ai/dsh@latest",
        win32: "npm install -g @deepseek-ai/dsh@latest",
      },
      docsUrl: "https://github.com/deepseek-ai/deepseek-harness/tree/master/packages/bundle/acp-app",
      needsNode: true,
    });
  });

  it("offers the Clutch command as an alias without changing the spawn default", () => {
    // `clutch` runs this engine with CLUTCH_HOME set and Clutch's own profiles
    // (~/.clutch/dsh), which a bare `dsh` does not — it uses ~/.dsh and an
    // unrelated profile set.  The picker searched the default name alone, so
    // the binary that actually runs Clutch could never be chosen.
    expect(DshAgentDriver.cliAliases).toEqual(["clutch"]);
    // Still the declared default: nothing about what gets spawned changes, the
    // alias only widens what the Engines dropdown can offer.
    expect(DshAgentDriver.defaultConfig().cli).toBe("dsh");
  });

  it("carries the owner-facing DSH model list", () => {
    // Owner 2026-09-27.  DeepSeek's catalog is only two models: `deepseek-flash`
    // IS the image/video model, and its image tokens bill at the same rate as
    // text, so there is deliberately no third DeepSeek row.  MiniMax-M2.7
    // (non-highspeed) stays out — M3.1 Flash dominates it on context.
    expect(STATIC_DSH_MODELS.default).toBe("DeepSeek-V4.1-Flash");
    expect(STATIC_DSH_MODELS.options.map((option) => option.id)).toEqual([
      "DeepSeek-V4.1-Flash",
      "DeepSeek-V4-Pro",
      "MiniMax-M3.1-Flash",
      "MiniMax-M4",
      "MiniMax-M2.7-highspeed",
    ]);
  });

  it("names the two DeepSeek rows the way DeepSeek's own catalog does", () => {
    // Owner 2026-10-10: the picker used to offer `DeepSeek-V4.1-Pro`.  DeepSeek
    // never published that.  Its catalog (api-docs.deepseek.com, verified
    // 2026-10-10) is wire id `deepseek-flash` / model version
    // `DeepSeek-V4.1-Flash`, plus wire id `deepseek-v4-pro` / model version
    // `DeepSeek-V4-Pro-0813`.  Only the Flash row carries a ".1".
    const ids = STATIC_DSH_MODELS.options.map((option) => option.id);
    expect(ids).toContain("DeepSeek-V4-Pro");
    expect(ids).not.toContain("DeepSeek-V4.1-Pro");
    // Flash keeps its own version name; renaming it would be the same mistake.
    expect(ids).toContain("DeepSeek-V4.1-Flash");
  });

  it("badges rows where the choice has a capability, cost, or availability consequence", () => {
    const byId = new Map(STATIC_DSH_MODELS.options.map((option) => [option.id, option]));
    // Image + Video: same token rate as text, so the capability is the point,
    // not a price.
    expect(byId.get("DeepSeek-V4.1-Flash")?.badge).toBe("Multimodal");
    // DeepSeek-V4-Pro lacks vision and warns of auto-switch to Flash on visual input.
    expect(byId.get("DeepSeek-V4-Pro")?.badge).toBe("No Vision");
    expect(byId.get("DeepSeek-V4-Pro")?.badgeTitle).toContain("lacks vision");
    expect(byId.get("DeepSeek-V4-Pro")?.badgeTitle).toContain("Switch to DeepSeek-V4.1-Flash to attach an image");
    expect(byId.get("DeepSeek-V4.1-Flash")?.images).toBe(true);
    expect(byId.get("DeepSeek-V4-Pro")?.images).toBe(false);
    // Token Plan / MiniMax Code only, so it needs a Token Plan key.
    expect(byId.get("MiniMax-M3.1-Flash")?.badge).toBe("Token Plan");
    // 2x Cost: $0.60/$2.40 against M3's $0.30/$1.20.
    expect(byId.get("MiniMax-M2.7-highspeed")?.badge).toBe("2x the $");
    // M3 is out of the picker entirely (superseded by M3.1 Flash);
    // the stale-settings-union guard for it is covered below.
    expect(byId.has("MiniMax-M3")).toBe(false);
  });

  it("gives every chip a hover explanation, since a bare chip is not a price", () => {
    for (const option of STATIC_DSH_MODELS.options) {
      if (!option.badge) continue;
      expect(option.badgeTitle, `${option.id} badge needs a badgeTitle`).toBeTruthy();
      expect(option.badge!.length).toBeLessThanOrEqual(10);
    }
  });

  it("keeps every MiniMax row on a 1M-or-204k context window", () => {
    const byId = new Map(STATIC_DSH_MODELS.options.map((option) => [option.id, option]));
    expect(byId.get("MiniMax-M3.1-Flash")?.contextWindow).toBe(1_000_000);
    expect(byId.get("MiniMax-M2.7-highspeed")?.contextWindow).toBe(204_800);
  });

  it("encodes DeepSeek picker ids onto preferred stock wire ids; MiniMax stays identity", () => {
    // Clutch empty-advertisement fallback maps picker display ids onto the
    // stock wire ids dsh actually declares.  MiniMax has no alias fold.
    expect(dshModelOptionValue("DeepSeek-V4-Pro")).toBe('["deepseek-official","deepseek-v4-pro"]');
    expect(dshModelOptionValue("DeepSeek-V4.1-Flash")).toBe('["deepseek-official","deepseek-flash"]');
    expect(dshModelIdFromOptionValue('["deepseek-official","deepseek-v4-pro"]')).toBe("deepseek-v4-pro");
    expect(dshModelOptionValue("MiniMax-M3.1-Flash")).toBe('["minimax","MiniMax-M3.1-Flash"]');
    expect(dshModelIdFromOptionValue('["minimax","MiniMax-M3.1-Flash"]')).toBe("MiniMax-M3.1-Flash");
    expect(dshModelIdFromOptionValue('["other-provider","DeepSeek-V4-Pro"]')).toBeNull();
    expect(dshModelIdFromOptionValue("DeepSeek-V4-Pro")).toBeNull();
  });

  it("round-trips every catalog row through the ACP model option encoding", () => {
    // A row that appears in the picker but cannot be encoded is a dead choice:
    // the id is sent to the CLI, and if dshProviderForModel cannot place it
    // under a provider the session rejects the model.  Asserting over the whole
    // catalog rather than two hand-picked ids means a future model added to
    // STATIC_DSH_MODELS is covered the day it lands.
    //
    // DeepSeek picker ids translate to preferred stock wire ids on encode
    // (wire-only; picker ids stay stable).  MiniMax stays an identity round trip.
    const expectedDshWireId = (optionId: string): string => {
      if (optionId === "DeepSeek-V4.1-Flash") return "deepseek-flash";
      if (optionId === "DeepSeek-V4-Pro") return "deepseek-v4-pro";
      return optionId;
    };
    for (const option of STATIC_DSH_MODELS.options) {
      const encoded = dshModelOptionValue(option.id);
      expect(encoded, `${option.id} must encode to an ACP model option`).toBeTruthy();
      expect(
        dshModelIdFromOptionValue(encoded!),
        `${option.id} must survive the encode/decode round trip`,
      ).toBe(expectedDshWireId(option.id));
    }
  });

  it("places the two newer MiniMax ids under the minimax provider", () => {
    // Spelled out so a change from prefix matching to a hardcoded allowlist
    // fails here with a readable message rather than at turn time.
    expect(dshModelOptionValue("MiniMax-M3.1-Flash")).toBe(
      '["minimax","MiniMax-M3.1-Flash"]',
    );
    expect(dshModelOptionValue("MiniMax-M2.7-highspeed")).toBe(
      '["minimax","MiniMax-M2.7-highspeed"]',
    );
  });

  it("rejects stock DSH versions older than the native ACP profile", () => {
    expect(DSH_MINIMUM_ACP_VERSION).toBe("0.1.5-rc.1");
    expect(dshVersionCompatibilityReason("dsh 0.1.5-rc.1")).toBeNull();
    expect(dshVersionCompatibilityReason("0.1.5-rc.2")).toBeNull();
    expect(dshVersionCompatibilityReason("0.1.5")).toBeNull();
    expect(dshVersionCompatibilityReason("0.2.0")).toBeNull();
    expect(dshVersionCompatibilityReason("dsh 0.1.5-rc.0")).toMatch(/0\.1\.5-rc\.1 or newer/);
    expect(dshVersionCompatibilityReason("dsh 0.1.4")).toMatch(/0\.1\.5-rc\.1 or newer/);
    expect(dshVersionCompatibilityReason("development build")).toMatch(/0\.1\.5-rc\.1 or newer/);
    expect(dshVersionCompatibilityReason("development build", "/opt/dsh-wrapper")).toBeNull();
  });

  // `dsh --profile acp` answers initialize only after loading its whole
  // Cordis plugin graph; the shared 60 s default cut those boots off.
  it("gives the heavy DSH cold boot a longer, still load-scaled initialize deadline", () => {
    expect(dshSupport.initTimeoutMs).toBe(DSH_INIT_TIMEOUT_MS);
    expect(DSH_INIT_TIMEOUT_MS).toBe(120_000);
    const quiet = resolveInitDeadline({ engineBaseMs: dshSupport.initTimeoutMs, load: { load1: 4, cores: 10 } });
    expect(quiet.timeoutMs).toBe(120_000);
    const busy = resolveInitDeadline({ engineBaseMs: dshSupport.initTimeoutMs, load: { load1: 20, cores: 10 } });
    expect(busy.timeoutMs).toBe(240_000);
  });
});

describe("native DSH ACP turns", () => {
  let instance: ProviderInstance | undefined;
  let recorder: EventRecorder | undefined;
  let scratch: string;

  beforeEach(() => {
    ensureDirs();
    chmodSync(FAKE_CLI, 0o755);
    scratch = mkdtempSync(join(tmpdir(), "botfleet-dsh-acp-"));
  });

  afterEach(async () => {
    delete process.env.FAKE_ACP_DUMP;
    delete process.env.FAKE_ACP_RPC_DUMP;
    delete process.env.FAKE_ACP_MODELS;
    delete process.env.FAKE_ACP_MODELS_JSON;
    delete process.env.FAKE_ACP_REASONING_EFFORTS;
    delete process.env.FAKE_ACP_REASONING_STICKS;
    delete process.env.FAKE_ACP_CONFIG_REPLY_BARE;
    delete process.env.FAKE_ACP_USAGE_UPDATE;
    recorder?.stop();
    await instance?.dispose();
    await removeTempDir(scratch);
  });

  const create = async () => {
    instance = await DshAgentDriver.create({
      instanceId: "dsh-native-test",
      displayName: "Clutch",
      environment: {},
      enabled: true,
      config: { cli: FAKE_CLI, fullAuto: false },
    });
    recorder = recordEvents(instance.adapter);
  };

  it("mounts standard MCP servers and applies confirmed model and reasoning options", async () => {
    const dump = join(scratch, "dsh.json");
    const flash = dshModelOptionValue("DeepSeek-V4.1-Flash");
    const pro = dshModelOptionValue("DeepSeek-V4-Pro");
    process.env.FAKE_ACP_DUMP = dump;
    process.env.FAKE_ACP_MODELS_JSON = JSON.stringify([flash, pro]);
    process.env.FAKE_ACP_REASONING_EFFORTS = "off,high,max";
    await create();

    await instance!.adapter.sendTurn({
      threadId: "dsh-native-turn",
      text: "test the native ACP path",
      model: "DeepSeek-V4-Pro",
      effort: "max",
      integrations: {
        agents: { command: "/usr/bin/node", args: ["/tmp/agents-proxy.mjs"], env: {} },
      },
    });
    const done = await recorder!.until((event) => event.type === "turn.completed");

    expect(done).toMatchObject({ ok: true });
    expect(recorder!.events).toEqual(expect.arrayContaining([
      expect.objectContaining({ type: "session.started", model: "DeepSeek-V4-Pro" }),
    ]));
    expect(JSON.parse(readFileSync(dump, "utf8")).argv).toEqual(["--profile", "acp"]);
    expect(JSON.parse(readFileSync(`${dump}.mcp.json`, "utf8"))).toEqual([
      expect.objectContaining({ name: "agents", command: "/usr/bin/node", args: ["/tmp/agents-proxy.mjs"] }),
    ]);
    expect(JSON.parse(readFileSync(`${dump}.config.json`, "utf8"))).toEqual([
      { method: "session/set_config_option", params: { sessionId: "fake-acp-session", configId: "model", value: pro } },
      { method: "session/set_config_option", params: { sessionId: "fake-acp-session", configId: "reasoning_effort", value: "max" } },
    ]);
  });

  it("sends the advertised wire value for a picker id the install declares differently", async () => {
    // Clutch #54 through BotFleet's ACP core: stock dsh declares
    // `deepseek-flash` (display name DeepSeek-V4.1-Flash), so the constructed
    // value `["deepseek-official","DeepSeek-V4.1-Flash"]` would be refused.
    // The resolver must send the advertised tuple, and the session must still
    // report the picker id.
    const dump = join(scratch, "dsh-resolved.json");
    // The fake's current model is the first advertised option, so pick the
    // other one: the switch must fire, and it must send the DECLARED tuple.
    const advertisedPro = '["deepseek-official","deepseek-v4-pro"]';
    process.env.FAKE_ACP_DUMP = dump;
    process.env.FAKE_ACP_MODELS_JSON = JSON.stringify(['["deepseek-official","deepseek-flash"]', advertisedPro]);
    await create();

    await instance!.adapter.sendTurn({
      threadId: "dsh-resolved-turn",
      text: "resolve the picker id against the advertised catalog",
      model: "DeepSeek-V4-Pro",
    });
    const done = await recorder!.until((event) => event.type === "turn.completed");

    expect(done).toMatchObject({ ok: true });
    expect(JSON.parse(readFileSync(`${dump}.config.json`, "utf8"))).toEqual([
      { method: "session/set_config_option", params: { sessionId: "fake-acp-session", configId: "model", value: advertisedPro } },
    ]);
    expect(recorder!.events).toEqual(expect.arrayContaining([
      expect.objectContaining({ type: "session.started", model: "DeepSeek-V4-Pro" }),
    ]));
  });

  it("reports input tokens (no fabricated output) from DSH's usage_update notification", async () => {
    // The real @deepseek-ai/dsh-acp package never puts usage on the
    // session/prompt result — its only signal is a session/update
    // sessionUpdate:"usage_update" notification carrying a combined
    // context-occupancy figure, not a real input/output split.  This is
    // the regression test for BOTFLEET's fix: DSH turns used to report no
    // token usage at all.
    process.env.FAKE_ACP_USAGE_UPDATE = "1234";
    await create();

    await instance!.adapter.sendTurn({ threadId: "dsh-usage-turn", text: "how many tokens" });
    const done = await recorder!.until((event) => event.type === "turn.completed");

    expect(recorder!.events).toEqual(expect.arrayContaining([
      expect.objectContaining({ type: "thread.token-usage.updated", input: 1234 }),
    ]));
    const liveUpdate = recorder!.events.find((event) => event.type === "thread.token-usage.updated");
    expect(liveUpdate).not.toHaveProperty("output");
    // the fake agent reports size: 128000, carried as the context window
    expect(liveUpdate).toMatchObject({ contextWindow: 128_000 });
    expect(done).toMatchObject({ ok: true, usage: { input: 1234 } });
    expect(done).not.toHaveProperty("usage.output");
  });

  it("uses session/resume because current DSH rejects session/load", async () => {
    const dump = join(scratch, "resume.json");
    process.env.FAKE_ACP_RPC_DUMP = dump;
    process.env.FAKE_ACP_MODELS_JSON = JSON.stringify([dshModelOptionValue("DeepSeek-V4.1-Flash")]);
    await create();

    await instance!.adapter.sendTurn({
      threadId: "dsh-native-resume",
      text: "continue",
      model: "DeepSeek-V4.1-Flash",
      resumeCursor: "persisted-dsh-session",
    });
    const done = await recorder!.until((event) => event.type === "turn.completed");

    expect(done).toMatchObject({ ok: true });
    const methods = JSON.parse(readFileSync(dump, "utf8")) as string[];
    expect(methods).toContain("session/resume");
    expect(methods).not.toContain("session/load");
    expect(methods).not.toContain("session/new");
  });

  it("reports the session's declared wire model id when a turn accepts the native default", async () => {
    // No model on the turn: core reads the session's currentValue.  That value
    // is the stock wire id (deepseek-flash), not the picker display id — the
    // Clutch empty-advertisement / stock-wire fold made them diverge.
    const flash = dshModelOptionValue("DeepSeek-V4.1-Flash");
    process.env.FAKE_ACP_MODELS_JSON = JSON.stringify([flash]);
    await create();

    await instance!.adapter.sendTurn({
      threadId: "dsh-native-default-model",
      text: "use the session default",
    });
    await recorder!.until((event) => event.type === "turn.completed");

    expect(recorder!.events).toEqual(expect.arrayContaining([
      expect.objectContaining({ type: "session.started", model: "deepseek-flash" }),
    ]));
  });

  it("fails before prompting if DSH acknowledges but does not apply reasoning effort", async () => {
    const rpcDump = join(scratch, "reasoning-stuck.json");
    process.env.FAKE_ACP_RPC_DUMP = rpcDump;
    process.env.FAKE_ACP_MODELS_JSON = JSON.stringify([dshModelOptionValue("DeepSeek-V4.1-Flash")]);
    process.env.FAKE_ACP_REASONING_EFFORTS = "off,high,max";
    process.env.FAKE_ACP_REASONING_STICKS = "1";
    await create();

    await instance!.adapter.sendTurn({
      threadId: "dsh-native-reasoning-stuck",
      text: "do not spend this turn on the wrong setting",
      model: "DeepSeek-V4.1-Flash",
      effort: "max",
    });
    const done = await recorder!.until((event) => event.type === "turn.completed");

    expect(done).toMatchObject({ ok: false });
    // Engine-neutral wording: this row is DeepSeek today, but the same error
    // reaches MiniMax rows, and the retired "DeepSeek Harness" name must not
    // come back on a user-visible message.
    expect(recorder!.events.find((event) => event.type === "runtime.error")?.message).toMatch(
      /^Engine did not switch reasoning effort to max \(still /,
    );
    const methods = JSON.parse(readFileSync(rpcDump, "utf8")) as string[];
    expect(methods).not.toContain("session/prompt");
  });

  it("accepts a bare set_config_option acknowledgement instead of failing the turn", async () => {
    const flash = dshModelOptionValue("DeepSeek-V4.1-Flash");
    const pro = dshModelOptionValue("DeepSeek-V4-Pro");
    process.env.FAKE_ACP_MODELS_JSON = JSON.stringify([flash, pro]);
    process.env.FAKE_ACP_REASONING_EFFORTS = "off,high,max";
    process.env.FAKE_ACP_CONFIG_REPLY_BARE = "1";
    await create();

    await instance!.adapter.sendTurn({
      threadId: "dsh-native-bare-config-reply",
      text: "run on the pinned model and effort",
      model: "DeepSeek-V4-Pro",
      effort: "max",
    });
    const done = await recorder!.until((event) => event.type === "turn.completed");

    expect(done).toMatchObject({ ok: true });
    expect(recorder!.events).toEqual(expect.arrayContaining([
      expect.objectContaining({ type: "session.started", model: "DeepSeek-V4-Pro" }),
    ]));
  });
});

describe("dsh MCP delivery", () => {
  const localComputer = {
    command: "/opt/cua-driver",
    args: ["mcp", "--embedded"],
    env: { CUA_DRIVER_EMBEDDED: "1" },
    platform: "darwin" as const,
    scope: "local-computer" as const,
  };

  it("treats stock dsh binaries as the published CLI that needs the ACP bridge", () => {
    expect(isDshEngineCli("dsh")).toBe(true);
    expect(isDshEngineCli("/Users/jay/apps/dsh-runtime/dsh")).toBe(true);
    expect(isDshEngineCli("/Users/jay/apps/dsh-runtime/dsh.sh")).toBe(true);
    expect(isDshEngineCli(FAKE_CLI)).toBe(false);
    expect(isDshEngineCli("/opt/dsh-wrapper")).toBe(false);
  });

  it("renders BotFleet stdio mounts as dsh-mcp-client --patch rows", () => {
    const yaml = dshMcpPatchYaml([
      {
        name: "computer",
        command: "/opt/cua-driver",
        args: ["mcp", "--embedded"],
        env: [{ name: "CUA_DRIVER_EMBEDDED", value: "1" }],
      },
    ]);
    expect(yaml).toContain("name: '@deepseek-ai/dsh-mcp-client'");
    expect(yaml).toContain('serverName: "computer"');
    expect(yaml).toContain('command: "/opt/cua-driver"');
    expect(yaml).toContain('          - "mcp"');
    expect(yaml).toContain("          CUA_DRIVER_EMBEDDED: \"1\"");
  });

  it("wraps stock dsh with the ACP bridge and a --patch overlay when mounts exist", () => {
    const wrapped = dshWrapSpawn("dsh", ["--profile", "acp"], {
      integrations: { localComputer },
    });
    expect(wrapped.cli).toBe(process.execPath);
    expect(wrapped.env).toEqual({ ELECTRON_RUN_AS_NODE: "1" });
    expect(wrapped.args[0]).toBe(SPAWNED_PROXIES.dshAcpBridge);
    expect(wrapped.args.slice(1, 5)).toEqual(["--", "dsh", "--profile", "acp"]);
    const patch = wrapped.args[wrapped.args.indexOf("--patch") + 1];
    expect(basename(patch)).toContain("botfleet-dsh-mcp-");
    expect(readFileSync(patch, "utf8")).toContain('serverName: "computer"');
    removeWrittenPatch(patch);
  });

  // The overlay holds every mount's environment verbatim — OMB_COMMS_TOKEN,
  // OMB_CONTROL_TOKEN and any Composio key — so it must never be readable by
  // anyone else on a shared machine.  POSIX mode bits only: Windows has no
  // group or other bits to assert on, and a per-user temp directory there is
  // already private.
  it.skipIf(process.platform === "win32")(
    "writes the patch overlay into a private directory, readable only by this user",
    () => {
      const patch = writeDshMcpPatch([
        {
          name: "agents",
          command: "/opt/agents-mcp",
          args: [],
          env: [{ name: "OMB_COMMS_TOKEN", value: "not-a-real-token" }],
        },
      ]);
      try {
        expect(readFileSync(patch, "utf8")).toContain("not-a-real-token");
        expect(statSync(patch).mode & 0o077).toBe(0);
        expect(statSync(dirname(patch)).mode & 0o777).toBe(0o700);
      } finally {
        removeWrittenPatch(patch);
      }
    },
  );

  it("still hands the bridge a path it recognises, and the bridge removes the file and its directory", async () => {
    const patch = writeDshMcpPatch([
      { name: "computer", command: "/opt/cua-driver", args: ["mcp"], env: [] },
    ]);
    const directory = dirname(patch);
    expect(dshMcpPatchPaths(["--profile", "acp", "--patch", patch])).toEqual([patch]);
    try {
      createPatchCleanup([patch])();
      await vi.waitFor(() => {
        expect(existsSync(patch)).toBe(false);
        expect(existsSync(directory)).toBe(false);
      });
    } finally {
      removeWrittenPatch(patch);
    }
  });

  it("leaves no directory behind when the overlay cannot be written", () => {
    const listing = () => readdirSync(tmpdir()).filter((name) => name.startsWith("botfleet-dsh-mcp-"));
    const before = listing();
    const malformed: Partial<AcpStdioMcpServer>[] = [{ name: "computer", command: "/opt/cua-driver" }];
    // SAFETY: deliberately incomplete — a mount with no `args` makes the YAML
    // build throw inside writeDshMcpPatch, which is the only portable way to
    // reach its failure path; making the filesystem itself fail is not.
    expect(() => writeDshMcpPatch(malformed as AcpStdioMcpServer[])).toThrow();
    expect(listing()).toEqual(before);
  });

  it("leaves a non-dsh CLI unwrapped so tests still see session/new mcpServers", () => {
    expect(
      dshWrapSpawn(FAKE_CLI, ["--profile", "acp"], { integrations: { localComputer } }),
    ).toEqual({ cli: FAKE_CLI, args: ["--profile", "acp"] });
  });
});

describe("dsh capability honesty", () => {
  it("advertises only the controls implemented by the native ACP profile", async () => {
    const instance = await DshAgentDriver.create({
      instanceId: "dsh-capabilities",
      displayName: "Clutch",
      environment: {},
      enabled: true,
      config: DshAgentDriver.defaultConfig(),
    });
    try {
      expect(instance.adapter.capabilities).toMatchObject({
        agentsMcp: true,
        computerMcp: true,
        composioMcp: true,
        phoneMcp: true,
        qdrantMcp: true,
        localComputerMcp: true,
        images: true,
        effortLevels: ["none", "high", "max"],
      });
    } finally {
      await instance.dispose();
    }
  });
});

describe("classifyDshError", () => {
  it("maps provider failures to canonical fallback codes", () => {
    expect(classifyDshError(new Error("authentication required"))).toBe("invalid_credentials");
    expect(classifyDshError(new Error("inactive subscription"))).toBe("inactive_subscription");
    expect(classifyDshError(new Error("rate limit exceeded"))).toBe("quota_or_region_restriction");
    expect(classifyDshError(new Error("service unavailable"))).toBe("upstream_outage");
    expect(classifyDshError(new Error("model not found"))).toBe("model_catalog_outage");
    expect(classifyDshError(new Error("empty prompt"))).toBeUndefined();
  });
});

describe("dshCredentialCandidates", () => {
  it("recognizes only the credential file read by the published DSH package", () => {
    expect(dshCredentialCandidates({ HOME: "/home/jay" })).toEqual([
      join("/home/jay", ".dsh", ".credentials.yaml"),
    ]);
    expect(dshCredentialCandidates({ HOME: "/home/jay", DSH_HOME: "/opt/dsh" })).toEqual([
      join("/opt/dsh", ".credentials.yaml"),
    ]);
    expect(dshCredentialCandidates({})[0]).toContain(".credentials.yaml");
  });
});

describe("dsh authentication and credentials", () => {
  it("includes MINIMAX_API_KEY in credentialEnv", () => {
    expect(dshSupport.credentialEnv).toContain("MINIMAX_API_KEY");
    expect(dshSupport.credentialEnv).toContain("DEEPSEEK_API_KEY");
  });

  it("authenticates when MINIMAX_API_KEY is present", () => {
    expect(
      dshSupport.isAuthenticated(
        { HOME: "/nonexistent-dsh-home-test", MINIMAX_API_KEY: "minimax-secret" },
        { cli: "dsh", fullAuto: false },
      ),
    ).toBe(true);
  });

  it("authenticates when DEEPSEEK_API_KEY is present", () => {
    expect(
      dshSupport.isAuthenticated(
        { HOME: "/nonexistent-dsh-home-test", DEEPSEEK_API_KEY: "deepseek-secret" },
        { cli: "dsh", fullAuto: false },
      ),
    ).toBe(true);
  });

  it("fails authentication when no keys or credential files exist", () => {
    expect(
      dshSupport.isAuthenticated(
        { HOME: "/nonexistent-dsh-home-test" },
        { cli: "dsh", fullAuto: false },
      ),
    ).toBe(false);
  });
});

// The DSH engine's catalog comes from the installed engine's own settings file
// so a new profile model shows up without a BotFleet release.  The static
// catalog is the floor, and because a DSH profile is *partial* (it often
// configures only the minimax provider) the live read unions rather than
// replaces — the same call readClaudeModelCatalog makes.
describe("readDshModelCatalog", () => {
  let home: string;
  const STATIC_IDS = STATIC_DSH_MODELS.options.map((option) => option.id);

  const writeSettings = (yaml: string) => {
    mkdirSync(join(home, ".dsh"), { recursive: true });
    writeFileSync(join(home, ".dsh", "settings.yaml"), yaml, "utf8");
  };

  /** The live file shape: providers nested under llm-pi-ai. */
  const llmPiAi = (blocks: string) => `llm-pi-ai:\n  providers:\n${blocks}`;

  beforeEach(() => {
    home = mkdtempSync(join(tmpdir(), "dsh-settings-"));
  });

  afterEach(() => {
    removeTempDir(home);
  });

  it("adds a model the static catalog has never heard of", () => {
    writeSettings(llmPiAi("    minimax:\n      models:\n        - id: MiniMax-M3.1-Flash\n        - id: MiniMax-M4\n"));
    const catalog = readDshModelCatalog({ HOME: home });
    expect(catalog.options.map((option) => option.id)).toContain("MiniMax-M4");
  });

  it("keeps every static row, because a DSH profile is a partial source", () => {
    // This profile configures only the minimax provider.  deepseek-v4-flash is
    // the static default and is still reachable, so the live read must not drop
    // it -- that would silently remove a working engine from the picker.
    writeSettings(llmPiAi("    minimax:\n      models:\n        - id: MiniMax-M3.1-Flash\n"));
    const catalog = readDshModelCatalog({ HOME: home });
    for (const id of STATIC_IDS) expect(catalog.options.map((option) => option.id)).toContain(id);
  });

  it("never moves the default, since the union always contains it", () => {
    writeSettings(llmPiAi("    minimax:\n      models:\n        - id: MiniMax-M9\n"));
    expect(readDshModelCatalog({ HOME: home }).default).toBe(STATIC_DSH_MODELS.default);
  });

  it("reads the live nesting under llm-pi-ai.providers", () => {
    writeSettings(llmPiAi("    minimax:\n      models:\n        - id: MiniMax-M7\n"));
    expect(readDshModelCatalog({ HOME: home }).options.map((o) => o.id)).toContain("MiniMax-M7");
  });

  it("also reads a top-level providers map", () => {
    writeSettings("providers:\n  minimax:\n    models:\n      - id: MiniMax-M6\n");
    expect(readDshModelCatalog({ HOME: home }).options.map((o) => o.id)).toContain("MiniMax-M6");
  });

  it("falls back to the id when an entry has no name", () => {
    // Regression: `??` does not fall through on an empty string, so a model
    // the static catalog has never heard of rendered with a blank label.
    writeSettings(llmPiAi("    minimax:\n      models:\n        - id: MiniMax-M8\n"));
    const row = readDshModelCatalog({ HOME: home }).options.find((o) => o.id === "MiniMax-M8");
    expect(row?.label).toBe("MiniMax-M8");
  });

  it("falls back to the id when an entry name is whitespace only", () => {
    writeSettings(llmPiAi('    minimax:\n      models:\n        - id: MiniMax-M8\n          name: "   "\n'));
    const row = readDshModelCatalog({ HOME: home }).options.find((o) => o.id === "MiniMax-M8");
    expect(row?.label).toBe("MiniMax-M8");
  });

  it("takes a live contextWindow for a known id", () => {
    const known = STATIC_DSH_MODELS.options[0].id;
    writeSettings(llmPiAi(`    minimax:\n      models:\n        - id: ${known}\n          contextWindow: 2000000\n`));
    const row = readDshModelCatalog({ HOME: home }).options.find((option) => option.id === known);
    expect(row?.contextWindow).toBe(2_000_000);
  });

  it("keeps the hand-written label for a model it already knows", () => {
    const known = STATIC_DSH_MODELS.options.find((option) => option.id === "MiniMax-M3.1-Flash")!;
    writeSettings(llmPiAi("    minimax:\n      models:\n        - id: MiniMax-M3.1-Flash\n          name: Renamed By Profile\n"));
    const row = readDshModelCatalog({ HOME: home }).options.find((option) => option.id === "MiniMax-M3.1-Flash");
    expect(row?.label).toBe(known.label);
    expect(row?.images).toBe(true);
  });

  it("still drops MiniMax-M2.7 and MiniMax-M3 when the settings file offers them", () => {
    writeSettings(llmPiAi("    minimax:\n      models:\n        - id: MiniMax-M2.7\n        - id: MiniMax-M3\n"));
    const ids = readDshModelCatalog({ HOME: home }).options.map((o) => o.id);
    expect(ids).not.toContain("MiniMax-M2.7");
    // M3 is excluded the same way: dropping it from the static options is not
    // enough, because a stale settings row would re-add it through the union.
    expect(ids).not.toContain("MiniMax-M3");
    expect(ids).toContain("MiniMax-M2.7-highspeed");
  });

  it("drops the retired MiniMax-M3.1-Flash-Preview spelling a stale settings file still declares", () => {
    // BOTFLEET-4E: the installed engine renamed the model to
    // MiniMax-M3.1-Flash and refuses the Preview id at turn time, so the
    // union must not re-add a row every turn on it would fail.
    writeSettings(llmPiAi("    minimax:\n      models:\n        - id: MiniMax-M3.1-Flash-Preview\n        - id: MiniMax-M3.1-Flash\n"));
    const catalog = readDshModelCatalog({ HOME: home });
    const ids = catalog.options.map((o) => o.id);
    expect(ids).not.toContain("MiniMax-M3.1-Flash-Preview");
    expect(ids.filter((id) => id === "MiniMax-M3.1-Flash")).toHaveLength(1);
    // Clutch cannot vouch for any effort level on the renamed id yet.
    expect(catalog.options.find((o) => o.id === "MiniMax-M3.1-Flash")?.effortLevels).toEqual([]);
  });

  it("merges several provider blocks into one catalog", () => {
    writeSettings(llmPiAi(
      "    deepseek-official:\n      models:\n        - id: deepseek-v4-pro\n    minimax:\n      models:\n        - id: MiniMax-M3.1-Flash\n",
    ));
    const ids = readDshModelCatalog({ HOME: home }).options.map((o) => o.id);
    expect(ids).toContain("DeepSeek-V4-Pro");
    expect(ids).toContain("MiniMax-M3.1-Flash");
    // `deepseek-v4-pro` is the id dsh still declares for Pro: it folds onto
    // the V4.1 row and never survives the union as its own stale row.
    expect(ids).not.toContain("deepseek-v4-pro");
    expect(ids.filter((id) => id === "DeepSeek-V4-Pro")).toHaveLength(1);
    expect(ids).not.toContain("MiniMax-M3");
  });

  it("drops the retired v4-flash id a stale profile still offers", () => {
    writeSettings(llmPiAi(
      "    deepseek-official:\n      models:\n        - id: deepseek-v4-flash\n",
    ));
    const ids = readDshModelCatalog({ HOME: home }).options.map((o) => o.id);
    expect(ids).not.toContain("deepseek-v4-flash");
    expect(ids).toContain("DeepSeek-V4.1-Flash");
    expect(ids).toContain("DeepSeek-V4-Pro");
  });

  it("does not exclude deepseek-v4-pro, which dsh still declares: it folds onto the V4-Pro row", () => {
    // dsh 0.1.5-rc.2 declares `deepseek-v4-pro` (display name DeepSeek-V4-Pro)
    // and the owner's override keeps it.  It is live, not retired, so its live
    // contextWindow must merge into the Pro row instead of being discarded by
    // an exclusion, and the model must still be listed exactly once.
    writeSettings(llmPiAi(
      "    deepseek-official:\n      models:\n        - id: deepseek-v4-pro\n          name: DeepSeek-V4-Pro\n          contextWindow: 777000\n",
    ));
    const catalog = readDshModelCatalog({ HOME: home });
    const ids = catalog.options.map((o) => o.id);
    expect(ids).not.toContain("deepseek-v4-pro");
    expect(ids.filter((id) => id === "DeepSeek-V4-Pro")).toHaveLength(1);
    const pro = catalog.options.find((o) => o.id === "DeepSeek-V4-Pro");
    expect(pro?.contextWindow).toBe(777000);
    expect(pro?.label).toBe("DeepSeek-V4-Pro");
    expect(pro?.images).toBe(false);
  });

  it("folds a stale DeepSeek-V4.1-Pro display name onto the V4-Pro row", () => {
    // A profile written while the picker misnamed Pro still declares the old
    // display name.  Without the fold it would appear as a second, duplicate
    // Pro row next to the live one.
    writeSettings(llmPiAi(
      "    deepseek-official:\n      models:\n        - id: deepseek-v4-pro\n          name: DeepSeek-V4.1-Pro\n          contextWindow: 888000\n",
    ));
    const catalog = readDshModelCatalog({ HOME: home });
    const ids = catalog.options.map((o) => o.id);
    expect(ids).not.toContain("DeepSeek-V4.1-Pro");
    expect(ids.filter((id) => id === "DeepSeek-V4-Pro")).toHaveLength(1);
    expect(catalog.options.find((o) => o.id === "DeepSeek-V4-Pro")?.contextWindow).toBe(888000);
  });

  it("folds a stock-spelling settings row onto its static row instead of duplicating the model", () => {
    // Stock dsh declares `deepseek-flash` (display name DeepSeek-V4.1-Flash).
    // Without the fold the picker would list the same model twice.
    writeSettings(llmPiAi("    deepseek-official:\n      models:\n        - id: deepseek-flash\n          name: DeepSeek-V4.1-Flash\n          contextWindow: 999000\n"));
    const catalog = readDshModelCatalog({ HOME: home });
    const ids = catalog.options.map((o) => o.id);
    expect(ids).not.toContain("deepseek-flash");
    expect(ids.filter((id) => id === "DeepSeek-V4.1-Flash")).toHaveLength(1);
    // The fold keeps the merge behavior: a live context window still wins.
    expect(catalog.options.find((o) => o.id === "DeepSeek-V4.1-Flash")?.contextWindow).toBe(999000);
  });

  it("folds an owner-override spelling (deepseek-v4.1-flash) onto the V4.1-Flash row", () => {
    writeSettings(llmPiAi("    deepseek-official:\n      models:\n        - id: deepseek-v4.1-flash\n"));
    const ids = readDshModelCatalog({ HOME: home }).options.map((o) => o.id);
    expect(ids).not.toContain("deepseek-v4.1-flash");
    expect(ids.filter((id) => id === "DeepSeek-V4.1-Flash")).toHaveLength(1);
  });

  it("falls back to the static catalog when there is no settings file", () => {
    expect(readDshModelCatalog({ HOME: home }).options.map((o) => o.id)).toEqual(STATIC_IDS);
  });

  it("falls back to the static catalog on unparseable YAML", () => {
    writeSettings("llm-pi-ai: [ this: is: not: valid\n\t- nope");
    expect(readDshModelCatalog({ HOME: home }).options.map((o) => o.id)).toEqual(STATIC_IDS);
  });

  it("falls back to the static catalog when there is no models block", () => {
    writeSettings(llmPiAi("    minimax:\n      apiKeyEnv: MINIMAX_API_KEY\n"));
    expect(readDshModelCatalog({ HOME: home }).options.map((o) => o.id)).toEqual(STATIC_IDS);
  });

  it("falls back to the static catalog when the provider map is empty", () => {
    writeSettings(llmPiAi("    {}\n"));
    expect(readDshModelCatalog({ HOME: home }).options.map((o) => o.id)).toEqual(STATIC_IDS);
  });

  it("ignores a provider whose models are not a list", () => {
    writeSettings(llmPiAi("    minimax:\n      models: nope\n"));
    expect(readDshModelCatalog({ HOME: home }).options.map((o) => o.id)).toEqual(STATIC_IDS);
  });

  it("ignores a malformed model row instead of emitting a nameless option", () => {
    writeSettings(llmPiAi("    minimax:\n      models:\n        - id: ''\n        - id: 7\n        - nonsense\n"));
    expect(readDshModelCatalog({ HOME: home }).options.map((o) => o.id)).toEqual(STATIC_IDS);
  });

  it("honors DSH_HOME over HOME", () => {
    const alt = mkdtempSync(join(tmpdir(), "dsh-alt-home-"));
    try {
      // DSH_HOME is dsh's engine home itself (the same directory that holds
      // .credentials.yaml), so settings.yaml sits directly inside it.
      mkdirSync(join(alt, "elsewhere"), { recursive: true });
      writeFileSync(
        join(alt, "elsewhere", "settings.yaml"),
        "llm-pi-ai:\n  providers:\n    minimax:\n      models:\n        - id: MiniMax-M9\n",
        "utf8",
      );
      const catalog = readDshModelCatalog({ HOME: home, DSH_HOME: join(alt, "elsewhere") });
      expect(catalog.options.map((o) => o.id)).toContain("MiniMax-M9");
    } finally {
      removeTempDir(alt);
    }
  });

  it("reads the real install's settings.yaml without dropping a static row", () => {
    // Guards the regression this design exists to prevent: on a machine whose
    // profile declares only the minimax provider, a wholesale replace would
    // delete the DeepSeek rows.
    const real = readDshModelCatalog({});
    for (const id of STATIC_IDS) expect(real.options.map((o) => o.id)).toContain(id);
  });
});

describe("dsh model option resolution (Clutch #54 consumer)", () => {
  // What stock dsh 0.1.5-rc.x advertises at session/new: opaque route tuples
  // whose ids are NOT the picker ids.
  const STOCK_ADVERTISED = [
    {
      id: "model",
      options: [
        {
          group: "deepseek-official",
          options: [
            { value: '["deepseek-official","deepseek-flash"]', name: "DeepSeek-V4.1-Flash" },
            { value: '["deepseek-official","deepseek-v4-pro"]', name: "DeepSeek-V4-Pro" },
          ],
        },
        {
          group: "minimax",
          options: [
            { value: '["minimax","MiniMax-M3.1-Flash"]', name: "MiniMax-M3.1-Flash" },
          ],
        },
      ],
    },
  ];

  it("sends the value the install declared for the picker id, not a value built from it", () => {
    expect(dshModelOptionValue("DeepSeek-V4.1-Flash", STOCK_ADVERTISED)).toBe(
      '["deepseek-official","deepseek-flash"]',
    );
  });

  it("resolves a pre-rename saved selection to the current declared Flash", () => {
    // Selections saved before the V4.1 rename store `deepseek-v4-flash`; the
    // stored id is never rewritten, but the wire value must be one dsh
    // actually advertises.
    expect(dshModelOptionValue("deepseek-v4-flash", STOCK_ADVERTISED)).toBe(
      '["deepseek-official","deepseek-flash"]',
    );
  });

  it("maps DeepSeek picker ids onto preferred stock wire ids when nothing is advertised", () => {
    // Clutch fix: empty-advertisement fallback used to send the picker display
    // id and produce unknown model option on stock dsh.  Preferred wire ids now.
    expect(dshModelOptionValue("DeepSeek-V4-Pro", undefined)).toBe('["deepseek-official","deepseek-v4-pro"]');
    expect(dshModelOptionValue("DeepSeek-V4-Pro", [])).toBe('["deepseek-official","deepseek-v4-pro"]');
    expect(dshModelOptionValue("DeepSeek-V4-Pro", [{ id: "model", options: [] }])).toBe(
      '["deepseek-official","deepseek-v4-pro"]',
    );
    expect(dshModelOptionValue("DeepSeek-V4.1-Flash", undefined)).toBe('["deepseek-official","deepseek-flash"]');
    expect(dshModelOptionValue("deepseek-pro")).toBe('["deepseek-official","deepseek-v4-pro"]');
  });

  describe("dshSupport.selectModel canonicalizes Flash only to an advertised option", () => {
    // An install whose settings.yaml declares Flash only under the settings alias.
    const SETTINGS_ADVERTISED = [
      {
        id: "model",
        options: [
          {
            group: "deepseek-official",
            options: [
              { value: '["deepseek-official","deepseek-v4.1-flash"]', name: "deepseek-v4.1-flash" },
              { value: '["deepseek-official","deepseek-v4-pro"]', name: "DeepSeek-V4-Pro" },
            ],
          },
        ],
      },
    ];
    // An install that declares both the alias and the stock id on one route.
    const BOTH_ADVERTISED = [
      {
        id: "model",
        options: [
          {
            group: "deepseek-official",
            options: [
              { value: '["deepseek-official","deepseek-v4.1-flash"]', name: "deepseek-v4.1-flash" },
              { value: '["deepseek-official","deepseek-flash"]', name: "deepseek-flash" },
            ],
          },
        ],
      },
    ];
    const valueForModel = (model: string, advertised?: readonly object[]) =>
      dshSupport.selectModel?.valueForModel?.(model, advertised);
    const FLASH = '["deepseek-official","deepseek-flash"]';
    const ALIAS = '["deepseek-official","deepseek-v4.1-flash"]';
    const FLASH_SPELLINGS = ["DeepSeek-V4.1-Flash", "deepseek-v4.1-flash", "deepseek-v4-1-flash", "deepseek v4.1 flash"];

    it("sends the stock Flash option when the session advertises it", () => {
      for (const model of FLASH_SPELLINGS) {
        expect(valueForModel(model, STOCK_ADVERTISED)).toBe(FLASH);
        expect(valueForModel(model, BOTH_ADVERTISED)).toBe(FLASH);
        expect(valueForModel(model, undefined)).toBe(FLASH);
      }
    });

    it("keeps the declared alias when the session does not advertise the stock id", () => {
      // dsh refuses any option it did not advertise ("unknown model option").
      for (const model of FLASH_SPELLINGS) {
        expect(valueForModel(model, SETTINGS_ADVERTISED)).toBe(ALIAS);
      }
    });

    it("resolves Pro through the advertised options unchanged", () => {
      expect(valueForModel("DeepSeek-V4-Pro", STOCK_ADVERTISED)).toBe('["deepseek-official","deepseek-v4-pro"]');
    });

    it("switches only to the stock option on the same provider route", () => {
      const otherRoute = parseAdvertisedDshModels([
        {
          id: "model",
          options: [
            { group: "deepseek-other", options: [{ value: '["deepseek-other","deepseek-v4.1-flash"]', name: "a" }] },
            { group: "deepseek-official", options: [{ value: FLASH, name: "b" }] },
          ],
        },
      ]);
      expect(dshCanonicalFlashWireValue('["deepseek-other","deepseek-v4.1-flash"]', otherRoute)).toBe(
        '["deepseek-other","deepseek-v4.1-flash"]',
      );
      expect(dshCanonicalFlashWireValue('["minimax","MiniMax-M3.1-Flash"]', otherRoute)).toBe(
        '["minimax","MiniMax-M3.1-Flash"]',
      );
      expect(dshCanonicalFlashWireValue("not-a-tuple", null)).toBe("not-a-tuple");
    });

    it("still refuses Flash when the session does not offer it", () => {
      const minimaxOnly = [
        { id: "model", options: [{ value: '["minimax","MiniMax-M3.1-Flash"]', name: "MiniMax-M3.1-Flash" }] },
      ];
      expect(() => valueForModel("deepseek-v4.1-flash", minimaxOnly)).toThrow(DshModelNotOfferedError);
    });
  });

  it("refuses a retired MiniMax id instead of silently substituting another model", () => {
    // The #729 retired-id exclusion through the new resolution path: M3 is not
    // advertised, and no alias family maps it onto M3.1-Flash, so the
    // turn fails as a catalog outage rather than running a model nobody picked.
    let thrown: unknown;
    try {
      dshModelOptionValue("MiniMax-M3", STOCK_ADVERTISED);
    } catch (error) {
      thrown = error;
    }
    expect(thrown).toBeInstanceOf(DshModelNotOfferedError);
    expect(classifyDshError(thrown)).toBe("model_catalog_outage");
    expect(dshSupport.classifyError?.(thrown)).toBe("model_catalog_outage");
  });

  it("never resolves a picker id into another provider's namespace", () => {
    // DeepSeek id against a MiniMax-only advertisement: no cross-provider
    // match, so the same outage classification instead of a wrong-model turn.
    expect(() => dshModelOptionValue("DeepSeek-V4.1-Flash", [
      { id: "model", options: [{ value: '["minimax","MiniMax-M3.1-Flash"]', name: "MiniMax-M3.1-Flash" }] },
    ])).toThrow(DshModelNotOfferedError);
  });

  it("names the provider route of a refused model, so a wrong-route pick does not read as a contradiction", () => {
    // Clutch #56: a model declared only under another provider stays refused
    // (a different route has its own credentials and billing), and the error
    // now lists offers as provider/id and says where the model is declared.
    let thrown: unknown;
    try {
      dshModelOptionValue("MiniMax-M3.1-Flash", [
        {
          id: "model",
          options: [
            { group: "deepseek-official", options: [{ value: '["deepseek-official","deepseek-flash"]', name: "DeepSeek-V4.1-Flash" }] },
            { group: "minimax-cn", options: [{ value: '["minimax-cn","MiniMax-M3.1-Flash"]', name: "MiniMax-M3.1-Flash" }] },
          ],
        },
      ]);
    } catch (error) {
      thrown = error;
    }
    expect(thrown).toBeInstanceOf(DshModelNotOfferedError);
    const error = thrown as DshModelNotOfferedError;
    expect(error.elsewhere).toEqual(["minimax-cn"]);
    expect(error.offered).toContain("minimax-cn/MiniMax-M3.1-Flash");
    expect(error.message).toContain("MiniMax-M3.1-Flash is declared only under minimax-cn");
    expect(dshSupport.classifyError?.(error)).toBe("model_catalog_outage");
  });
});

// Clutch publishes per-model effort levels for MiniMax M3.1 on DSH, which
// exist only when the install's settings.yaml entry declares
// `reasoningEfforts` (stock dsh does not catalog M3.1).  The live catalog
// gates the picker on that entry, and configureSession is Clutch's.
describe("DSH MiniMax M3.1 reasoning effort", () => {
  // Clutch's per-model table (and configureSession) still key M3.1 by the
  // retired Preview id; the installed engine and the picker row use the
  // renamed id (BOTFLEET-4E).
  const M31 = "MiniMax-M3.1-Flash-Preview";
  const M31_ROW = "MiniMax-M3.1-Flash";
  const M31_LEVELS = ["low", "medium", "high", "xhigh", "max"];
  const m31Entry = (extra = "", id = M31_ROW) =>
    `llm-pi-ai:\n  providers:\n    minimax:\n      apiKeyEnv: MINIMAX_API_KEY\n      models:\n` +
    `        - id: MiniMax-M2.7-highspeed\n` +
    `        - id: ${id}\n          contextWindow: 1000000\n${extra}`;
  const CONFIGURED =
    "          reasoningEfforts: { low: low, medium: medium, high: high, xhigh: xhigh, max: max }\n" +
    "          compat: { forceAdaptiveThinking: true }\n";
  const ADAPTIVE = "          compat: { forceAdaptiveThinking: true }\n";

  describe("live catalog", () => {
    let home: string;
    const catalogWith = (yaml: string | null) => {
      if (yaml !== null) {
        mkdirSync(join(home, ".dsh"), { recursive: true });
        writeFileSync(join(home, ".dsh", "settings.yaml"), yaml, "utf8");
      }
      return readDshModelCatalog({ HOME: home });
    };
    const levelsOf = (catalog: ReturnType<typeof readDshModelCatalog>, id: string) =>
      catalog.options.find((option) => option.id === id)?.effortLevels;

    beforeEach(() => {
      home = mkdtempSync(join(tmpdir(), "dsh-m31-effort-"));
    });

    afterEach(() => {
      removeTempDir(home);
    });

    it("offers M3.1's levels, xhigh included, when the settings entry declares them", () => {
      const catalog = catalogWith(m31Entry(CONFIGURED));
      expect(levelsOf(catalog, M31_ROW)).toEqual(M31_LEVELS);
      // Every other row keeps no levels of its own: DeepSeek takes the
      // engine-wide list, and the client's DSH MiniMax rule hides M2.7.
      for (const id of ["DeepSeek-V4.1-Flash", "DeepSeek-V4-Pro", "MiniMax-M2.7-highspeed"]) {
        expect(levelsOf(catalog, id)).toBeUndefined();
      }
    });

    it("offers no M3.1 level when the entry has no reasoningEfforts, so dsh never refuses a pick", () => {
      // The adaptive flag is set in both, so reasoningEfforts is what is missing.
      expect(levelsOf(catalogWith(m31Entry(ADAPTIVE)), M31_ROW)).toEqual([]);
      expect(levelsOf(catalogWith(m31Entry(`          reasoningEfforts: false\n${ADAPTIVE}`)), M31_ROW)).toEqual([]);
    });

    it("offers no M3.1 level unless the entry forces adaptive thinking", () => {
      // Without compat.forceAdaptiveThinking pi-ai sends fixed budgets, clamps
      // xhigh and max to high, and sends no output_config.effort, so most of
      // the levels would run the same request.
      const efforts = "          reasoningEfforts: { low: low, medium: medium, high: high, xhigh: xhigh, max: max }\n";
      expect(levelsOf(catalogWith(m31Entry(efforts)), M31_ROW)).toEqual([]);
      expect(
        levelsOf(catalogWith(m31Entry(`${efforts}          compat: { forceAdaptiveThinking: false }\n`)), M31_ROW),
      ).toEqual([]);
    });

    it("offers no M3.1 level without a settings file", () => {
      expect(levelsOf(catalogWith(null), M31_ROW)).toEqual([]);
    });

    it("reads the entry from the engine home when DSH_HOME is set", () => {
      // DSH_HOME is dsh's engine home itself, with no .dsh folder inside it.
      const engineHome = join(home, "engine-home");
      mkdirSync(engineHome, { recursive: true });
      writeFileSync(join(engineHome, "settings.yaml"), m31Entry(CONFIGURED), "utf8");
      expect(levelsOf(readDshModelCatalog({ HOME: home, DSH_HOME: engineHome }), M31_ROW)).toEqual(M31_LEVELS);
      // The old lookup went one .dsh too deep and found nothing.
      expect(levelsOf(readDshModelCatalog({ HOME: home, DSH_HOME: join(home, "missing") }), M31_ROW)).toEqual([]);
    });

    it("keeps only the levels the entry maps", () => {
      const subset = "          reasoningEfforts: { high: high, max: max }\n";
      expect(levelsOf(catalogWith(m31Entry(subset + ADAPTIVE)), M31_ROW)).toEqual(["high", "max"]);
    });

    it("reads levels only from the renamed entry, never a stale Preview one", () => {
      // A settings file written before the rename declares the Preview id.
      // That row is excluded and the engine refuses it, so its levels must
      // not light up the renamed row.
      const catalog = catalogWith(m31Entry(CONFIGURED, M31));
      expect(levelsOf(catalog, M31_ROW)).toEqual([]);
      expect(catalog.options.some((option) => option.id === M31)).toBe(false);
    });
  });

  it("passes the Clutch per-model map through as a fallback for the static catalog", () => {
    expect(dshSupport.perModelEffortLevels?.[M31]).toEqual(M31_LEVELS);
    expect(dshSupport.effortLevels).toEqual(["none", "high", "max"]);
  });

  describe("configureSession", () => {
    const calls: Array<{ method: string; params: unknown }> = [];
    const request = async (method: string, params: unknown) => {
      calls.push({ method, params });
      return { configOptions: [{ id: "reasoning_effort", currentValue: (params as { value: string }).value }] };
    };

    beforeEach(() => {
      calls.length = 0;
    });

    const configure = (turn: { model?: string; effort?: "none" | "low" | "medium" | "high" | "xhigh" | "max" }) =>
      dshSupport.configureSession({
        request,
        sessionId: "s1",
        config: { cli: "dsh" } as never,
        turn: { threadId: "t1", text: "hi", ...turn },
        sessionModels: [],
      });

    it("sends xhigh for M3.1", async () => {
      await configure({ model: M31, effort: "xhigh" });
      expect(calls).toEqual([
        { method: "session/set_config_option", params: { sessionId: "s1", configId: "reasoning_effort", value: "xhigh" } },
      ]);
    });

    it("clears a sticky M3.1 level to dsh's provider default when the turn picks Default", async () => {
      await configure({ model: M31 });
      expect(calls).toEqual([
        { method: "session/set_config_option", params: { sessionId: "s1", configId: "reasoning_effort", value: "" } },
      ]);
    });

    it("swallows only dsh's invalid-params refusal of the provider default", async () => {
      const refuse = Object.assign(new Error("Invalid params: unknown reasoning effort"), { code: -32602 });
      const failing = (error: Error) =>
        dshSupport.configureSession({
          request: async (method: string, params: unknown) => {
            calls.push({ method, params });
            throw error;
          },
          sessionId: "s1",
          config: { cli: "dsh" } as never,
          turn: { threadId: "t1", text: "hi", model: M31 },
          sessionModels: [],
        });
      await expect(failing(refuse)).resolves.toBeUndefined();
      // A timeout carries no wire code and an internal error carries -32603: neither is a refusal.
      const timeout = new Error("session/set_config_option timed out after 20 s");
      await expect(failing(timeout)).rejects.toBe(timeout);
      const internal = Object.assign(new Error("Internal error"), { code: -32603 });
      await expect(failing(internal)).rejects.toBe(internal);
      expect(calls).toHaveLength(3);
    });

    it("still sends nothing for Default on DeepSeek and on DSH MiniMax rows without levels", async () => {
      await configure({ model: "DeepSeek-V4-Pro" });
      await configure({ model: "MiniMax-M2.7-highspeed" });
      expect(calls).toEqual([]);
    });

    it("still maps none to off for DeepSeek", async () => {
      await configure({ model: "DeepSeek-V4.1-Flash", effort: "none" });
      expect(calls).toEqual([
        { method: "session/set_config_option", params: { sessionId: "s1", configId: "reasoning_effort", value: "off" } },
      ]);
    });
  });

  describe("native turns", () => {
    let instance: ProviderInstance | undefined;
    let recorder: EventRecorder | undefined;
    let scratch: string;
    const m31Value = '["minimax","MiniMax-M3.1-Flash-Preview"]';
    const flashValue = '["deepseek-official","deepseek-flash"]';

    beforeEach(() => {
      ensureDirs();
      chmodSync(FAKE_CLI, 0o755);
      scratch = mkdtempSync(join(tmpdir(), "botfleet-dsh-m31-"));
      process.env.FAKE_ACP_DUMP = join(scratch, "dsh.json");
      process.env.FAKE_ACP_MODELS_JSON = JSON.stringify([flashValue, m31Value]);
      // dsh's M3.1 offer, minus the provider-default "" the fake cannot list.
      process.env.FAKE_ACP_REASONING_EFFORTS = M31_LEVELS.join(",");
    });

    afterEach(async () => {
      delete process.env.FAKE_ACP_DUMP;
      delete process.env.FAKE_ACP_MODELS_JSON;
      delete process.env.FAKE_ACP_REASONING_EFFORTS;
      recorder?.stop();
      await instance?.dispose();
      await removeTempDir(scratch);
    });

    const run = async (threadId: string, effort?: "xhigh") => {
      instance = await DshAgentDriver.create({
        instanceId: "dsh-m31-test",
        displayName: "Clutch",
        environment: { HOME: scratch },
        enabled: true,
        config: { cli: FAKE_CLI, fullAuto: false },
      });
      recorder = recordEvents(instance.adapter);
      await instance.adapter.sendTurn({ threadId, text: "think hard", model: M31, ...(effort ? { effort } : {}) });
      return recorder.until((event) => event.type === "turn.completed");
    };
    const configCalls = () => JSON.parse(readFileSync(`${process.env.FAKE_ACP_DUMP}.config.json`, "utf8"));

    it("switches to M3.1 and sets xhigh before prompting", async () => {
      const done = await run("dsh-m31-xhigh", "xhigh");
      expect(done).toMatchObject({ ok: true });
      expect(configCalls()).toEqual([
        { method: "session/set_config_option", params: { sessionId: "fake-acp-session", configId: "model", value: m31Value } },
        { method: "session/set_config_option", params: { sessionId: "fake-acp-session", configId: "reasoning_effort", value: "xhigh" } },
      ]);
    });

    it("never fails a Default turn when dsh refuses the provider-default value", async () => {
      // The fake refuses "" (it is not in its list), the shape of a route that
      // declares its own default effort.  Default is best effort, so the turn
      // runs at the session's level instead of failing.
      const rpcDump = join(scratch, "rpc.json");
      process.env.FAKE_ACP_RPC_DUMP = rpcDump;
      try {
        const done = await run("dsh-m31-default");
        expect(done).toMatchObject({ ok: true });
      } finally {
        delete process.env.FAKE_ACP_RPC_DUMP;
      }
      // The fake's config dump only records accepted sets, so a turn that
      // never sent "" would look identical there.  The RPC dump records every
      // request: the model switch and then the refused "" both arrive, before
      // the prompt.
      const methods = JSON.parse(readFileSync(rpcDump, "utf8")) as string[];
      const sets = methods.flatMap((method, index) => (method === "session/set_config_option" ? [index] : []));
      expect(sets).toHaveLength(2);
      expect(sets[1]).toBeLessThan(methods.indexOf("session/prompt"));
      expect(configCalls()).toEqual([
        { method: "session/set_config_option", params: { sessionId: "fake-acp-session", configId: "model", value: m31Value } },
      ]);
    });
  });
});
