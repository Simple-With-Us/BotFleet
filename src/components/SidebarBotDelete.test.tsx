// @vitest-environment happy-dom
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { initialState, StoreContext, type Bot } from "@/state/store";
import { BotContextMenu } from "./Sidebar";

const scout: Bot = {
  id: "scout",
  threadId: "scout-thread",
  createdAt: 123,
  name: "Scout",
  title: "",
  description: "",
  notifications: false,
  color: "green",
  unread: false,
  modelSelection: { instanceId: "fixture", model: "fixture" },
  messages: [],
};
const other: Bot = { ...scout, id: "other", name: "Atlas", threadId: "atlas-thread" };

describe("sidebar bot deletion", () => {
  let container: HTMLDivElement;
  let root: Root;
  const dispatch = vi.fn();
  const onArchive = vi.fn();
  const onClose = vi.fn();
  const noop = () => {};
  const asyncNoop = async () => {};

  beforeEach(() => {
    vi.stubGlobal("IS_REACT_ACT_ENVIRONMENT", true);
    container = document.createElement("div");
    document.body.appendChild(container);
    root = createRoot(container);
    vi.clearAllMocks();
  });
  afterEach(() => {
    act(() => root.unmount());
    container.remove();
    vi.unstubAllGlobals();
  });

  function show(bots: Bot[] = [scout, other], botId = scout.id) {
    act(() => root.render(
      <StoreContext.Provider value={{ state: { ...initialState, bots }, dispatch, flushBotPatches: asyncNoop, refreshInstances: asyncNoop }}>
        <BotContextMenu menu={{ botId, x: 24, y: 24 }} onClose={onClose} onArchive={onArchive} onMoveToSection={noop} onMergeAll={noop} />
      </StoreContext.Provider>,
    ));
  }

  function dialogButton(label: string) {
    return [...document.querySelectorAll<HTMLButtonElement>('[role="dialog"] button')].find((button) => button.textContent === label);
  }

  function click(button: Element | null | undefined) {
    expect(button).toBeInstanceOf(HTMLButtonElement);
    if (button instanceof HTMLButtonElement) act(() => button.click());
  }

  function requestDelete() {
    click(container.querySelector('[data-testid="bot-menu-item-delete"]'));
    expect(dispatch).not.toHaveBeenCalled();
    expect(onArchive).not.toHaveBeenCalled();
  }

  it("names the bot, explains permanent loss, and lets Cancel dismiss without mutating", () => {
    show();
    requestDelete();
    expect(document.querySelector('[role="dialog"] h2')?.textContent).toBe("Delete Scout?");
    expect(document.querySelector('[role="dialog"] p')?.textContent).toContain("all its conversations, and its workspace.\u00A0 This cannot be undone.");
    expect(document.activeElement).toBe(dialogButton("Cancel"));
    click(dialogButton("Cancel"));
    expect(document.querySelector('[role="dialog"]')).toBeNull();
    expect(onClose).toHaveBeenCalledOnce();
    expect(dispatch).not.toHaveBeenCalled();
    expect(onArchive).not.toHaveBeenCalled();
  });

  it("archives the exact bot through the existing action without dispatching Delete", () => {
    show();
    requestDelete();
    click(dialogButton("Archive Instead"));
    expect(onArchive).toHaveBeenCalledExactlyOnceWith(scout);
    expect(dispatch).not.toHaveBeenCalled();
    expect(document.querySelector('[role="dialog"]')).toBeNull();
  });

  it("deletes only when explicitly confirmed, even when Archive is unavailable", () => {
    show([scout]);
    requestDelete();
    expect(dialogButton("Archive Instead")).toBeUndefined();
    expect(document.activeElement).toBe(dialogButton("Cancel"));
    click(dialogButton("Delete Permanently"));
    expect(dispatch).toHaveBeenCalledExactlyOnceWith({ type: "deleteBot", botId: scout.id });
    expect(onArchive).not.toHaveBeenCalled();
  });

  it("withdraws Archive when the target becomes Chief of Staff or the last active bot", () => {
    show();
    requestDelete();
    expect(dialogButton("Archive Instead")).toBeDefined();
    show([{ ...scout, chiefOfStaff: true }, other]);
    expect(dialogButton("Archive Instead")).toBeUndefined();
    show([scout, { ...other, hidden: true }]);
    expect(dialogButton("Archive Instead")).toBeUndefined();
    expect(dialogButton("Delete Permanently")).toBeDefined();
    expect(dispatch).not.toHaveBeenCalled();
    expect(onArchive).not.toHaveBeenCalled();
  });

  it.each([
    ["renamed", [{ ...scout, name: "Pilot" }, other], scout.id],
    ["replaced", [{ ...scout, createdAt: 124 }, other], scout.id],
    ["removed", [other], scout.id],
    ["archived", [{ ...scout, hidden: true }, other], scout.id],
    ["retargeted", [scout, other], other.id],
  ])("dismisses an old confirmation when the target is %s", (_change, bots, botId) => {
    show();
    requestDelete();
    const oldConfirm = dialogButton("Delete Permanently");
    show(bots, botId);
    expect(document.querySelector('[role="dialog"]')).toBeNull();
    click(oldConfirm);
    expect(onClose).toHaveBeenCalledOnce();
    expect(dispatch).not.toHaveBeenCalled();
    expect(onArchive).not.toHaveBeenCalled();
  });
});
