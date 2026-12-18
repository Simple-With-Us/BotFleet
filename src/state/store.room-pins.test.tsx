// @vitest-environment happy-dom
import { act } from "react";
import { createRoot } from "react-dom/client";
import { expect, it, vi } from "vitest";
import { StoreProvider, useStore, type Group } from "./store";

it("sends a room unpin with its original thread and pin and never rolls back a replacement", async () => {
  const room: Group = {
    id: "room", threadId: "first", name: "Fixture", memberIds: [],
    defaultResponder: { kind: "mentions" }, bulletin: "", unread: false, createdAt: 1,
    supportsScopedMessagePins: true, pinnedMessageId: "old-pin", messages: [],
  };
  let reply!: (response: Response) => void;
  const patch = vi.fn<(url: string, init?: RequestInit) => Promise<Response>>(
    () => new Promise((resolve) => { reply = resolve; }),
  );
  vi.stubGlobal("fetch", vi.fn(async (url: string, init?: RequestInit) =>
    init?.method === "PATCH" ? patch(url, init) : Response.json({}),
  ));
  vi.stubGlobal("EventSource", class { close() {} });
  Reflect.set(globalThis, "IS_REACT_ACT_ENVIRONMENT", true);
  const container = document.body.appendChild(document.createElement("div"));
  const root = createRoot(container);
  let store!: ReturnType<typeof useStore>;
  function Probe() {
    store = useStore();
    return null;
  }
  const unpin = () => store.dispatch({
    type: "setGroupMessagePin", groupId: room.id, threadId: room.threadId,
    pinnedMessageId: null, expectedPinnedMessageId: room.pinnedMessageId ?? null,
  });
  try {
    await act(async () => root.render(<StoreProvider><Probe /></StoreProvider>));
    act(() => store.dispatch({ type: "groupPatched", group: room }));
    act(unpin);
    expect(patch).toHaveBeenCalledExactlyOnceWith("/api/groups/room/message-pin", expect.objectContaining({
      method: "PATCH",
      body: JSON.stringify({ threadId: "first", pinnedMessageId: null, expectedPinnedMessageId: "old-pin" }),
    }));
    expect(store.state.groups[0]?.pinnedMessageId).toBe("old-pin");

    act(() => store.dispatch({
      type: "groupPatched", group: { id: room.id, threadId: "second", pinnedMessageId: "replacement" },
    }));
    await act(async () => reply(Response.json({ error: "this room switched conversations" }, { status: 409 })));
    act(unpin);
    expect(patch).toHaveBeenCalledTimes(1);
    expect(store.state.groups[0]).toMatchObject({ threadId: "second", pinnedMessageId: "replacement" });
  } finally {
    act(() => root.unmount());
    container.remove();
    vi.unstubAllGlobals();
    Reflect.deleteProperty(globalThis, "IS_REACT_ACT_ENVIRONMENT");
  }
});
