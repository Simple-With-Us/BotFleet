// @vitest-environment happy-dom
// The reading size a person picks for the transcript:  the choices, the
// default, what reaches the document, and that the native Mac app, the
// stylesheet and this module all agree on the same factors.
import { readFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import { afterEach, describe, expect, it, vi } from "vitest";

import {
  CHAT_TEXT_SIZE_IDS,
  CHAT_TEXT_SIZE_KEY,
  CHAT_TEXT_SIZES,
  DEFAULT_CHAT_TEXT_SIZE,
  applyChatTextSize,
  chatTextScale,
  isChatTextSizeId,
  readChatTextSize,
  saveChatTextSize,
  type ChatTextSizeId,
} from "./chat-text-size";

const here = dirname(fileURLToPath(import.meta.url));
const swift = readFileSync(join(here, "../../ios/Sources/CompanionCore/ChatTextSize.swift"), "utf8");
const css = readFileSync(join(here, "../styles.css"), "utf8");

/** The transcript font roles the stylesheet declares, with the size each role
 *  had at Medium, before this setting existed. */
const ROLES: ReadonlyArray<readonly [role: string, base: string]> = [
  ["body", "15px"],
  ["code", "13px"],
  ["inline", "13px"],
  ["file", "12.5px"],
  ["table", "13.5px"],
  ["heading1", "16px"],
  ["heading2", "15.5px"],
  ["heading5", "14px"],
  ["heading6", "13.5px"],
];

/** The transcript's own components, whose reading text takes these roles. */
const TRANSCRIPT_SOURCES = [
  "../components/ChatView.tsx",
  "../components/GroupView.tsx",
  "../components/Composer.tsx",
  "../components/ChatMarkdown.tsx",
].map((path) => readFileSync(join(here, path), "utf8"));

/** The native Mac app's factors, spelled the way Swift spells them. */
const SWIFT_FACTORS: ReadonlyArray<readonly [id: ChatTextSizeId, swiftCase: string, swiftScale: string]> = [
  ["small", "small", "0.9"],
  ["medium", "medium", "1.0"],
  ["large", "large", "1.15"],
  ["extra-large", "extraLarge", "1.3"],
];

const store = new Map<string, string>();

function stubStorage(): void {
  vi.stubGlobal("localStorage", {
    getItem: (key: string) => store.get(key) ?? null,
    setItem: (key: string, value: string) => void store.set(key, value),
    removeItem: (key: string) => void store.delete(key),
    clear: () => store.clear(),
  });
}

afterEach(() => {
  store.clear();
  vi.unstubAllGlobals();
});

describe("chat text size", () => {
  it("offers Small, Medium, Large and Extra Large", () => {
    expect(CHAT_TEXT_SIZE_IDS).toEqual(["small", "medium", "large", "extra-large"]);
    expect(CHAT_TEXT_SIZES.map((size) => size.name)).toEqual([
      "Small",
      "Medium",
      "Large",
      "Extra Large",
    ]);
  });

  it("defaults to Medium, the size the transcript had before the setting existed", () => {
    stubStorage();
    expect(DEFAULT_CHAT_TEXT_SIZE).toBe("medium");
    expect(readChatTextSize()).toBe("medium");
    expect(chatTextScale("medium")).toBe(1);
  });

  it("falls back to Medium for a stored value this build does not know", () => {
    stubStorage();
    store.set(CHAT_TEXT_SIZE_KEY, "enormous");
    expect(isChatTextSizeId("enormous")).toBe(false);
    expect(readChatTextSize()).toBe("medium");
  });

  it("remembers the choice on this device and never asks the server", () => {
    stubStorage();
    const fetchSpy = vi.fn();
    vi.stubGlobal("fetch", fetchSpy);
    saveChatTextSize("large");
    expect(store.get(CHAT_TEXT_SIZE_KEY)).toBe("large");
    expect(readChatTextSize()).toBe("large");
    expect(fetchSpy).not.toHaveBeenCalled();
  });

  it("writes the chosen factor onto the document", () => {
    applyChatTextSize("small");
    expect(document.documentElement.style.getPropertyValue("--chat-text-scale")).toBe("0.9");
    applyChatTextSize("large");
    expect(document.documentElement.style.getPropertyValue("--chat-text-scale")).toBe("1.15");
    applyChatTextSize("extra-large");
    expect(document.documentElement.style.getPropertyValue("--chat-text-scale")).toBe("1.3");
    applyChatTextSize("medium");
    expect(document.documentElement.style.getPropertyValue("--chat-text-scale")).toBe("1");
  });

  it("keeps the native Mac app's factors", () => {
    for (const [id, swiftCase, swiftScale] of SWIFT_FACTORS) {
      expect(swift).toContain("case ." + swiftCase + ": return " + swiftScale);
      expect(chatTextScale(id)).toBe(Number(swiftScale));
    }
  });

  it("keeps the native Mac app's display titles", () => {
    for (const size of CHAT_TEXT_SIZES) {
      const swiftCase = size.id === "extra-large" ? "extraLarge" : size.id;
      expect(swift).toContain('case .' + swiftCase + ': return "' + size.name + '"');
    }
  });

  it("keeps every transcript role at the size it had at Medium", () => {
    for (const [role, base] of ROLES) {
      expect(css).toContain("--chat-text-" + role + ": calc(" + base + " * var(--chat-text-scale))");
    }
  });

  it("keeps the size picked in this session when the device refuses to store it", async () => {
    vi.resetModules();
    const fresh = await import("./chat-text-size");
    const refusing = new Map<string, string>([[fresh.CHAT_TEXT_SIZE_KEY, "small"]]);
    vi.stubGlobal("localStorage", {
      getItem: (key: string) => refusing.get(key) ?? null,
      setItem: () => {
        throw new Error("quota exceeded");
      },
      removeItem: (key: string) => void refusing.delete(key),
      clear: () => refusing.clear(),
    });
    fresh.saveChatTextSize("large");
    // The stored choice is still the old one, because the write was refused.
    expect(refusing.get(fresh.CHAT_TEXT_SIZE_KEY)).toBe("small");
    // The session keeps the size that was just picked, so the control and the
    // transcript agree.
    expect(fresh.readChatTextSize()).toBe("large");
  });

  it("sizes the transcript through those roles and nothing else", () => {
    const transcript = TRANSCRIPT_SOURCES.join("\n");
    const used = new Set(
      [...transcript.matchAll(/var\(--chat-text-([a-z0-9]+)\)/g)].map(([, role]) => role),
    );
    // Every role the stylesheet declares is one the transcript really reads,
    // and the transcript reads no role the stylesheet does not declare.
    for (const [role] of ROLES) {
      expect(used.has(role), role).toBe(true);
    }
    for (const role of used) {
      expect(ROLES.map(([name]) => name), role).toContain(role);
    }
  });
});
