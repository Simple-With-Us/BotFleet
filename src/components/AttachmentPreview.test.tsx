// @vitest-environment happy-dom
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { afterEach, beforeEach, describe, expect, it } from "vitest";
import type { Message } from "@/state/store";
import { AttachedImageGallery, ConversationImagePreview } from "./AttachmentPreview";

const names = [
  "123e4567-e89b-42d3-a456-426614174000.png",
  "123e4567-e89b-42d3-a456-426614174001.png",
  "123e4567-e89b-42d3-a456-426614174002.png",
];
const paths = names.map((name) => `/api/attachments/${name}`);
const makeMessage = (id: string, attachments: string[]): Message => ({
  id, at: 1, role: "user", kind: "text",
  text: attachments.map((path) => `<attached-image path="${path}" />`).join("\n"),
});
const source = [makeMessage("first", paths.slice(0, 2)), makeMessage("second", paths.slice(2))];

describe("conversation image preview controls", () => {
  let node: HTMLDivElement;
  let root: Root;

  beforeEach(() => {
    Reflect.set(globalThis, "IS_REACT_ACT_ENVIRONMENT", true);
    node = document.body.appendChild(document.createElement("div"));
    root = createRoot(node);
  });

  afterEach(() => {
    act(() => root.unmount());
    node.remove();
    Reflect.deleteProperty(globalThis, "IS_REACT_ACT_ENVIRONMENT");
  });

  const render = (thread = "test", messages = source, visible = true) => act(() => root.render(
    <ConversationImagePreview key={thread} messages={messages} visible={visible}>
      <AttachedImageGallery messageId="first" paths={paths.slice(0, 2)} />
      <AttachedImageGallery messageId="second" paths={paths.slice(2)} />
    </ConversationImagePreview>,
  ));
  const dialog = () => document.querySelector<HTMLElement>('[role="dialog"]');
  const thumbnail = (index: number) => node.querySelector<HTMLButtonElement>(`button[aria-label="Preview attached image ${names[index]}"]`);
  const button = (label: string) => dialog()?.querySelector<HTMLButtonElement>(`button[aria-label="${label}"]`);
  const press = (key: string, options: KeyboardEventInit = {}, keyCode?: number) => act(() => {
    const event = new KeyboardEvent("keydown", { key, bubbles: true, cancelable: true, ...options });
    if (keyCode !== undefined) Object.defineProperty(event, "keyCode", { value: keyCode });
    document.activeElement?.dispatchEvent(event);
  });

  it("steps across messages, exposes edges and restores focus to the opener", () => {
    render();
    const opener = thumbnail(1);
    opener?.focus();
    act(() => opener?.click());
    expect(dialog()?.textContent).toContain("Image 2 of 3");
    expect(document.activeElement).toBe(dialog());
    act(() => button("Next Image")?.click());
    expect(dialog()?.querySelector("img")?.getAttribute("src")).toBe(paths[2]);
    expect(button("Next Image")?.getAttribute("aria-disabled")).toBe("true");
    press("ArrowRight");
    expect(dialog()?.textContent).toContain("Image 3 of 3");
    press("ArrowLeft");
    press("ArrowLeft");
    expect(dialog()?.querySelector("a")?.getAttribute("href")).toBe(paths[0]);
    expect(button("Previous Image")?.getAttribute("aria-disabled")).toBe("true");
    press("Escape");
    expect(dialog()).toBeNull();
    expect(document.activeElement).toBe(opener);
  });

  it("leaves arrow keys and Escape with the composing input method", () => {
    render();
    act(() => thumbnail(0)?.click());
    press("ArrowRight", { isComposing: true });
    press("Escape", {}, 229);
    expect(dialog()?.textContent).toContain("Image 1 of 3");
    press("ArrowRight", { altKey: true });
    expect(dialog()?.textContent).toContain("Image 1 of 3");
    press("ArrowRight");
    expect(dialog()?.textContent).toContain("Image 2 of 3");
  });

  it("drops stale selections on branch, thread or view change", () => {
    render();
    act(() => thumbnail(0)?.click());
    render("test", [source[1]!]);
    expect(dialog()).toBeNull();
    render();
    expect(dialog()).toBeNull();
    act(() => thumbnail(0)?.click());
    render("other-thread");
    expect(dialog()).toBeNull();
    act(() => thumbnail(0)?.click());
    render("other-thread", source, false);
    render("other-thread");
    expect(dialog()).toBeNull();
  });

  it("shows a missing attachment without hiding the next image", () => {
    render();
    act(() => thumbnail(0)?.click());
    act(() => dialog()?.querySelector("img")?.dispatchEvent(new Event("error", { bubbles: true })));
    expect(dialog()?.textContent).toContain("This attachment is no longer available.");
    press("ArrowRight");
    expect(dialog()?.querySelector("img")?.getAttribute("src")).toBe(paths[1]);
  });
});
