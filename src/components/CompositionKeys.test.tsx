// @vitest-environment happy-dom
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { CommandPalette } from "./CommandPalette";
import { ChatFindBar } from "./ChatFindBar";
import { PluginsManagerView } from "./PluginsManagerView";
import { PluginsPanel } from "./PluginsPanel";
import { RenameTitle } from "./RenameTitle";
import { TeamLibraryPanel } from "./TeamLibraryPanel";
import { initialState, StoreContext, type Bot } from "@/state/store";

const bot: Bot = {
  id: "fixture", name: "Tokyo", title: "", description: "", threadId: "thread",
  busy: false, messages: [], notifications: false, color: "green", unread: false,
  modelSelection: { instanceId: "fixture", model: "fixture" },
};
const dispatch = vi.fn();
const store = {
  state: { ...initialState, bots: [bot] },
  dispatch,
  flushBotPatches: async () => {},
  refreshInstances: async () => {},
};

describe("input method candidate keys", () => {
  let host: HTMLDivElement;
  let root: Root;

  beforeEach(() => {
    vi.stubGlobal("IS_REACT_ACT_ENVIRONMENT", true);
    host = document.body.appendChild(document.createElement("div"));
    root = createRoot(host);
    dispatch.mockReset();
  });

  afterEach(() => {
    act(() => root.unmount());
    host.remove();
    vi.unstubAllGlobals();
  });

  function key(target: EventTarget, name: string, mode: "composing" | "webkit" | "normal") {
    const event = new KeyboardEvent("keydown", {
      bubbles: true, cancelable: true, key: name, ctrlKey: name === "k",
    });
    Object.defineProperties(event, {
      isComposing: { value: mode === "composing" },
      keyCode: { value: mode === "webkit" ? 229 : 0 },
    });
    act(() => { target.dispatchEvent(event); });
    return event.defaultPrevented;
  }

  for (const mode of ["composing", "webkit"] as const) {
    it(`keeps Find open and leaves the candidate to the keyboard (${mode})`, () => {
      const close = vi.fn();
      act(() => root.render(
        <StoreContext.Provider value={store}>
          <ChatFindBar threadId="thread" onClose={close} />
        </StoreContext.Provider>,
      ));
      const input = host.querySelector("input")!;
      const outside = vi.fn();
      window.addEventListener("keydown", outside);
      try {
        expect(key(input, "Enter", mode)).toBe(false);
        expect(key(input, "Escape", mode)).toBe(false);
        expect(outside).not.toHaveBeenCalled();
        expect(close).not.toHaveBeenCalled();
        expect(key(input, "Escape", "normal")).toBe(true);
        expect(close).toHaveBeenCalledOnce();
      } finally {
        window.removeEventListener("keydown", outside);
      }
    });

    it(`does not open, navigate or close the palette during composition (${mode})`, () => {
      act(() => root.render(<StoreContext.Provider value={store}><CommandPalette /></StoreContext.Provider>));
      expect(key(window, "k", mode)).toBe(false);
      expect(host.querySelector("input")).toBeNull();
      expect(key(window, "k", "normal")).toBe(true);
      const input = host.querySelector("input")!;
      for (const name of ["ArrowDown", "ArrowUp", "Enter", "Escape"]) {
        expect(key(input, name, mode)).toBe(false);
      }
      expect(host.querySelector("input")).toBe(input);
      expect(dispatch).not.toHaveBeenCalled();
      expect(key(input, "Enter", "normal")).toBe(true);
      expect(dispatch).toHaveBeenCalledWith({ type: "select", id: "fixture" });
      expect(host.querySelector("input")).toBeNull();
    });

    it(`leaves a rename in progress until a separate confirmation (${mode})`, () => {
      const save = vi.fn();
      act(() => root.render(<RenameTitle value="Before" onCommit={save} showEditButton />));
      act(() => host.querySelector("button")!.click());
      const input = host.querySelector("input")!;
      act(() => {
        Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, "value")!.set!.call(input, "東京");
        input.dispatchEvent(new Event("input", { bubbles: true }));
      });
      expect(key(input, "Enter", mode)).toBe(false);
      expect(key(input, "Escape", mode)).toBe(false);
      expect(host.querySelector("input")).toBe(input);
      expect(save).not.toHaveBeenCalled();
      expect(key(input, "Enter", "normal")).toBe(true);
      expect(save).toHaveBeenCalledExactlyOnceWith("東京");
    });

    it(`leaves the Team Library search open during composition (${mode})`, async () => {
      const close = vi.fn();
      vi.stubGlobal("fetch", vi.fn(async () => Response.json({ teams: [] })));
      await act(async () => root.render(
        <StoreContext.Provider value={store}>
          <TeamLibraryPanel onClose={close} onImported={vi.fn()} returnFocusRef={{ current: null }} />
        </StoreContext.Provider>,
      ));
      const input = document.querySelector('input[aria-label="Search Teams"]')!;
      expect(key(input, "Escape", mode)).toBe(false);
      expect(close).not.toHaveBeenCalled();
      expect(key(input, "Escape", "normal")).toBe(true);
      expect(close).toHaveBeenCalledOnce();
    });

    it(`leaves Connected Apps open during composition (${mode})`, async () => {
      vi.stubGlobal("fetch", vi.fn(async () => Response.json({ cards: [], services: {} })));
      await act(async () => root.render(
        <StoreContext.Provider value={store}><PluginsPanel /></StoreContext.Provider>,
      ));
      const input = host.querySelector('input[aria-label="Search Apps"]')!;
      expect(key(input, "Escape", mode)).toBe(false);
      expect(dispatch).not.toHaveBeenCalled();
      expect(key(input, "Escape", "normal")).toBe(true);
      expect(dispatch).toHaveBeenCalledExactlyOnceWith({ type: "togglePlugins", open: false });
    });

    it(`leaves Plugins Manager open during composition (${mode})`, async () => {
      const close = vi.fn();
      vi.stubGlobal("fetch", vi.fn(async () => Response.json({ plugins: [] })));
      await act(async () => root.render(<PluginsManagerView onClose={close} />));
      const input = host.querySelector("input")!;
      expect(key(input, "Escape", mode)).toBe(false);
      expect(close).not.toHaveBeenCalled();
      expect(key(input, "Escape", "normal")).toBe(true);
      expect(close).toHaveBeenCalledOnce();
    });
  }
});
