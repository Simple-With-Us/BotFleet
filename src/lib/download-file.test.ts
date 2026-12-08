import { afterEach, describe, expect, it, vi } from "vitest";

import { downloadTextFile } from "./download-file";

interface FakeLink {
  href: string;
  download: string;
  click: () => void;
  remove: () => void;
}

/** A detached anchor with the two methods the helper drives, plus the object-URL pair. */
function stubBrowser() {
  const link: FakeLink = { href: "", download: "", click: vi.fn(), remove: vi.fn() };
  const appendChild = vi.fn();
  const createObjectURL = vi.fn(() => "blob:file");
  const revokeObjectURL = vi.fn();
  vi.spyOn(URL, "createObjectURL").mockImplementation(createObjectURL);
  vi.spyOn(URL, "revokeObjectURL").mockImplementation(revokeObjectURL);
  vi.stubGlobal("document", { createElement: vi.fn(() => link), body: { appendChild } });
  // run the revoke timer immediately so the assertion does not have to wait
  vi.stubGlobal("window", { setTimeout: (fn: () => void) => (fn(), 0) });
  return { link, appendChild, createObjectURL, revokeObjectURL };
}

describe("downloadTextFile", () => {
  afterEach(() => {
    vi.unstubAllGlobals();
    vi.restoreAllMocks();
  });

  it("clicks an attached anchor named by the caller, then revokes the object URL", () => {
    const { link, appendChild, createObjectURL, revokeObjectURL } = stubBrowser();

    downloadTextFile("diagram.svg", "<svg/>", "image/svg+xml;charset=utf-8");

    expect(createObjectURL).toHaveBeenCalledTimes(1);
    expect(link.download).toBe("diagram.svg");
    expect(link.href).toBe("blob:file");
    expect(appendChild).toHaveBeenCalledWith(link);
    expect(link.click).toHaveBeenCalledTimes(1);
    expect(link.remove).toHaveBeenCalledTimes(1);
    expect(revokeObjectURL).toHaveBeenCalledWith("blob:file");
  });

  it("defaults to plain text so a caller with no mime still gets a readable file", () => {
    const { createObjectURL } = stubBrowser();
    const blobSpy = vi.spyOn(globalThis, "Blob");

    downloadTextFile("notes.txt", "hello");

    expect(blobSpy).toHaveBeenCalledWith(["hello"], { type: "text/plain;charset=utf-8" });
    expect(createObjectURL).toHaveBeenCalledTimes(1);
  });
});
