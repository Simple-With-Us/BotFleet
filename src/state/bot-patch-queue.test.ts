import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";

import { DEFAULT_HYBRID_EXCHANGES } from "../../shared/bot-profile";
import { buildExtractiveHistoryNote } from "../../server/drivers/acp/prompt-budget";
import { compactionCoverageFor, resolveBotCompactionSettings, sliceTailExchanges } from "../../server/turn-context";
import { applyBotPatch, createBotPatchQueue, mergeBotPatches, type BotUpdatePatch } from "./bot-patch-queue";
import { CompactionActionGate } from "./compaction-actions";
import type { Bot, BotAnnouncement } from "./store";

const bot = (overrides: Partial<Bot> = {}): Bot => ({
  id: "bot-1",
  threadId: "thread-1",
  name: "Maus",
  title: "Helper",
  description: "",
  notifications: true,
  color: "green",
  unread: false,
  modelSelection: { instanceId: "fixture", model: "default" },
  messages: [],
  ...overrides,
});

interface DeferredBot {
  promise: Promise<BotAnnouncement>;
  resolve: (value: BotAnnouncement) => void;
  reject: (error: Error) => void;
}

const deferredBot = (): DeferredBot => {
  let resolve!: DeferredBot["resolve"];
  let reject!: DeferredBot["reject"];
  const promise = new Promise<BotAnnouncement>((onResolve, onReject) => {
    resolve = onResolve;
    reject = onReject;
  });
  return { promise, resolve, reject };
};

describe("bot patch queue", () => {
  beforeEach(() => vi.useFakeTimers());
  afterEach(() => vi.useRealTimers());

  it("coalesces upload then remove so an older avatar can never resurrect", async () => {
    const sent: BotUpdatePatch[] = [];
    const authoritative = vi.fn();
    const queue = createBotPatchQueue({
      send: async (_botId, patch) => {
        sent.push(patch);
        return applyBotPatch(bot(), patch);
      },
      reconcile: async () => bot(),
      onAuthoritative: authoritative,
      onError: vi.fn(),
    });

    queue.enqueue(
      "bot-1",
      { avatarUrl: "/api/attachments/avatar.webp", avatarCrop: "circle" },
      bot(),
    );
    await vi.advanceTimersByTimeAsync(200);
    queue.enqueue("bot-1", { avatarUrl: null, avatarCrop: "mascot" }, bot());
    await vi.advanceTimersByTimeAsync(399);
    expect(sent).toHaveLength(0);
    await vi.advanceTimersByTimeAsync(1);

    expect(sent).toEqual([{ avatarUrl: null, avatarCrop: "mascot" }]);
    expect(authoritative).toHaveBeenLastCalledWith(
      expect.objectContaining({ avatarUrl: null, avatarCrop: "mascot" }),
      {},
    );
  });

  it("serializes in-flight profile edits and overlays only the later values", async () => {
    const first = deferredBot();
    const second = deferredBot();
    const sent: BotUpdatePatch[] = [];
    const authoritative = vi.fn();
    const queue = createBotPatchQueue({
      send: (_botId, patch) => {
        sent.push(patch);
        return sent.length === 1 ? first.promise : second.promise;
      },
      reconcile: async () => bot(),
      onAuthoritative: authoritative,
      onError: vi.fn(),
    });

    queue.enqueue("bot-1", { name: "First" }, bot());
    await vi.advanceTimersByTimeAsync(400);
    queue.enqueue(
      "bot-1",
      {
        name: "Second",
        title: "Updated title",
        description: "Updated description",
        notifications: false,
        voice: "voice-2",
        speakReplies: true,
      },
      bot(),
    );
    await vi.advanceTimersByTimeAsync(400);
    expect(sent).toEqual([{ name: "First" }]);

    first.resolve(bot({ name: "First" }));
    await vi.runAllTicks();
    await Promise.resolve();
    expect(authoritative).toHaveBeenLastCalledWith(
      expect.objectContaining({ name: "First" }),
      expect.objectContaining({ name: "Second", voice: "voice-2", speakReplies: true }),
    );
    expect(sent[1]).toMatchObject({
      name: "Second",
      title: "Updated title",
      description: "Updated description",
      notifications: false,
      voice: "voice-2",
      speakReplies: true,
    });

    second.resolve(bot({ name: "Second", voice: "voice-2", speakReplies: true }));
    await vi.runAllTicks();
    await queue.flush("bot-1");
    expect(authoritative).toHaveBeenLastCalledWith(
      expect.objectContaining({ name: "Second", voice: "voice-2", speakReplies: true }),
      {},
    );
  });

  it("reconciles a rejected optimistic profile value to the server bot", async () => {
    const authoritative = vi.fn();
    const onError = vi.fn();
    const serverBot = bot({ name: "Server name" });
    const queue = createBotPatchQueue({
      send: async () => {
        throw new Error("name must be at most 100 characters");
      },
      reconcile: async () => serverBot,
      onAuthoritative: authoritative,
      onError,
    });

    queue.enqueue("bot-1", { name: "x".repeat(101) }, bot());
    await vi.advanceTimersByTimeAsync(400);

    expect(authoritative).toHaveBeenCalledWith(serverBot, {});
    expect(onError).toHaveBeenCalledWith(
      expect.objectContaining({ message: "name must be at most 100 characters" }),
    );
  });

  it("does not restore a bot whose queued mutation was cancelled for deletion", async () => {
    const request = deferredBot();
    const authoritative = vi.fn();
    const queue = createBotPatchQueue({
      send: async () => request.promise,
      reconcile: async () => null,
      onAuthoritative: authoritative,
      onError: vi.fn(),
    });

    queue.enqueue("bot-1", { name: "Pending" }, bot());
    await vi.advanceTimersByTimeAsync(400);
    queue.cancel("bot-1");
    request.resolve(bot({ name: "Pending" }));
    await vi.runAllTicks();
    await Promise.resolve();

    expect(authoritative).not.toHaveBeenCalled();
    expect(queue.overlayFor("bot-1")).toEqual({});
  });

  it("does not restore a bot cancelled while a failed mutation is reconciling", async () => {
    const reconciliation = deferredBot();
    const authoritative = vi.fn();
    const onError = vi.fn();
    const reconcile = vi.fn(async () => reconciliation.promise);
    const queue = createBotPatchQueue({
      send: async () => {
        throw new Error("patch failed");
      },
      reconcile,
      onAuthoritative: authoritative,
      onError,
    });

    queue.enqueue("bot-1", { name: "Pending" }, bot());
    await vi.advanceTimersByTimeAsync(400);
    expect(reconcile).toHaveBeenCalledOnce();

    queue.cancel("bot-1");
    reconciliation.resolve(bot({ name: "Server name" }));
    await vi.runAllTicks();
    await Promise.resolve();

    expect(authoritative).not.toHaveBeenCalled();
    expect(onError).not.toHaveBeenCalled();
    expect(queue.overlayFor("bot-1")).toEqual({});
  });

  it("carries acknowledgeLocalAuto to the wire but never into a state overlay", async () => {
    // The consent flag is the server's proof the local-auto warning dialog was
    // shown (server/index.ts gate). Coalesced with other edits it must still
    // reach the HTTP body — and must never fold back into renderer bot state.
    const sent: BotUpdatePatch[] = [];
    const overlays: BotUpdatePatch[] = [];
    const queue = createBotPatchQueue({
      send: async (_botId, patch) => {
        sent.push(patch);
        return bot();
      },
      reconcile: async () => bot(),
      onAuthoritative: (_bot, overlay) => overlays.push(overlay),
      onError: vi.fn(),
    });

    queue.enqueue("bot-1", { computers: ["local"], acknowledgeLocalAuto: true }, bot());
    queue.enqueue("bot-1", { title: "Ops" }, bot());
    expect(queue.overlayFor("bot-1")).toEqual({ computers: ["local"], title: "Ops" });
    await vi.advanceTimersByTimeAsync(400);
    await queue.flush("bot-1");

    expect(sent).toEqual([{ computers: ["local"], acknowledgeLocalAuto: true, title: "Ops" }]);
    for (const overlay of overlays) expect(overlay).not.toHaveProperty("acknowledgeLocalAuto");
  });

  it("revive undoes a dispose, so StrictMode's dev probe cannot kill saving", async () => {
    // StrictMode mounts, runs the cleanup once against the same memoized
    // queue, and mounts again. dispose → revive must leave a working queue.
    const sent: BotUpdatePatch[] = [];
    const queue = createBotPatchQueue({
      send: async (_botId, patch) => {
        sent.push(patch);
        return bot();
      },
      reconcile: async () => bot(),
      onAuthoritative: vi.fn(),
      onError: vi.fn(),
    });

    queue.dispose();
    queue.revive();
    queue.enqueue("bot-1", { title: "still saves" }, bot());
    await vi.advanceTimersByTimeAsync(400);
    await queue.flush("bot-1");
    expect(sent).toEqual([{ title: "still saves" }]);
  });

  it("sends a Mac voice and an iPhone voice made inside one debounce window together", async () => {
    const sent: BotUpdatePatch[] = [];
    const authoritative = vi.fn();
    const queue = createBotPatchQueue({
      send: async (_botId, patch) => {
        sent.push(patch);
        return applyBotPatch(bot({ voices: { iphone: "stored-iphone" } }), patch);
      },
      reconcile: async () => bot(),
      onAuthoritative: authoritative,
      onError: vi.fn(),
    });

    queue.enqueue("bot-1", { voices: { mac: "personal:mac-voice" } }, bot());
    await vi.advanceTimersByTimeAsync(100);
    queue.enqueue("bot-1", { voices: { iphone: "minimax-warm" } }, bot());
    // Pending edits overlay per device, not as one replaced object.
    expect(queue.overlayFor("bot-1")).toEqual({ voices: { mac: "personal:mac-voice", iphone: "minimax-warm" } });
    await vi.advanceTimersByTimeAsync(400);

    expect(sent).toEqual([{ voices: { mac: "personal:mac-voice", iphone: "minimax-warm" } }]);
    expect(authoritative).toHaveBeenLastCalledWith(
      expect.objectContaining({ voices: { mac: "personal:mac-voice", iphone: "minimax-warm" } }),
      {},
    );
  });
});

describe("per-device voice patches", () => {
  it("keeps the device a patch does not name", () => {
    const stored = bot({ voices: { mac: "personal:mac-voice", iphone: "minimax-warm" } });
    expect(applyBotPatch(stored, { voices: { iphone: "minimax-cool" } }).voices).toEqual({
      mac: "personal:mac-voice",
      iphone: "minimax-cool",
    });
  });

  it("clears one device with null and drops the field when none is left", () => {
    const stored = bot({ voices: { mac: "personal:mac-voice" } });
    expect(applyBotPatch(stored, { voices: { mac: null } }).voices).toBeNull();
    expect(applyBotPatch(bot({ voices: null }), { voices: { iphone: "minimax-warm" } }).voices).toEqual({ iphone: "minimax-warm" });
  });

  it("leaves voices alone when the patch does not carry them, and strips the consent flag", () => {
    const stored = bot({ voices: { mac: "personal:mac-voice" } });
    const next = applyBotPatch(stored, { name: "Renamed", acknowledgeLocalAuto: true });
    expect(next.voices).toEqual({ mac: "personal:mac-voice" });
    expect(next.name).toBe("Renamed");
    expect(next).not.toHaveProperty("acknowledgeLocalAuto");
  });

  it("coalesces voices per device and every other field last-write-wins", () => {
    expect(
      mergeBotPatches({ voices: { mac: "a" }, voice: "shared-1" }, { voices: { mac: null, iphone: "b" }, voice: "shared-2" }),
    ).toEqual({ voices: { mac: null, iphone: "b" }, voice: "shared-2" });
  });
});

describe("Compact Now waits for the settings save (Codex seq 684)", () => {
  it("flushes the queued patch before posting, so compaction uses the new settings", async () => {
    // The server's stored bot: Hybrid (8) until the PATCH lands.
    const serverBot = bot({ contextPolicy: "hybrid", contextBudgetKind: "exchanges", contextBudgetValue: 8 });
    const order: string[] = [];
    const queue = createBotPatchQueue({
      send: async (_botId, patch) => {
        order.push("PATCH");
        Object.assign(serverBot, applyBotPatch(serverBot, patch));
        // The real PATCH route answers with the bot it persisted.
        return bot({
          contextPolicy: serverBot.contextPolicy,
          contextBudgetKind: serverBot.contextBudgetKind,
          contextBudgetValue: serverBot.contextBudgetValue,
        });
      },
      reconcile: async () => bot(),
      onAuthoritative: vi.fn(),
      onError: vi.fn(),
    });

    const messages = Array.from({ length: 10 }, (_, i) => {
      const n = String(i + 1).padStart(2, "0");
      return [
        { id: `u${n}`, role: "user" as const, kind: "text" as const, text: `question ${n}` },
        { id: `a${n}`, role: "assistant" as const, kind: "text" as const, text: `answer ${n}` },
      ];
    }).flat();

    // The compact endpoint's write, composed from the same pieces
    // applyBotCompaction uses, against the server's stored settings.
    const endpointCompactNow = () => {
      const { contextPolicy, keepExchanges } = resolveBotCompactionSettings({
        contextPolicy: serverBot.contextPolicy ?? undefined,
        contextBudgetKind: serverBot.contextBudgetKind ?? undefined,
        contextBudgetValue: serverBot.contextBudgetValue ?? undefined,
        maxHistoryTurns: serverBot.maxHistoryTurns ?? undefined,
      });
      const keep = keepExchanges ?? DEFAULT_HYBRID_EXCHANGES;
      const transcript = messages.map((m) => ({ role: m.role, text: m.text }));
      const { dropped } = sliceTailExchanges(transcript, keep);
      if (dropped.length === 0) return undefined;
      const coverage = compactionCoverageFor(
        messages.slice(0, dropped.length).map((m) => ({ id: m.id, text: m.text })),
      );
      return {
        method: contextPolicy,
        coveredMessages: dropped.length,
        coveredMessageIds: coverage.coveredMessageIds,
        note:
          contextPolicy === "cutoff"
            ? undefined
            : buildExtractiveHistoryNote(
                dropped.map((m) => m.text),
                dropped.length,
              ),
      };
    };

    // The panel's Compact Now handler: confirm the bot's queued
    // patches persisted, then post. The settings save for Minimal
    // (1) — cutoff, one exchange — is enqueued in the same tick,
    // still inside its debounce window when the click lands.
    const selected = { contextPolicy: "cutoff", contextBudgetKind: "exchanges", contextBudgetValue: 1 } as const;
    const onCompactNow = async () => {
      const saved = await queue.flushConfirmed("bot-1");
      const persisted =
        saved !== null &&
        (saved.contextPolicy ?? undefined) === selected.contextPolicy &&
        (saved.contextBudgetKind ?? undefined) === selected.contextBudgetKind &&
        (saved.contextBudgetValue ?? undefined) === selected.contextBudgetValue;
      if (!persisted) return undefined;
      order.push("POST /compact");
      return endpointCompactNow();
    };
    queue.enqueue(
      "bot-1",
      { contextPolicy: "cutoff", contextBudgetKind: "exchanges", contextBudgetValue: 1 },
      bot(),
    );
    const compacted = await onCompactNow();

    expect(order).toEqual(["PATCH", "POST /compact"]);
    expect(compacted?.method).toBe("cutoff");
    expect(compacted?.coveredMessages).toBe(18);
  });
});

describe("Compact Now is gated on the settings having persisted (Codex seq 685)", () => {
  const messages = Array.from({ length: 10 }, (_, i) => {
    const n = String(i + 1).padStart(2, "0");
    return [
      { id: `u${n}`, role: "user" as const, kind: "text" as const, text: `question ${n}` },
      { id: `a${n}`, role: "assistant" as const, kind: "text" as const, text: `answer ${n}` },
    ];
  }).flat();

  const selected = { contextPolicy: "cutoff", contextBudgetKind: "exchanges", contextBudgetValue: 1 } as const;
  const settingsOf = (b: Bot) => ({
    contextPolicy: b.contextPolicy ?? undefined,
    contextBudgetKind: b.contextBudgetKind ?? undefined,
    contextBudgetValue: b.contextBudgetValue ?? undefined,
  });

  // The compact endpoint's write, composed from the same pieces
  // applyBotCompaction uses, against the server's stored settings.
  const endpointCompactNow = (serverBot: Bot) => {
    const { contextPolicy, keepExchanges } = resolveBotCompactionSettings({
      contextPolicy: serverBot.contextPolicy ?? undefined,
      contextBudgetKind: serverBot.contextBudgetKind ?? undefined,
      contextBudgetValue: serverBot.contextBudgetValue ?? undefined,
    });
    const keep = keepExchanges ?? DEFAULT_HYBRID_EXCHANGES;
    const { dropped } = sliceTailExchanges(
      messages.map((m) => ({ role: m.role, text: m.text })),
      keep,
    );
    if (dropped.length === 0) return undefined;
    const coverage = compactionCoverageFor(
      messages.slice(0, dropped.length).map((m) => ({ id: m.id, text: m.text })),
    );
    return {
      method: contextPolicy,
      coveredMessages: dropped.length,
      coveredMessageIds: coverage.coveredMessageIds,
      note:
        contextPolicy === "cutoff"
          ? undefined
          : buildExtractiveHistoryNote(
              dropped.map((m) => m.text),
              dropped.length,
            ),
    };
  };

  it("a rejected save blocks the compact POST; a later successful save compacts under the new settings", async () => {
    // The server's stored bot: Hybrid (8). While `failSave` holds, the
    // PATCH is rejected and the server keeps Hybrid (8).
    const serverBot = bot({ contextPolicy: "hybrid", contextBudgetKind: "exchanges", contextBudgetValue: 8 });
    let failSave = true;
    const order: string[] = [];
    const errors: Error[] = [];
    const queue = createBotPatchQueue({
      send: async (_botId, patch) => {
        order.push("PATCH");
        if (failSave) throw new Error("save rejected");
        Object.assign(serverBot, applyBotPatch(serverBot, patch));
        return bot(settingsOf(serverBot));
      },
      reconcile: async () => {
        order.push("RECONCILE");
        return bot(settingsOf(serverBot));
      },
      onAuthoritative: vi.fn(),
      onError: (error) => {
        errors.push(error);
        order.push("onError");
      },
    });

    // The panel's handler, composed as SettingsPanel composes it:
    // confirm the save, compare against the selected settings, and
    // only then post.
    const onCompactNow = async () => {
      const saved = await queue.flushConfirmed("bot-1");
      const persisted =
        saved !== null &&
        (saved.contextPolicy ?? undefined) === selected.contextPolicy &&
        (saved.contextBudgetKind ?? undefined) === selected.contextBudgetKind &&
        (saved.contextBudgetValue ?? undefined) === selected.contextBudgetValue;
      if (!persisted) return undefined;
      order.push("POST /compact");
      return endpointCompactNow(serverBot);
    };

    queue.enqueue("bot-1", { ...selected }, bot());
    const rejected = await onCompactNow();

    // PATCH → reconcile → onError, and NO post: nothing was compacted
    // under settings the server never accepted. (Under the pre-fix
    // flush-only gate this same sequence posted and persisted a Hybrid
    // summary covering 4 messages.)
    expect(errors).toHaveLength(1);
    expect(order).toEqual(["PATCH", "RECONCILE", "onError"]);
    expect(rejected).toBeUndefined();
    expect(serverBot.contextPolicy).toBe("hybrid");

    // The user re-selects Minimal (1) and this save lands: the POST
    // proceeds and the server compacts under Cutoff, covering 18.
    failSave = false;
    queue.enqueue("bot-1", { ...selected }, bot(settingsOf(serverBot)));
    const saved = await onCompactNow();
    expect(order).toEqual(["PATCH", "RECONCILE", "onError", "PATCH", "POST /compact"]);
    expect(saved?.method).toBe("cutoff");
    expect(saved?.coveredMessages).toBe(18);
  });

  it("a lost PATCH response that still committed lets the POST proceed on the reconciled values", async () => {
    // The server commits the save but the response is lost, so the
    // queue sees a rejection; reconciliation reads back the committed
    // (new) values, which is exactly the confirmation the gate needs.
    const serverBot = bot({ contextPolicy: "hybrid", contextBudgetKind: "exchanges", contextBudgetValue: 8 });
    const order: string[] = [];
    const queue = createBotPatchQueue({
      send: async (_botId, patch) => {
        order.push("PATCH");
        Object.assign(serverBot, applyBotPatch(serverBot, patch));
        throw new Error("response lost");
      },
      reconcile: async () => bot(settingsOf(serverBot)),
      onAuthoritative: vi.fn(),
      onError: vi.fn(),
    });

    queue.enqueue("bot-1", { ...selected }, bot());
    const saved = await queue.flushConfirmed("bot-1");
    expect(saved?.contextPolicy).toBe("cutoff");
    expect(saved?.contextBudgetValue).toBe(1);

    const persisted =
      saved !== null &&
      (saved.contextPolicy ?? undefined) === selected.contextPolicy &&
      (saved.contextBudgetKind ?? undefined) === selected.contextBudgetKind &&
      (saved.contextBudgetValue ?? undefined) === selected.contextBudgetValue;
    expect(persisted).toBe(true);
    order.push("POST /compact");
    const compacted = endpointCompactNow(serverBot);
    expect(order).toEqual(["PATCH", "POST /compact"]);
    expect(compacted?.method).toBe("cutoff");
    expect(compacted?.coveredMessages).toBe(18);
  });
});

describe("Compact Now confirmation and the Revert race (Codex seq 686)", () => {
  const selected = { contextPolicy: "cutoff", contextBudgetKind: "exchanges", contextBudgetValue: 1 } as const;
  const settingsOf = (b: Bot) => ({
    contextPolicy: b.contextPolicy ?? undefined,
    contextBudgetKind: b.contextBudgetKind ?? undefined,
    contextBudgetValue: b.contextBudgetValue ?? undefined,
  });

  const messages = Array.from({ length: 10 }, (_, i) => {
    const n = String(i + 1).padStart(2, "0");
    return [
      { id: `u${n}`, role: "user" as const, kind: "text" as const, text: `question ${n}` },
      { id: `a${n}`, role: "assistant" as const, kind: "text" as const, text: `answer ${n}` },
    ];
  }).flat();

  // The compact endpoint's write, composed from applyBotCompaction's
  // pieces against the server's stored settings (as in the seq 685
  // suite).
  const endpointCompactNow = (serverBot: Bot) => {
    const { contextPolicy, keepExchanges } = resolveBotCompactionSettings({
      contextPolicy: serverBot.contextPolicy ?? undefined,
      contextBudgetKind: serverBot.contextBudgetKind ?? undefined,
      contextBudgetValue: serverBot.contextBudgetValue ?? undefined,
    });
    const keep = keepExchanges ?? DEFAULT_HYBRID_EXCHANGES;
    const { dropped } = sliceTailExchanges(
      messages.map((m) => ({ role: m.role, text: m.text })),
      keep,
    );
    if (dropped.length === 0) return undefined;
    const coverage = compactionCoverageFor(messages.slice(0, dropped.length).map((m) => ({ id: m.id, text: m.text })));
    return {
      method: contextPolicy,
      coveredMessages: dropped.length,
      coveredMessageIds: coverage.coveredMessageIds,
      note:
        contextPolicy === "cutoff"
          ? undefined
          : buildExtractiveHistoryNote(
              dropped.map((m) => m.text),
              dropped.length,
            ),
    };
  };

  it("an idle queue confirms against the server's current bot, not its cache, so a remote save unblocks Compact Now", async () => {
    // The server's stored bot: Hybrid (8) until a remote save replaces it.
    let serverBot = bot({ contextPolicy: "hybrid", contextBudgetKind: "exchanges", contextBudgetValue: 8 });
    const order: string[] = [];
    let reconcileReads = 0;
    const queue = createBotPatchQueue({
      send: async (_botId, patch) => {
        order.push("PATCH");
        serverBot = applyBotPatch(serverBot, patch);
        return bot(settingsOf(serverBot));
      },
      reconcile: async () => {
        reconcileReads++;
        return bot(settingsOf(serverBot));
      },
      onAuthoritative: vi.fn(),
      onError: vi.fn(),
    });

    // A local Hybrid save drains through the queue; its cache holds Hybrid.
    queue.enqueue("bot-1", { contextPolicy: "hybrid", contextBudgetKind: "exchanges", contextBudgetValue: 8 }, bot());
    await queue.flush("bot-1");
    expect(order).toEqual(["PATCH"]);

    // A remote save switches the server to Cutoff (1); the broadcast
    // has already updated the panel, so the selected settings ARE the
    // server's current settings.
    serverBot = bot({ ...selected });

    // The panel's Compact Now handler: gate on the queue's
    // confirmation, then post.
    const onCompactNow = async () => {
      const saved = await queue.flushConfirmed("bot-1");
      const persisted =
        saved !== null &&
        (saved.contextPolicy ?? undefined) === selected.contextPolicy &&
        (saved.contextBudgetKind ?? undefined) === selected.contextBudgetKind &&
        (saved.contextBudgetValue ?? undefined) === selected.contextBudgetValue;
      if (!persisted) return undefined;
      order.push("POST /compact");
      return endpointCompactNow(serverBot);
    };

    const compacted = await onCompactNow();
    // The idle confirmation read the server's current bot (Cutoff),
    // not the queue's cached Hybrid: the POST went out, and the
    // compact ran under the remote-saved settings.
    expect(reconcileReads).toBeGreaterThan(0);
    expect(order).toEqual(["PATCH", "POST /compact"]);
    expect(compacted?.method).toBe("cutoff");
    expect(compacted?.coveredMessages).toBe(18);
  });

  it("an idle queue whose current-state read fails still answers from its cache", async () => {
    const serverBot = bot({ contextPolicy: "hybrid", contextBudgetKind: "exchanges", contextBudgetValue: 8 });
    const queue = createBotPatchQueue({
      send: async (_botId, patch) => bot(settingsOf(applyBotPatch(serverBot, patch))),
      reconcile: async () => {
        throw new Error("read unavailable");
      },
      onAuthoritative: vi.fn(),
      onError: vi.fn(),
    });
    queue.enqueue("bot-1", { contextPolicy: "hybrid", contextBudgetKind: "exchanges", contextBudgetValue: 8 }, bot());
    const saved = await queue.flushConfirmed("bot-1");
    expect(saved?.contextPolicy).toBe("hybrid");
    // The lane has drained; a later idle confirmation whose read fails
    // falls back to the last authoritative bot instead of answering
    // nothing.
    const again = await queue.flushConfirmed("bot-1");
    expect(again?.contextPolicy).toBe("hybrid");
    expect(again?.contextBudgetValue).toBe(8);
  });

  it("a Revert clicked while Compact Now waits on its confirmation cancels the compact", async () => {
    // The server's stored bot, with a summary already in effect.
    let serverBot = bot({ contextPolicy: "hybrid", contextBudgetKind: "exchanges", contextBudgetValue: 8 });
    let summary: ReturnType<typeof endpointCompactNow> = endpointCompactNow(serverBot);
    expect(summary?.coveredMessages).toBe(4);

    const order: string[] = [];
    let releasePatch!: () => void;
    const patchGate = new Promise<void>((resolve) => (releasePatch = resolve));
    const queue = createBotPatchQueue({
      delayMs: 0,
      send: async (_botId, patch) => {
        order.push("PATCH");
        await patchGate; // the settings save is slow
        serverBot = applyBotPatch(serverBot, patch);
        return bot(settingsOf(serverBot));
      },
      reconcile: async () => bot(settingsOf(serverBot)),
      onAuthoritative: vi.fn(),
      onError: vi.fn(),
    });

    const gate = new CompactionActionGate();
    // The panel's Compact Now handler, with the gate: begin, confirm,
    // then post only while the token is still the latest action.
    const onCompactNow = async () => {
      const token = gate.beginCompact();
      const saved = await queue.flushConfirmed("bot-1");
      const persisted =
        saved !== null &&
        (saved.contextPolicy ?? undefined) === selected.contextPolicy &&
        (saved.contextBudgetKind ?? undefined) === selected.contextBudgetKind &&
        (saved.contextBudgetValue ?? undefined) === selected.contextBudgetValue;
      if (!persisted) return;
      if (!gate.compactMayPost(token)) return;
      order.push("POST /compact");
      summary = endpointCompactNow(serverBot);
    };
    // The panel's Revert handler: cancel any pending compact, then
    // post the clear at once.
    const onRevert = async () => {
      gate.cancelCompact();
      order.push("POST /compact/clear");
      summary = undefined;
    };

    // The settings edit is queued, Compact Now is clicked (it flushes
    // the PATCH and waits), and Revert is clicked while the save is
    // in flight.
    queue.enqueue("bot-1", { ...selected }, bot());
    const compacting = onCompactNow();
    await vi.waitFor(() => expect(order).toEqual(["PATCH"]));
    await onRevert();
    expect(summary).toBeUndefined();
    releasePatch();
    await compacting;

    // The compact never posted after the clear: no coverage was
    // recreated, and the order is exactly PATCH → Clear.
    expect(order).toEqual(["PATCH", "POST /compact/clear"]);
    expect(summary).toBeUndefined();

    // A Compact Now clicked AFTER the revert is a new action: it
    // confirms (the save has landed) and posts normally.
    await onCompactNow();
    expect(order).toEqual(["PATCH", "POST /compact/clear", "POST /compact"]);
    expect(summary?.coveredMessages).toBe(18);
  });
});
