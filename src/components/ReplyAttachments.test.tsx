// @vitest-environment happy-dom
import { act } from "react";
import { createRoot } from "react-dom/client";
import { describe, expect, it, vi } from "vitest";
import { initialState, StoreContext, type Bot, type Group, type Message } from "@/state/store";
import { ChatView } from "./ChatView";
import { GroupView } from "./GroupView";

const pdf = "123e4567-e89b-42d3-a456-426614174000.pdf";
const csv = "123e4567-e89b-42d3-a456-426614174001.csv";
const sample = "123e4567-e89b-42d3-a456-426614174002.txt";
const marker = (path: string) => `<attached-file path="${path}" />`;

const reply: Message = {
  id: "reply-1", at: 2, role: "bot", kind: "text",
  from: { botId: "scout", name: "Scout", color: "blue" },
  text: [
    "Here are the results.",
    [marker(`/private/store/attachments/${pdf}`), marker(`/api/attachments/${csv}`)].join("\n"),
    ["````markdown", "```", marker(`/api/attachments/${sample}`), "```", "````"].join("\n"),
    marker(`https://outside.invalid/attachments/${sample}`),
    marker("/private/report.pdf"),
    `<attached-image path="/api/attachments/${sample.replace(".txt", ".png")}" />`,
  ].join("\n\n"),
};

const bot: Bot = {
  id: "scout", threadId: "bot-thread", name: "Scout", title: "", description: "",
  notifications: true, color: "blue", unread: false, busy: false,
  modelSelection: { instanceId: "fixture", model: "fixture" }, messages: [reply],
};
const group: Group = {
  id: "ops", threadId: "room-thread", name: "Ops", memberIds: [bot.id],
  defaultResponder: { kind: "everyone" }, bulletin: "", unread: false, createdAt: 1, messages: [reply],
};

describe("reply attachment chips", () => {
  it.each(["bot-thread", "room-thread"])("renders safe scoped downloads in %s", async (threadId) => {
    const store = {
      state: { ...initialState, bots: [bot], groups: [group], selectedId: bot.id },
      dispatch: vi.fn(), flushBotPatches: vi.fn(), refreshInstances: vi.fn(),
    };
    const container = document.body.appendChild(document.createElement("div"));
    const root = createRoot(container);
    vi.stubGlobal("fetch", vi.fn(async () => new Response(null, { status: 404 })));
    Reflect.set(globalThis, "IS_REACT_ACT_ENVIRONMENT", true);
    try {
      await act(async () => root.render(
        <StoreContext.Provider value={store}>
          {threadId === bot.threadId ? <ChatView bot={bot} /> : <GroupView group={group} />}
        </StoreContext.Provider>,
      ));

      expect(container.textContent).toContain("Here are the results.");
      if (threadId === group.threadId) expect(container.textContent).toContain("Scout");
      const downloads = [...container.querySelectorAll("a[download]")];
      expect(downloads.map((link) => link.textContent)).toEqual([pdf, csv]);
      expect(downloads.map((link) => link.querySelector("span.shrink-0")?.textContent)).toEqual([".pdf", ".csv"]);
      expect(downloads.map((link) => [link.getAttribute("download"), link.getAttribute("href")])).toEqual(
        [pdf, csv].map((name) => [name, `/api/threads/${threadId}/messages/${reply.id}/attachments/${name}`]),
      );
      expect(container.querySelector("pre")?.textContent).toContain(marker(`/api/attachments/${sample}`));
      expect(container.querySelector("attached-file, attached-image, a[href*='outside.invalid'], a[href^='/private/']")).toBeNull();
      expect(container.querySelector("img[src*='426614174002.png']")).toBeNull();
    } finally {
      act(() => root.unmount());
      container.remove();
      vi.unstubAllGlobals();
      Reflect.deleteProperty(globalThis, "IS_REACT_ACT_ENVIRONMENT");
    }
  });
});
