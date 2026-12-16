import { describe, expect, it } from "vitest";
import { conversationImages, messageImages } from "./conversation-images";

const png = "123e4567-e89b-42d3-a456-426614174000.png";
const jpg = "123e4567-e89b-42d3-a456-426614174001.jpg";
const root = "/api/attachments/";

describe("conversation image order and attachment trust", () => {
  it("keeps message order, mixed attachment-tag order, and separate occurrences", () => {
    const first = { id: "first", role: "user", kind: "text", text: `<attached-file path="/fixture/attachments/${jpg}" />\n<attached-image path="${root}${png}" />` };
    const second = { id: "second", role: "user", kind: "text", text: `<attached-image path="${root}${jpg}" />` };
    const images = conversationImages([first, second]);
    expect(images.map(({ src }) => src)).toEqual([root + jpg, root + png, root + jpg]);
    expect(new Set(images.map(({ id }) => id)).size).toBe(3);
    expect(images[0]).toEqual(messageImages("first", [`/fixture/attachments/${jpg}`, root + png])[0]);
  });

  it("ignores quoted, pending and non-image transcript rows", () => {
    const message = { id: "first", role: "user", kind: "text", text: `<attached-image path="${root}${png}" />` };
    expect(conversationImages([
      { ...message, id: "bot", role: "bot" },
      { ...message, id: "peer", from: { botId: "bot" } },
      { ...message, id: "pending", queued: true },
      { ...message, id: "card", kind: "activity" },
      message,
    ]).map(({ name }) => name)).toEqual([png]);
  });

  it("never turns remote URLs, unsafe paths or arbitrary filenames into local image reads", () => {
    for (const separator of ["\u0085", "\u2028", "\u2029"]) {
      expect(messageImages("one", ["/disk" + separator + "/attachments/" + png])).toEqual([]);
    }
    const paths = [
      `https://example.invalid/attachments/${png}`,
      `//example.invalid/attachments/${png}`,
      `file:///disk/attachments/${png}`,
      `/disk/unrelated/${png}`,
      `/disk/../attachments/${png}`,
      `/api/other/attachments/${png}`,
      `${root}${png}?query=1`,
      `${root}nickname.png`,
      `${root}${png.replace(/\.png$/, ".html")}`,
      `/disk/attachments/${png}`,
      `${root}${jpg}`,
    ];
    expect(messageImages("one", paths).map(({ name }) => name)).toEqual([png, jpg]);
  });
});
