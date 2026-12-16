// @vitest-environment happy-dom
import { act } from "react";
import { createRoot } from "react-dom/client";
import { describe, expect, it, vi } from "vitest";
import { initialState, StoreContext, type AppState, type Bot } from "@/state/store";
import { ChatView } from "./ChatView";

describe("reading an archived conversation", () => {
  it("renders its transcript with Restore, without the other thread's work controls", async () => {
    const bot: Bot = {
      id: "worker", threadId: "active", name: "Scout", title: "", description: "",
      notifications: true, color: "blue", unread: false, busy: true,
      modelSelection: { instanceId: "fixture", model: "fixture" },
      messages: [{ id: "live", at: 1, role: "bot", kind: "text", text: "The active conversation only" }],
      tasks: [
        { threadId: "active", title: "Active Work", createdAt: 1, supportsThreadArchive: true },
        { threadId: "archive", title: "Old Work", createdAt: 2, archivedAt: 3, supportsThreadArchive: true },
      ],
    };
    const state: AppState = {
      ...initialState,
      bots: [bot],
      selectedId: bot.id,
      viewedThreadId: "archive",
      threadTranscripts: {
        archive: [{ id: "old", at: 2, role: "bot", kind: "text", text: "The archived conversation only" }],
      },
    };
    const dispatch = vi.fn();
    const store = { state, dispatch, flushBotPatches: vi.fn(), refreshInstances: vi.fn() };
    const container = document.body.appendChild(document.createElement("div"));
    const root = createRoot(container);
    vi.stubGlobal("fetch", vi.fn(async () => new Response(null, { status: 404 })));
    Reflect.set(globalThis, "IS_REACT_ACT_ENVIRONMENT", true);
    try {
      await act(async () => root.render(
        <StoreContext.Provider value={store}>
          <ChatView bot={bot} explicitThreadId="archive" />
        </StoreContext.Provider>,
      ));
      expect(container.textContent).toContain("The archived conversation only");
      expect(container.textContent).toContain("Back to Active Thread");
      expect(container.textContent).not.toContain("The active conversation only");
      expect(container.textContent).not.toContain("Switch to this thread");
      expect(container.innerHTML).not.toContain("Stop This Turn");
      expect(container.querySelector('[contenteditable="true"], textarea')).toBeNull();
      expect(container.innerHTML).not.toContain("Reply to Message");
      expect(container.innerHTML).not.toContain("Regenerate Response");
      const restore = [...container.querySelectorAll("button")].find((button) => button.textContent === "Restore Thread");
      expect(restore).toBeDefined();
      act(() => restore?.click());
      expect(dispatch).toHaveBeenCalledWith({ type: "archiveTask", botId: "worker", threadId: "archive", archived: false });
      expect(dispatch.mock.calls.some(([action]) => action.type === "switchTask" || action.type === "interrupt")).toBe(false);
    } finally {
      act(() => root.unmount());
      container.remove();
      vi.unstubAllGlobals();
      Reflect.deleteProperty(globalThis, "IS_REACT_ACT_ENVIRONMENT");
    }
  });
});
