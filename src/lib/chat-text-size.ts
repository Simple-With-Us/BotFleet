// The chat text size a person picks on this device.
//
// The native Mac app carries the same control (ios/Sources/CompanionCore/ChatTextSize.swift):
// Small, Medium, Large and Extra Large, applied to the transcript's body,
// heading, table and code fonts.  This is the shared web and Electron
// renderer's copy of that control, and the choice stays on the device:  a
// reading size is not account state, so it never reaches the server.
//
// The sizes themselves live in styles.css.  Every transcript font role is
// declared there once, as the size that role had at Medium multiplied by
// --chat-text-scale, and this module only decides that scale.  Medium keeps
// the exact sizes the transcript had before this setting existed, so a device
// that never chooses a size renders as it did.
import { useSyncExternalStore } from "react";

export const CHAT_TEXT_SIZE_IDS = ["small", "medium", "large", "extra-large"] as const;
export type ChatTextSizeId = (typeof CHAT_TEXT_SIZE_IDS)[number];

export type ChatTextSize = {
  id: ChatTextSizeId;
  name: string;
  /** The multiplier every transcript font size takes at this size. */
  scale: number;
};

export const CHAT_TEXT_SIZES: readonly ChatTextSize[] = [
  { id: "small", name: "Small", scale: 0.9 },
  { id: "medium", name: "Medium", scale: 1 },
  { id: "large", name: "Large", scale: 1.15 },
  { id: "extra-large", name: "Extra Large", scale: 1.3 },
];

export const DEFAULT_CHAT_TEXT_SIZE: ChatTextSizeId = "medium";

/** The one key the size is stored under on this device. */
export const CHAT_TEXT_SIZE_KEY = "omb-chat-text-size";

function getStore(): Storage | undefined {
  try {
    return "localStorage" in globalThis ? localStorage : undefined;
  } catch {
    // A browser that refuses cookies refuses localStorage on access too.
    return undefined;
  }
}

export function isChatTextSizeId(value: string | null): value is ChatTextSizeId {
  if (value === null) return false;
  return CHAT_TEXT_SIZE_IDS.some((id) => id === value);
}

export function chatTextScale(id: ChatTextSizeId): number {
  return CHAT_TEXT_SIZES.find((size) => size.id === id)?.scale ?? 1;
}

/** The size chosen in this session when the device refused to store it:  a
 *  private window or a full quota still gets the size the person just picked,
 *  for as long as the window is open. */
let unsavedSize: ChatTextSizeId | null = null;

export function readChatTextSize(): ChatTextSizeId {
  // A size picked in this session outranks the stored one.  A write that the
  // device refused would otherwise leave the control showing the old choice
  // while the transcript already renders at the new scale.
  if (unsavedSize !== null) return unsavedSize;
  try {
    const stored = getStore()?.getItem(CHAT_TEXT_SIZE_KEY) ?? null;
    if (isChatTextSizeId(stored)) return stored;
  } catch {
    // A store that refuses to answer still has the size picked in this session.
  }
  return DEFAULT_CHAT_TEXT_SIZE;
}

/** Writes the scale onto the document root.  The transcript's own font sizes
 *  are declared in styles.css as calc(<the Medium size> * var(--chat-text-scale)),
 *  so one property re-sizes the whole transcript and leaves the chrome around
 *  it at its own sizes. */
export function applyChatTextSize(id: ChatTextSizeId): void {
  if (!("document" in globalThis)) return;
  document.documentElement.style.setProperty("--chat-text-scale", String(chatTextScale(id)));
}

const watchers = new Set<() => void>();

function notifyChatTextSizeChange(): void {
  for (const fn of watchers) fn();
}

/** Stores the choice on this device and applies it at once. */
export function saveChatTextSize(id: ChatTextSizeId): void {
  const store = getStore();
  if (!store) {
    unsavedSize = id;
  } else {
    try {
      store.setItem(CHAT_TEXT_SIZE_KEY, id);
      unsavedSize = null;
    } catch {
      unsavedSize = id;
    }
  }
  applyChatTextSize(id);
  notifyChatTextSizeChange();
}

/** The size in force right now, live. */
export function useChatTextSize(): ChatTextSizeId {
  return useSyncExternalStore(
    (fn) => {
      watchers.add(fn);
      return () => watchers.delete(fn);
    },
    () => readChatTextSize(),
    () => DEFAULT_CHAT_TEXT_SIZE,
  );
}
