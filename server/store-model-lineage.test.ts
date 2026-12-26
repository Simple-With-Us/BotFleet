// The load-time model-lineage migration (Store.reconcileModelLineage):
// owner-directed Latest flags once, retired and superseded ids forward on
// every pass, one notice per moved bot, message rows left alone, and
// retired per-model usage folded forward.
import { existsSync, mkdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { z } from "zod";

import { DATA_DIR } from "./config.ts";
import type { ModelSelection } from "./contracts.ts";
import { Store, type BotRecord } from "./store.ts";
import { lineageContextFor, modelNameFor } from "./model-lineage.ts";
import { STATIC_CLAUDE_MODELS } from "./claude-models.ts";
import { STATIC_GROK_MODELS } from "./drivers/acp/grok.ts";
import { STATIC_CODEX_MODELS } from "./drivers/codex-catalog.ts";
import { OWNER_DIRECTED_DEFAULT_PRIMARY, OWNER_DIRECTED_LATEST } from "../shared/model-lineage.ts";

const CODEX_LIVE = {
  default: "gpt-5.6-luna",
  options: ["gpt-6-astra", "gpt-5.6-sol", "gpt-5.6-terra", "gpt-5.6-luna", "gpt-5.5"].map((id) => ({ id, label: id })),
};

let claudeLoaded = true;
let codexModels: { default: string; options: Array<{ id: string; label: string }> } = CODEX_LIVE;
const instance = (id: string) =>
  ({
    claude: { driverKind: "claudeAgent", models: STATIC_CLAUDE_MODELS },
    codex: { driverKind: "codex", models: codexModels },
    grok: { driverKind: "grokAgent", models: STATIC_GROK_MODELS },
    dsh: { driverKind: "dshAgent", models: { default: "DeepSeek-V4.1-Flash", options: [{ id: "DeepSeek-V4.1-Flash", label: "DeepSeek-V4.1-Flash" }] } },
    muse: {
      driverKind: "museAgent",
      models: {
        default: "muse-spark-1.3-contributor",
        options: [
          {
            id: "muse-spark-1.3-contributor",
            label: "Muse Code Spark 1.3 Contributor",
            effortLevels: ["low", "medium", "high", "xhigh"],
          },
        ],
      },
    },
  })[id === "claude" && !claudeLoaded ? "" : id];

const reconcile = (store: Store, ownerDirective = false, defaultPrimaryDirective = false) =>
  store.reconcileModelLineage({
    contextFor: (id) =>
      lineageContextFor(
        instance(id),
        id === "muse" ? (model) => (model === "muse-spark-1.3-contributor" ? ["low", "medium", "high", "xhigh"] : undefined) : undefined,
      ),
    nameFor: (id, model) => modelNameFor(instance(id)?.models, model),
    ownerDirective,
    defaultPrimaryDirective,
  });

function seedBots(bots: Array<Partial<BotRecord> & { id: string; modelSelection: ModelSelection }>) {
  mkdirSync(DATA_DIR, { recursive: true });
  writeFileSync(
    join(DATA_DIR, "bots.json"),
    JSON.stringify(
      bots.map((bot, i) => ({
        threadId: `thread-${bot.id}`,
        name: bot.id,
        title: "",
        description: "",
        notifications: false,
        color: "blue",
        unread: false,
        resumeCursors: {},
        createdAt: 1_000 + i,
        tasks: [{ threadId: `thread-${bot.id}`, title: "Main", createdAt: 1_000 + i, resumeCursors: {} }],
        ...bot,
      })),
    ),
  );
}

export const ModelLineageMarkerSchema = z
  .object({
    applied: z.array(z.string()),
    pending: z.record(z.string(), z.array(z.string())).optional(),
  })
  .strict();

export type ModelLineageMarker = z.infer<typeof ModelLineageMarkerSchema>;

const notices = (store: Store, bot: BotRecord) =>
  store.messagesFor(bot.threadId).filter((m) => m.kind === "activity" && m.tool?.kind === "notice");

beforeEach(() => {
  vi.useFakeTimers({ toFake: ["setTimeout", "clearTimeout"] });
  rmSync(DATA_DIR, { recursive: true, force: true });
  codexModels = CODEX_LIVE;
  claudeLoaded = true;
  vi.spyOn(console, "log").mockImplementation(() => {});
});

afterEach(() => {
  vi.restoreAllMocks();
  vi.useRealTimers();
});

describe("Store.reconcileModelLineage", () => {
  it("moves the Deployer chain forward, floats Sonnet and Luna, and posts one notice", () => {
    seedBots([
      {
        id: "deployer",
        modelSelection: {
          instanceId: "dsh",
          model: "DeepSeek-V4.1-Flash",
          fallbacks: [
            { instanceId: "claude", model: "claude-3-7-sonnet" },
            { instanceId: "codex", model: "gpt-5.6-luna" },
            { instanceId: "grok", model: "grok-4.6" },
          ],
        },
        activeModelSelection: { instanceId: "claude", model: "claude-3-7-sonnet" },
      },
      { id: "plumber", modelSelection: { instanceId: "claude", model: "claude-sonnet-5" } },
      { id: "untouched", modelSelection: { instanceId: "claude", model: "claude-opus-5-6" } },
    ]);
    const store = new Store(() => ({ instanceId: "claude", model: "claude-sonnet-5-6" }));
    const results = reconcile(store, true);

    const deployer = store.bot("deployer")!;
    expect(deployer.modelSelection).toEqual({
      instanceId: "dsh",
      model: "DeepSeek-V4.1-Flash",
      fallbacks: [
        { instanceId: "claude", model: "claude-sonnet-5-6", latest: "sonnet" },
        { instanceId: "codex", model: "gpt-5.6-luna", latest: "luna" },
        { instanceId: "grok", model: "grok-4.7", latest: "grok" },
      ],
    });
    expect(deployer.activeModelSelection).toEqual({ instanceId: "claude", model: "claude-sonnet-5-6", latest: "sonnet" });
    expect(store.bot("plumber")!.modelSelection).toEqual({ instanceId: "claude", model: "claude-sonnet-5-6", latest: "sonnet" });
    expect(store.bot("untouched")!.modelSelection).toEqual({ instanceId: "claude", model: "claude-opus-5-6" });

    expect(results.map((r) => r.botId)).toEqual(["deployer", "plumber"]);
    const [notice] = notices(store, deployer);
    expect(notices(store, deployer)).toHaveLength(1);
    expect(notice!.tool!.name).toBe(
      "Model update: fallback 1 Claude Sonnet 3.7 → Latest Sonnet (Claude Sonnet 5.6) · fallback 2 gpt-5.6-luna → Latest Luna (gpt-5.6-luna) · fallback 3 Grok 4.6 → Latest Grok (Grok 4.7)",
    );
    expect(notices(store, store.bot("untouched")!)).toHaveLength(0);

    const marker = JSON.parse(readFileSync(join(DATA_DIR, "model-lineage.json"), "utf8"));
    expect(marker.applied).toEqual([OWNER_DIRECTED_LATEST.id]);

    // The move is on disk, not just in memory.
    const onDisk = JSON.parse(readFileSync(join(DATA_DIR, "bots.json"), "utf8")) as BotRecord[];
    expect(onDisk.find((b) => b.id === "deployer")!.modelSelection.fallbacks![0]).toEqual({
      instanceId: "claude",
      model: "claude-sonnet-5-6",
      latest: "sonnet",
    });
  });

  it("is idempotent and never re-floats a selection pinned after the one-time move", () => {
    seedBots([{ id: "plumber", modelSelection: { instanceId: "claude", model: "claude-sonnet-5" } }]);
    const store = new Store(() => ({ instanceId: "claude", model: "claude-sonnet-5-5" }));
    reconcile(store, true);
    expect(reconcile(store, true)).toEqual([]);
    expect(notices(store, store.bot("plumber")!)).toHaveLength(1);

    // The person pins Sonnet 5.6 explicitly; a later boot must keep it pinned.
    store.patchBot("plumber", { modelSelection: { instanceId: "claude", model: "claude-sonnet-5-6" } });
    expect(reconcile(store, true)).toEqual([]);
    expect(store.bot("plumber")!.modelSelection).toEqual({ instanceId: "claude", model: "claude-sonnet-5-6" });
  });

  it("records a selection whose engine has no context as pending, and floats it once the engine is back", () => {
    seedBots([{ id: "plumber", modelSelection: { instanceId: "claude", model: "claude-sonnet-5" } }]);
    const store = new Store(() => ({ instanceId: "claude", model: "claude-sonnet-5-5" }));
    const markerPath = join(DATA_DIR, "model-lineage.json");
    claudeLoaded = false;
    reconcile(store, true);
    expect(store.bot("plumber")!.modelSelection).toEqual({ instanceId: "claude", model: "claude-sonnet-5" });
    expect(JSON.parse(readFileSync(markerPath, "utf8"))).toEqual({
      applied: [OWNER_DIRECTED_LATEST.id],
      pending: { [OWNER_DIRECTED_LATEST.id]: [JSON.stringify(["plumber", "bot", "primary", "claude"])] },
    });
    claudeLoaded = true;
    reconcile(store, true);
    expect(store.bot("plumber")!.modelSelection).toEqual({ instanceId: "claude", model: "claude-sonnet-5-6", latest: "sonnet" });
    expect(JSON.parse(readFileSync(markerPath, "utf8"))).toEqual({ applied: [OWNER_DIRECTED_LATEST.id] });
  });

  it("still floats a pending entry that a regular pass moved forward before the next boot", () => {
    // The Claude engine failed to load at boot, then loaded without a
    // restart: the regular pass moves the pinned id to 5.5, and the next
    // boot must still find the entry and float it.
    seedBots([
      {
        id: "plumber",
        modelSelection: {
          instanceId: "dsh",
          model: "DeepSeek-V4.1-Flash",
          fallbacks: [{ instanceId: "claude", model: "claude-sonnet-5" }],
        },
      },
    ]);
    const store = new Store(() => ({ instanceId: "claude", model: "claude-sonnet-5-5" }));
    const markerPath = join(DATA_DIR, "model-lineage.json");
    claudeLoaded = false;
    reconcile(store, true);
    expect(JSON.parse(readFileSync(markerPath, "utf8")).pending[OWNER_DIRECTED_LATEST.id]).toEqual([
      JSON.stringify(["plumber", "bot", "fallback 1", "claude"]),
    ]);

    claudeLoaded = true;
    reconcile(store);
    expect(store.bot("plumber")!.modelSelection.fallbacks).toEqual([{ instanceId: "claude", model: "claude-sonnet-5-6" }]);

    reconcile(store, true);
    expect(store.bot("plumber")!.modelSelection.fallbacks).toEqual([
      { instanceId: "claude", model: "claude-sonnet-5-6", latest: "sonnet" },
    ]);
    expect(JSON.parse(readFileSync(markerPath, "utf8"))).toEqual({ applied: [OWNER_DIRECTED_LATEST.id] });
  });

  it("keeps the Codex cursor when only a fallback on the same instance moves, and drops it when the primary does", () => {
    const cursors = () => ({ codex: "thread-old", claude: "keep" });
    seedBots([
      {
        id: "b",
        modelSelection: {
          instanceId: "codex",
          model: "gpt-5.5",
          fallbacks: [{ instanceId: "codex", model: "gpt-5.6-luna", latest: "luna" }],
        },
        resumeCursors: cursors(),
        tasks: [{ threadId: "thread-b", title: "Main", createdAt: 1_000, resumeCursors: cursors() }],
      },
    ]);
    const store = new Store(() => ({ instanceId: "claude", model: "claude-sonnet-5-5" }));
    codexModels = { ...CODEX_LIVE, options: [...CODEX_LIVE.options, { id: "gpt-6-luna", label: "GPT-6 Luna" }] };
    reconcile(store);
    const bot = store.bot("b")!;
    expect(bot.modelSelection.fallbacks![0]!.model).toBe("gpt-6-luna");
    expect(bot.modelSelection.model).toBe("gpt-5.5");
    expect(bot.resumeCursors).toEqual(cursors());
    expect(bot.tasks![0]!.resumeCursors).toEqual(cursors());

    // A fallback on its own Codex instance keeps its own cursor, and that
    // one is dropped when it moves.
    const other = () => ({ codex: "thread-primary", codex2: "thread-fallback" });
    seedBots([
      {
        id: "c",
        modelSelection: {
          instanceId: "codex",
          model: "gpt-5.5",
          fallbacks: [{ instanceId: "codex2", model: "gpt-5.6-luna", latest: "luna" }],
        },
        resumeCursors: other(),
        tasks: [{ threadId: "thread-c", title: "Main", createdAt: 1_001, resumeCursors: other() }],
      },
    ]);
    const second = new Store(() => ({ instanceId: "claude", model: "claude-sonnet-5-5" }));
    second.reconcileModelLineage({
      contextFor: (id) => lineageContextFor(id === "codex2" ? instance("codex") : instance(id)),
      nameFor: (id, model) => modelNameFor(instance(id === "codex2" ? "codex" : id)?.models, model),
    });
    expect(second.bot("c")!.modelSelection.fallbacks![0]!.model).toBe("gpt-6-luna");
    expect(second.bot("c")!.resumeCursors).toEqual({ codex: "thread-primary" });
  });

  it("never flags an id on a shadow engine, and judges it against the real catalog once it loads", () => {
    // "claude-sonnet-5" is this operator's own row on the Claude engine,
    // which failed to load on the first upgraded boot.
    seedBots([
      { id: "custom", modelSelection: { instanceId: "claude", model: "claude-sonnet-5" } },
      { id: "other", modelSelection: { instanceId: "dsh", model: "DeepSeek-V4.1-Flash" } },
    ]);
    const store = new Store(() => ({ instanceId: "claude", model: "claude-sonnet-5-5" }));
    const markerPath = join(DATA_DIR, "model-lineage.json");
    const shadow = (id: string) =>
      id === "claude"
        ? { driverKind: "claudeAgent", offeredIds: [], authoritative: false, catalogPending: true }
        : lineageContextFor(instance(id));
    const withCustomRow = (id: string) => {
      const context = lineageContextFor(instance(id));
      return id === "claude" && context ? { ...context, customIds: ["claude-sonnet-5"] } : context;
    };
    const run = (contextFor: typeof shadow) =>
      store.reconcileModelLineage({ contextFor, nameFor: (id, model) => modelNameFor(instance(id)?.models, model), ownerDirective: true });

    run(shadow);
    expect(store.bot("custom")!.modelSelection).toEqual({ instanceId: "claude", model: "claude-sonnet-5" });
    expect(JSON.parse(readFileSync(markerPath, "utf8")).pending[OWNER_DIRECTED_LATEST.id]).toEqual([
      JSON.stringify(["custom", "bot", "primary", "claude"]),
    ]);

    run(withCustomRow);
    expect(store.bot("custom")!.modelSelection).toEqual({ instanceId: "claude", model: "claude-sonnet-5" });
    expect(JSON.parse(readFileSync(markerPath, "utf8"))).toEqual({ applied: [OWNER_DIRECTED_LATEST.id] });
  });

  it("never re-floats a migrated selection pinned while another engine is still pending", () => {
    seedBots([
      { id: "plumber", modelSelection: { instanceId: "claude", model: "claude-sonnet-5" } },
      { id: "coder", modelSelection: { instanceId: "codex", model: "gpt-5.6-luna" } },
    ]);
    const store = new Store(() => ({ instanceId: "claude", model: "claude-sonnet-5-5" }));
    const codexShadow = (id: string) =>
      id === "codex"
        ? { driverKind: "codex", offeredIds: [], authoritative: false, catalogPending: true }
        : lineageContextFor(instance(id));
    const run = (contextFor: (id: string) => ReturnType<typeof lineageContextFor>) =>
      store.reconcileModelLineage({ contextFor, nameFor: (id, model) => modelNameFor(instance(id)?.models, model), ownerDirective: true });

    run(codexShadow);
    expect(store.bot("plumber")!.modelSelection).toEqual({ instanceId: "claude", model: "claude-sonnet-5-6", latest: "sonnet" });
    expect(store.bot("coder")!.modelSelection).toEqual({ instanceId: "codex", model: "gpt-5.6-luna" });

    // The person pins Sonnet 5.6; Codex is still not loaded at the next boot.
    store.patchBot("plumber", { modelSelection: { instanceId: "claude", model: "claude-sonnet-5-6" } });
    run(codexShadow);
    expect(store.bot("plumber")!.modelSelection).toEqual({ instanceId: "claude", model: "claude-sonnet-5-6" });

    // Codex is back: only the entry that was waiting on it floats.
    run((id) => lineageContextFor(instance(id)));
    expect(store.bot("plumber")!.modelSelection).toEqual({ instanceId: "claude", model: "claude-sonnet-5-6" });
    expect(store.bot("coder")!.modelSelection).toEqual({ instanceId: "codex", model: "gpt-5.6-luna", latest: "luna" });
    expect(JSON.parse(readFileSync(join(DATA_DIR, "model-lineage.json"), "utf8"))).toEqual({ applied: [OWNER_DIRECTED_LATEST.id] });
  });

  it("drops the native Codex resume cursor when a reconcile rewrites that engine's model", () => {
    seedBots([
      {
        id: "b",
        modelSelection: { instanceId: "codex", model: "gpt-5.6-luna", latest: "luna" },
        resumeCursors: { codex: "thread-old", claude: "keep" },
        tasks: [{ threadId: "thread-b", title: "Main", createdAt: 1_000, resumeCursors: { codex: "thread-old", claude: "keep" } }],
      },
    ]);
    const store = new Store(() => ({ instanceId: "claude", model: "claude-sonnet-5-5" }));
    codexModels = { ...CODEX_LIVE, options: [...CODEX_LIVE.options, { id: "gpt-6-luna", label: "GPT-6 Luna" }] };
    reconcile(store);
    const bot = store.bot("b")!;
    expect(bot.modelSelection.model).toBe("gpt-6-luna");
    expect(bot.resumeCursors).toEqual({ claude: "keep" });
    expect(bot.tasks![0]!.resumeCursors).toEqual({ claude: "keep" });
  });

  it("drops a task's Codex cursor when its own selection moves, and keeps a Claude cursor across a Claude move", () => {
    seedBots([
      {
        id: "b",
        modelSelection: { instanceId: "claude", model: "claude-sonnet-5", latest: "sonnet" },
        resumeCursors: { codex: "thread-old", claude: "claude-session" },
        tasks: [
          {
            threadId: "thread-b",
            title: "Main",
            createdAt: 1_000,
            modelSelection: { instanceId: "codex", model: "gpt-5.6-luna", latest: "luna" },
            resumeCursors: { codex: "thread-old", claude: "claude-session" },
          },
        ],
      },
    ]);
    const store = new Store(() => ({ instanceId: "claude", model: "claude-sonnet-5-5" }));
    codexModels = { ...CODEX_LIVE, options: [...CODEX_LIVE.options, { id: "gpt-6-luna", label: "GPT-6 Luna" }] };
    reconcile(store);
    const bot = store.bot("b")!;
    expect(bot.modelSelection).toEqual({ instanceId: "claude", model: "claude-sonnet-5-6", latest: "sonnet" });
    expect(bot.tasks![0]!.modelSelection).toEqual({ instanceId: "codex", model: "gpt-6-luna", latest: "luna" });
    expect(bot.tasks![0]!.resumeCursors).toEqual({ claude: "claude-session" });
    // The bot's legacy mirror follows the task shown in chat.
    expect(bot.resumeCursors).toEqual({ claude: "claude-session" });
  });

  it("resolves Latest Luna only once the live catalog offers a newer Luna", () => {
    seedBots([{ id: "b", modelSelection: { instanceId: "codex", model: "gpt-5.6-luna", latest: "luna" } }]);
    const store = new Store(() => ({ instanceId: "claude", model: "claude-sonnet-5-5" }));

    // BotFleet's built-in fallback is not the account's answer, so nothing
    // resolves against it.
    codexModels = STATIC_CODEX_MODELS;
    expect(reconcile(store)).toEqual([]);
    expect(store.bot("b")!.modelSelection.model).toBe("gpt-5.6-luna");

    codexModels = { ...CODEX_LIVE, options: [...CODEX_LIVE.options, { id: "gpt-6-luna", label: "GPT-6 Luna" }] };
    reconcile(store);
    expect(store.bot("b")!.modelSelection).toEqual({ instanceId: "codex", model: "gpt-6-luna", latest: "luna" });
  });

  it("rewrites task selections and leaves recorded usage and message attribution alone", () => {
    seedBots([
      {
        id: "b",
        modelSelection: { instanceId: "claude", model: "claude-opus-5-6" },
        tasks: [
          {
            threadId: "thread-b",
            title: "Main",
            createdAt: 1,
            resumeCursors: {},
            modelSelection: { instanceId: "grok", model: "grok-4.5" },
            activeModelSelection: { instanceId: "grok", model: "grok-4.5" },
            usage: { input: 10, output: 5, costUsd: null, turns: 1 },
            usageByInstance: {
              grok: {
                input: 10,
                output: 5,
                costUsd: null,
                turns: 1,
                engineId: "grokAgent",
                byModel: { "grok-4.5": { input: 10, output: 5, costUsd: null, turns: 1 } },
              },
            },
          } as never,
        ],
      },
    ]);
    const store = new Store(() => ({ instanceId: "claude", model: "claude-sonnet-5-5" }));
    const reply = store.appendMessage("thread-b", {
      role: "bot",
      kind: "text",
      text: "done",
      modelSelection: { instanceId: "grok", model: "grok-4.5" },
    });
    reconcile(store, true);

    const task = store.tasks("b")[0]!;
    expect(task.modelSelection).toEqual({ instanceId: "grok", model: "grok-4.7", latest: "grok" });
    expect(task.activeModelSelection).toEqual({ instanceId: "grok", model: "grok-4.7", latest: "grok" });
    // No aliasing: the usage bucket and the reply keep the slug that ran.
    expect(Object.keys(task.usageByInstance!.grok!.byModel!)).toEqual(["grok-4.5"]);
    expect(store.messagesFor("thread-b").find((m) => m.id === reply.id)!.modelSelection).toEqual({
      instanceId: "grok",
      model: "grok-4.5",
    });
    expect(notices(store, store.bot("b")!)[0]!.tool!.name).toBe(
      "Model update: primary Grok 4.5 → Latest Grok (Grok 4.7) (task “Main”)",
    );
  });

  it("folds banked per-model usage for retired ids onto the live successor, keeping message rows as ran", () => {
    seedBots([
      {
        id: "b",
        modelSelection: { instanceId: "claude", model: "claude-sonnet-5-5" },
        roomUsageByInstance: {
          dsh: {
            input: 7,
            output: 0,
            costUsd: null,
            turns: 1,
            lastAt: 1,
            engineId: "dshAgent",
            byModel: { "MiniMax-M3": { input: 7, output: 0, costUsd: null, turns: 1 } },
          },
        },
        tasks: [
          // SAFETY: the seed task carries only the fields this test reads;
          // the Store supplies the rest of TaskRecord on load, the same
          // reliance as the sibling seeds in this suite.
          {
            threadId: "thread-b",
            title: "Main",
            createdAt: 1,
            resumeCursors: {},
            usage: { input: 150, output: 15, costUsd: 0.5, turns: 5 },
            usageByInstance: {
              minimax: {
                input: 150,
                output: 15,
                costUsd: 0.5,
                turns: 5,
                engineId: "minimax",
                byModel: {
                  "MiniMax-M3": { input: 100, output: 10, cachedInput: 40, costUsd: 0.5, turns: 3 },
                  "MiniMax-M3.1-Flash": { input: 50, output: 5, costUsd: null, turns: 2 },
                },
              },
            },
          } as never,
        ],
      },
    ]);
    const store = new Store(() => ({ instanceId: "claude", model: "claude-sonnet-5-5" }));
    const reply = store.appendMessage("thread-b", {
      role: "bot",
      kind: "text",
      text: "done",
      modelSelection: { instanceId: "minimax", model: "MiniMax-M3" },
    });
    store.reconcileModelLineage({
      contextFor: (id) =>
        id === "minimax"
          ? { driverKind: "minimax", offeredIds: ["MiniMax-M3.1-Flash"], customIds: [], authoritative: true }
          : lineageContextFor(instance(id)),
      nameFor: (id, model) => modelNameFor(instance(id)?.models, model),
    });

    const task = store.tasks("b")[0]!;
    // The retired row merged into its successor: totals add, and the
    // successor's null cost does not zero the folded row's real cost.
    expect(task.usageByInstance!.minimax!.byModel).toEqual({
      "MiniMax-M3.1-Flash": { input: 150, output: 15, cachedInput: 40, costUsd: 0.5, turns: 5 },
    });
    expect(store.bot("b")!.roomUsageByInstance!.dsh!.byModel).toEqual({
      "MiniMax-M3.1-Flash": { input: 7, output: 0, costUsd: null, turns: 1 },
    });
    // Message rows are history, not stats: the reply keeps the slug that ran.
    expect(store.messagesFor("thread-b").find((m) => m.id === reply.id)!.modelSelection).toEqual({
      instanceId: "minimax",
      model: "MiniMax-M3",
    });
  });

  it("keeps a retired-spelling stats row an instance's own custom catalog still offers", () => {
    seedBots([
      {
        id: "b",
        modelSelection: { instanceId: "claude", model: "claude-sonnet-5-5" },
        tasks: [
          // SAFETY: the seed task carries only the fields this test reads;
          // the Store supplies the rest of TaskRecord on load, the same
          // reliance as the sibling seeds in this suite.
          {
            threadId: "thread-b",
            title: "Main",
            createdAt: 1,
            resumeCursors: {},
            usageByInstance: {
              dshCustom: {
                input: 9,
                output: 1,
                costUsd: null,
                turns: 2,
                engineId: "dshAgent",
                byModel: { "MiniMax-M3": { input: 9, output: 1, costUsd: null, turns: 2 } },
              },
            },
          } as never,
        ],
      },
    ]);
    const store = new Store(() => ({ instanceId: "claude", model: "claude-sonnet-5-5" }));
    store.reconcileModelLineage({
      contextFor: (id) =>
        id === "dshCustom"
          ? { driverKind: "dshAgent", offeredIds: ["MiniMax-M3"], customIds: ["MiniMax-M3"], authoritative: true }
          : lineageContextFor(instance(id)),
      nameFor: (id, model) => modelNameFor(instance(id)?.models, model),
    });
    // The custom row is the operator's own model on that instance: its
    // stats row stays under its own spelling, like its selection does.
    expect(store.tasks("b")[0]!.usageByInstance!.dshCustom!.byModel).toEqual({
      "MiniMax-M3": { input: 9, output: 1, costUsd: null, turns: 2 },
    });
  });

  it("drops a fallback the move made identical to the primary but keeps a placeholder", () => {
    seedBots([
      {
        id: "b",
        modelSelection: {
          instanceId: "claude",
          model: "claude-sonnet-5-6",
          fallbacks: [
            { instanceId: "claude", model: "claude-sonnet-5" },
            { instanceId: "claude", model: "claude-sonnet-5-6" },
          ],
        },
      },
    ]);
    const store = new Store(() => ({ instanceId: "claude", model: "claude-sonnet-5-6" }));
    reconcile(store);
    expect(store.bot("b")!.modelSelection.fallbacks).toEqual([{ instanceId: "claude", model: "claude-sonnet-5-6" }]);
    expect(notices(store, store.bot("b")!)[0]!.tool!.name).toBe(
      "Model update: fallback 1 Claude Sonnet 5 removed (now the same as the primary)",
    );
  });

  it("applies defaultPrimaryDirective once to move bots onto Muse Code Spark 1.3 Contributor", () => {
    seedBots([
      {
        id: "alpha",
        modelSelection: {
          instanceId: "codex",
          model: "gpt-5.6-luna",
          effort: "max",
          fallbacks: [
            { instanceId: "muse", model: "muse-spark-1.3-contributor" },
            { instanceId: "claude", model: "claude-sonnet-5-6" },
          ],
        },
        resumeCursors: { codex: "thread-old", claude: "keep" },
        tasks: [{ threadId: "thread-alpha", title: "Main", createdAt: 1_000, resumeCursors: { codex: "thread-old", claude: "keep" } }],
      },
      {
        id: "beta",
        modelSelection: { instanceId: "claude", model: "claude-opus-5-6", effort: "high" },
        busy: true,
        activeModelSelection: { instanceId: "claude", model: "claude-opus-5-6", effort: "high" },
      },
    ]);
    const store = new Store(() => ({ instanceId: "muse", model: "muse-spark-1.3-contributor" }));
    store.patchBot("beta", { busy: true });
    const results = reconcile(store, true, true);
    expect(results.map((r) => r.botId)).toEqual(["alpha", "beta"]);

    // Alpha moved off Codex: incompatible effort dropped, duplicate fallback removed, stale Codex cursor cleared.
    expect(store.bot("alpha")!.modelSelection).toEqual({
      instanceId: "muse",
      model: "muse-spark-1.3-contributor",
      fallbacks: [{ instanceId: "claude", model: "claude-sonnet-5-6", latest: "sonnet" }],
    });
    expect(store.bot("alpha")!.activeModelSelection).toEqual({
      instanceId: "muse",
      model: "muse-spark-1.3-contributor",
      fallbacks: [{ instanceId: "claude", model: "claude-sonnet-5-6", latest: "sonnet" }],
    });
    expect(store.bot("alpha")!.resumeCursors).toEqual({ claude: "keep" });
    expect(store.bot("alpha")!.tasks![0]!.resumeCursors).toEqual({ claude: "keep" });

    // Beta kept compatible effort "high" and preserved its in-flight activeModelSelection while busy.
    expect(store.bot("beta")!.modelSelection).toEqual({
      instanceId: "muse",
      model: "muse-spark-1.3-contributor",
      effort: "high",
    });
    expect(store.bot("beta")!.activeModelSelection).toEqual({
      instanceId: "claude",
      model: "claude-opus-5-6",
      effort: "high",
    });

    const marker = ModelLineageMarkerSchema.parse(JSON.parse(readFileSync(join(DATA_DIR, "model-lineage.json"), "utf8")));
    expect(marker.applied).toContain(OWNER_DIRECTED_DEFAULT_PRIMARY.id);

    // Manual override after the one-time migration must stick on later boots.
    store.patchBot("alpha", { modelSelection: { instanceId: "claude", model: "claude-opus-5-6" } });
    expect(reconcile(store, true, true)).toEqual([]);
    expect(store.bot("alpha")!.modelSelection).toEqual({ instanceId: "claude", model: "claude-opus-5-6" });
  });

  it("leaves a working bot for its next dispatch when asked to skip busy bots", () => {
    seedBots([{ id: "b", modelSelection: { instanceId: "grok", model: "grok-4.6" } }]);
    const store = new Store(() => ({ instanceId: "claude", model: "claude-sonnet-5-5" }));
    store.patchBot("b", { busy: true });
    expect(store.reconcileModelLineage({
      contextFor: (id) => lineageContextFor(instance(id)),
      nameFor: (id, model) => modelNameFor(instance(id)?.models, model),
      skipBusy: true,
    })).toEqual([]);
    expect(store.bot("b")!.modelSelection.model).toBe("grok-4.6");
  });

  it("never writes the marker for an unreadable roster", () => {
    mkdirSync(DATA_DIR, { recursive: true });
    writeFileSync(join(DATA_DIR, "bots.json"), "{not json");
    const store = new Store(() => ({ instanceId: "claude", model: "claude-sonnet-5-5" }));
    reconcile(store, true);
    expect(existsSync(join(DATA_DIR, "model-lineage.json"))).toBe(false);
  });
});

describe("Store load: one flat fallback chain", () => {
  it("drops a fallback's own fallbacks once, with a log line, and leaves a flat chain alone", () => {
    const log = vi.mocked(console.log);
    seedBots([
      {
        id: "nested",
        modelSelection: {
          instanceId: "claude",
          model: "claude-sonnet-5-5",
          fallbacks: [
            {
              instanceId: "codex",
              model: "gpt-5.6-luna",
              latest: "luna",
              fallbacks: [{ instanceId: "claude", model: "claude-opus-5-5", fallbacks: [{ instanceId: "grok", model: "grok-4.7" }] }],
            },
            { instanceId: "grok", model: "grok-4.7" },
          ],
        },
        tasks: [
          {
            threadId: "thread-nested",
            title: "Main",
            createdAt: 1_000,
            resumeCursors: {},
            modelSelection: {
              instanceId: "codex",
              model: "gpt-5.6-luna",
              fallbacks: [{ instanceId: "claude", model: "claude-sonnet-5-5", fallbacks: [{ instanceId: "grok", model: "grok-4.7" }] }],
            },
          },
        ],
      },
      { id: "flat", modelSelection: { instanceId: "claude", model: "claude-sonnet-5-5", fallbacks: [{ instanceId: "grok", model: "grok-4.7" }] } },
    ]);
    const store = new Store(() => ({ instanceId: "claude", model: "claude-sonnet-5-5" }));
    expect(store.bot("nested")!.modelSelection).toEqual({
      instanceId: "claude",
      model: "claude-sonnet-5-5",
      fallbacks: [
        { instanceId: "codex", model: "gpt-5.6-luna", latest: "luna" },
        { instanceId: "grok", model: "grok-4.7" },
      ],
    });
    expect(store.bot("nested")!.tasks![0]!.modelSelection).toEqual({
      instanceId: "codex",
      model: "gpt-5.6-luna",
      fallbacks: [{ instanceId: "claude", model: "claude-sonnet-5-5" }],
    });
    expect(store.bot("flat")!.modelSelection).toEqual({
      instanceId: "claude",
      model: "claude-sonnet-5-5",
      fallbacks: [{ instanceId: "grok", model: "grok-4.7" }],
    });
    const lines = log.mock.calls.map((call) => String(call[0])).filter((line) => line.includes("nested fallback"));
    expect(lines).toEqual([
      "store: nested (nested) modelSelection dropped 2 nested fallback entries that never ran",
      "store: nested (nested) task thread-nested modelSelection dropped 1 nested fallback entry that never ran",
    ]);
  });

  it("preserves custom catalog rows matching retired spellings across load and reconcileModelLineage", () => {
    seedBots([
      {
        id: "custom-bot",
        modelSelection: {
          instanceId: "dshCustom",
          model: "MiniMax-M3",
          fallbacks: [{ instanceId: "minimax", model: "MiniMax-M3" }],
        },
        tasks: [
          {
            threadId: "thread-custom",
            title: "Main",
            createdAt: 1_000,
            resumeCursors: {},
            modelSelection: { instanceId: "dshCustom", model: "MiniMax-M3" },
          },
        ],
      },
    ]);
    const store = new Store(() => ({ instanceId: "claude", model: "claude-sonnet-5-5" }));
    // Load alone does not rename before instance catalogs load.
    expect(store.bot("custom-bot")!.modelSelection).toEqual({
      instanceId: "dshCustom",
      model: "MiniMax-M3",
      fallbacks: [{ instanceId: "minimax", model: "MiniMax-M3" }],
    });
    store.reconcileModelLineage({
      contextFor: (instanceId: string) => {
        if (instanceId === "dshCustom") {
          return {
            driverKind: "dshAgent",
            offeredIds: ["MiniMax-M3"],
            customIds: ["MiniMax-M3"],
            authoritative: true,
          };
        }
        if (instanceId === "minimax") {
          return {
            driverKind: "minimax",
            offeredIds: ["MiniMax-M3.1-Flash"],
            customIds: [],
            authoritative: true,
          };
        }
        return undefined;
      },
      nameFor: (_instanceId: string, model: string) => model,
    });
    expect(store.bot("custom-bot")!.modelSelection).toEqual({
      instanceId: "dshCustom",
      model: "MiniMax-M3",
      fallbacks: [{ instanceId: "minimax", model: "MiniMax-M3.1-Flash" }],
    });
    expect(store.bot("custom-bot")!.tasks![0]!.modelSelection).toEqual({
      instanceId: "dshCustom",
      model: "MiniMax-M3",
    });
  });

  it("leaves retired-spelling ids untouched while an engine is shadowed (catalogPending)", () => {
    seedBots([
      {
        id: "shadow-custom-bot",
        modelSelection: {
          instanceId: "dshShadow",
          model: "MiniMax-M3",
        },
      },
    ]);
    const store = new Store(() => ({ instanceId: "claude", model: "claude-sonnet-5-5" }));
    store.reconcileModelLineage({
      contextFor: (instanceId: string) =>
        instanceId === "dshShadow"
          ? {
              driverKind: "dshAgent",
              offeredIds: [],
              authoritative: false,
              catalogPending: true,
            }
          : undefined,
      nameFor: (_instanceId: string, model: string) => model,
    });
    expect(store.bot("shadow-custom-bot")!.modelSelection).toEqual({
      instanceId: "dshShadow",
      model: "MiniMax-M3",
    });
  });
});
