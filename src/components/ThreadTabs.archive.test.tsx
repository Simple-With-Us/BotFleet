// @vitest-environment happy-dom
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { ConversationThreadTabs } from "./ThreadTabs";

type Props = Parameters<typeof ConversationThreadTabs>[0];

const tasks: Props["tasks"] = [
  { threadId: "active", title: "Active Work", createdAt: 1, supportsThreadArchive: true },
  { threadId: "archive", title: "Filed Draft", createdAt: 2, archivedAt: 10, supportsThreadArchive: true },
  { threadId: "sibling", title: "Other Work", createdAt: 3, supportsThreadArchive: true },
];

describe("conversation archive controls", () => {
  let container: HTMLDivElement;
  let root: Root;

  beforeEach(() => {
    Reflect.set(globalThis, "IS_REACT_ACT_ENVIRONMENT", true);
    container = document.createElement("div");
    document.body.appendChild(container);
    root = createRoot(container);
  });

  afterEach(() => {
    act(() => root.unmount());
    container.remove();
    Reflect.deleteProperty(globalThis, "IS_REACT_ACT_ENVIRONMENT");
  });

  const render = (overrides: Partial<Props> = {}) => {
    const callbacks = { onSwitch: vi.fn(), onView: vi.fn(), onArchive: vi.fn(), onRename: vi.fn(), onDelete: vi.fn() };
    act(() => root.render(<ConversationThreadTabs threadId="active" tasks={tasks} busy={false} {...callbacks} {...overrides} />));
    return callbacks;
  };
  const tabs = () => [...container.querySelectorAll<HTMLButtonElement>('[role="tab"]')];

  it("opens archived history passively even when the owner bot is idle", () => {
    const callbacks = render();
    expect(tabs().some((tab) => tab.textContent.includes("Filed Draft"))).toBe(false);
    const list = container.querySelector('[aria-label="Archived Conversations"]');
    const archived = list?.querySelector<HTMLButtonElement>('button[title="Read Filed Draft"]');
    expect(archived).not.toBeNull();
    act(() => archived?.click());
    expect(callbacks.onView).toHaveBeenCalledExactlyOnceWith("archive");
    expect(callbacks.onSwitch).not.toHaveBeenCalled();
    expect(callbacks.onArchive).not.toHaveBeenCalled();
  });

  it("keeps the viewed archive in the tab strip and restores it without switching or deleting", () => {
    const callbacks = render({ viewedThreadId: "archive", busy: true });
    const viewed = tabs().find((tab) => tab.textContent.includes("Filed Draft"));
    expect(viewed?.getAttribute("aria-selected")).toBe("true");
    const restore = container.querySelector<HTMLButtonElement>('button[aria-label="Restore Filed Draft"]');
    expect(restore?.disabled).toBe(false);
    act(() => restore?.click());
    expect(callbacks.onArchive).toHaveBeenCalledExactlyOnceWith("archive", false);
    expect(callbacks.onSwitch).not.toHaveBeenCalled();
    expect(callbacks.onDelete).not.toHaveBeenCalled();
    expect(container.querySelector('button[aria-label="Close Filed Draft"]')).toBeNull();
  });

  it("disables archiving an active busy turn and still archives an idle sibling", () => {
    const callbacks = render({ busy: true });
    const disabled = container.querySelector<HTMLButtonElement>('button[aria-label="Archive Active Work"]');
    const sibling = container.querySelector<HTMLButtonElement>('button[aria-label="Archive Other Work"]');
    expect(disabled?.disabled).toBe(true);
    expect(sibling?.disabled).toBe(false);
    act(() => sibling?.click());
    expect(callbacks.onArchive).toHaveBeenCalledExactlyOnceWith("sibling", true);
    expect(callbacks.onSwitch).not.toHaveBeenCalled();
  });

  it("keeps legacy host controls gated and treats room tabs as ordinary conversations", () => {
    const legacy = tasks.map(({ supportsThreadArchive: _supported, ...thread }) => thread);
    render({ tasks: legacy });
    expect(container.querySelector('button[aria-label="Archive Active Work"]')).toBeNull();
    expect(container.querySelector('button[aria-label="Restore Filed Draft"]')).toBeNull();
    render({ onArchive: undefined, onView: undefined });
    expect(tabs().some((tab) => tab.textContent.includes("Filed Draft"))).toBe(true);
    expect(container.querySelector('[aria-label="Archived Conversations"]')).toBeNull();
  });
});
