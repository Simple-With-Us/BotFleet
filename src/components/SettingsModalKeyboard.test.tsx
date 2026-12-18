// @vitest-environment happy-dom
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { initialState, StoreContext } from "@/state/store";
import { SettingsModal } from "./SettingsModal";

describe("Settings keyboard dismissal", () => {
  let container: HTMLDivElement;
  let root: Root;
  const dispatch = vi.fn();
  const asyncNoop = async () => {};

  beforeEach(async () => {
    vi.stubGlobal("IS_REACT_ACT_ENVIRONMENT", true);
    vi.stubGlobal("fetch", async () => new Response("{}"));
    dispatch.mockClear();
    container = document.createElement("div");
    document.body.appendChild(container);
    root = createRoot(container);
    await act(async () => root.render(
      <StoreContext.Provider value={{ state: { ...initialState, appSettingsOpen: true }, dispatch, flushBotPatches: asyncNoop, refreshInstances: asyncNoop }}>
        <SettingsModal />
      </StoreContext.Provider>,
    ));
  });
  afterEach(() => {
    act(() => root.unmount());
    container.remove();
    vi.unstubAllGlobals();
  });

  function escape(target: EventTarget, options: { isComposing?: boolean; keyCode?: number } = {}) {
    const event = new KeyboardEvent("keydown", { key: "Escape", bubbles: true, cancelable: true, ...options });
    if (options.keyCode !== undefined) Object.defineProperty(event, "keyCode", { value: options.keyCode });
    act(() => { target.dispatchEvent(event); });
    return event;
  }

  it.each([{ isComposing: true }, { keyCode: 229 }])("leaves Settings open during composition %j", (options) => {
    expect(escape(window, options).defaultPrevented).toBe(false);
    expect(dispatch).not.toHaveBeenCalled();
    expect(escape(window).defaultPrevented).toBe(true);
    expect(dispatch).toHaveBeenCalledExactlyOnceWith({ type: "toggleAppSettings", open: false });
  });

  it.each([{ isComposing: true }, { keyCode: 229 }])("leaves the search value intact during composition %j", async (options) => {
    const input = container.querySelector<HTMLInputElement>('[aria-label="Search Settings"]');
    expect(input).not.toBeNull();
    if (!input) return;
    const nativeSetter = Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, "value")?.set;
    await act(async () => {
      nativeSetter?.call(input, "tunnel");
      input.dispatchEvent(new Event("input", { bubbles: true }));
    });
    expect(container.textContent).toContain("Settings Search");
    expect(escape(input, options).defaultPrevented).toBe(false);
    expect(input.value).toBe("tunnel");
    expect(dispatch).not.toHaveBeenCalled();
    escape(input);
    expect(input.value).toBe("");
    expect(dispatch).not.toHaveBeenCalled();
    escape(input);
    expect(dispatch).toHaveBeenCalledExactlyOnceWith({ type: "toggleAppSettings", open: false });
  });
});
