// The window of the active path a side question reads:  the text rows at or
// before the anchor, and the anchor itself.  The rows are the ones the whole
// path would have given, and the work is bounded by the window.
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";

import type { ModelSelection } from "./contracts.ts";
import { Store } from "./store.ts";

const selection = (): ModelSelection => ({ instanceId: "claude", model: "claude-sonnet-5" });

// The store saves its bots on a timer, and a save that fires after the test's
// home is gone is noise.  Only the timers are faked; the clock stays real.
beforeEach(() => {
  vi.useFakeTimers({ toFake: ["setTimeout", "clearTimeout"] });
});

afterEach(() => {
  vi.useRealTimers();
});

function fixture() {
  const store = new Store(selection);
  const bot = store.createBot();
  const rows = [
    store.appendMessage(bot.threadId, { role: "user", kind: "text", text: "one" }),
    store.appendMessage(bot.threadId, { role: "bot", kind: "text", text: "two" }),
    store.appendMessage(bot.threadId, { role: "bot", kind: "activity", text: "working" }),
    store.appendMessage(bot.threadId, { role: "user", kind: "text", text: "three" }),
    store.appendMessage(bot.threadId, { role: "bot", kind: "text", text: "four" }),
  ];
  return { store, threadId: bot.threadId, rows };
}

describe("activePathWindow", () => {
  it("keeps the last text rows and leaves the rest out", () => {
    const { store, threadId } = fixture();
    const window = store.activePathWindow(threadId, 2);
    expect(window.map((m) => m.text)).toEqual(["three", "four"]);
  });

  it("keeps the anchor and the text rows before it", () => {
    const { store, threadId, rows } = fixture();
    const anchor = rows[1]!.id;
    const window = store.activePathWindow(threadId, 2, anchor);
    expect(window.map((m) => m.text)).toEqual(["one", "two"]);
    expect(window.at(-1)?.id).toBe(anchor);
  });

  it("gives the same text rows the whole path would have given", () => {
    const { store, threadId, rows } = fixture();
    const anchor = rows[1]!.id;
    const whole = store.activePath(threadId).slice(0, store.activePath(threadId).findIndex((m) => m.id === anchor) + 1);
    const fromWhole = whole.filter((m) => m.kind === "text").slice(-2).map((m) => m.text);
    const fromWindow = store.activePathWindow(threadId, 2, anchor).filter((m) => m.kind === "text").map((m) => m.text);
    expect(fromWindow).toEqual(fromWhole);
  });

  it("does not let system or blank rows take the window", () => {
    const store = new Store(selection);
    const bot = store.createBot();
    store.appendMessage(bot.threadId, { role: "user", kind: "text", text: "one" });
    store.appendMessage(bot.threadId, { role: "system", kind: "text", text: "a routine delivered this" });
    store.appendMessage(bot.threadId, { role: "user", kind: "text", text: "   " });
    store.appendMessage(bot.threadId, { role: "bot", kind: "text", text: "two" });
    const window = store.activePathWindow(bot.threadId, 2);
    expect(window.filter((m) => m.kind === "text" && m.role !== "system" && m.text?.trim()).map((m) => m.text))
      .toEqual(["one", "two"]);
  });

  it("gives nothing when the anchor is no longer on the path", () => {
    const { store, threadId } = fixture();
    expect(store.activePathWindow(threadId, 2, "no-such-message")).toEqual([]);
  });
});
