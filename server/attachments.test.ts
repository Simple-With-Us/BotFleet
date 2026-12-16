// attachments.ts: save + read-back, the mime allowlist, size ceiling, and
// the name-lock that keeps the serving route inside the attachments dir.
import { appendFileSync, existsSync, linkSync, mkdtempSync, renameSync, rmSync, statSync, symlinkSync, truncateSync, utimesSync, writeFileSync } from "node:fs";
import { open, type FileHandle } from "node:fs/promises";
import { once } from "node:events";
import { buffer } from "node:stream/consumers";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, beforeEach, describe, expect, it } from "vitest";

// The module reads DATA_DIR at import time, so the env var must be set
// before the import is evaluated.
const DATA_ROOT = mkdtempSync(join(tmpdir(), "omb-attachments-"));
process.env.OMB_DATA_DIR = join(DATA_ROOT, "data");

const {
  ATTACHMENTS_DIR,
  DEFAULT_AUDIO_RETENTION_DAYS,
  FILE_MAX_BYTES,
  IMAGE_MAX_BYTES,
  extensionForMime,
  openAttachmentStream,
  readAttachment,
  saveAttachment,
  saveImage,
  sweepExpiredAudioAttachments,
} = await import("./attachments.ts");

describe("extensionForMime", () => {
  it("maps the accepted image mimes to extensions", () => {
    expect(extensionForMime("image/png")).toBe(".png");
    expect(extensionForMime("image/jpeg")).toBe(".jpg");
    expect(extensionForMime("image/gif")).toBe(".gif");
    expect(extensionForMime("image/webp")).toBe(".webp");
    expect(extensionForMime("image/bmp")).toBe(".bmp");
    expect(extensionForMime("image/svg+xml")).toBe(".svg");
    expect(extensionForMime("image/heic")).toBe(".heic");
    expect(extensionForMime("image/heif")).toBe(".heif");
    expect(extensionForMime("image/tiff")).toBe(".tiff");
  });

  it("tolerates parameters and casing", () => {
    expect(extensionForMime("Image/PNG; charset=binary")).toBe(".png");
    expect(extensionForMime("  image/webp  ")).toBe(".webp");
  });

  it("refuses html/js, which execute in a browser", () => {
    expect(extensionForMime("text/html")).toBeNull();
    expect(extensionForMime("application/javascript")).toBeNull();
    expect(extensionForMime(undefined)).toBeNull();
  });

  it("maps ordinary chat files and audio formats", () => {
    expect(extensionForMime("application/pdf")).toBe(".pdf");
    expect(extensionForMime("text/plain")).toBe(".txt");
    expect(extensionForMime("application/octet-stream")).toBe(".bin");
    expect(extensionForMime("audio/mpeg")).toBe(".mp3");
    expect(extensionForMime("audio/wav")).toBe(".wav");
    expect(extensionForMime("audio/ogg")).toBe(".ogg");
    expect(extensionForMime("audio/opus")).toBe(".opus");
    expect(extensionForMime("audio/mp4")).toBe(".m4a");
    expect(extensionForMime("audio/x-m4a")).toBe(".m4a");
    expect(extensionForMime("audio/aac")).toBe(".aac");
    expect(extensionForMime("audio/webm")).toBe(".webm");
  });
});

describe("saveImage", () => {
  beforeEach(() => {
    rmSync(ATTACHMENTS_DIR, { recursive: true, force: true });
  });
  afterEach(() => {
    rmSync(ATTACHMENTS_DIR, { recursive: true, force: true });
  });

  it("persists bytes under the attachments dir with a generated name", () => {
    const saved = saveImage(Buffer.from("png-bytes"), "image/png");
    expect(saved.path.startsWith(ATTACHMENTS_DIR)).toBe(true);
    expect(saved.path.endsWith(".png")).toBe(true);
    expect(saved.bytes).toBe(9);
    expect(saved.mime).toBe("image/png");
    if (process.platform !== "win32") {
      expect(statSync(ATTACHMENTS_DIR).mode & 0o777).toBe(0o700);
      expect(statSync(saved.path).mode & 0o777).toBe(0o600);
    }
  });

  it("round-trips through readAttachment with the right mime", () => {
    const saved = saveImage(Buffer.from("gif!"), "image/gif");
    const name = saved.path.split(/[\\/]/).pop()!;
    const back = readAttachment(name);
    expect(back?.bytes.toString()).toBe("gif!");
    expect(back?.mime).toBe("image/gif");
  });

  it("saves a pdf as a generated .pdf path", () => {
    const saved = saveAttachment(Buffer.from("%PDF-1.4"), "application/pdf");
    expect(saved.path.endsWith(".pdf")).toBe(true);
    expect(saved.mime).toBe("application/pdf");
  });

  it.each([
    ["audio/x-m4a", ".m4a", "audio/mp4"],
    ["image/x-ms-bmp", ".bmp", "image/bmp"],
  ])("returns the stored type for the %s alias", async (alias, extension, mime) => {
    const bytes = Buffer.from("fixture");
    const saved = saveAttachment(bytes, alias);
    const name = saved.path.split(/[\\/]/).pop()!;
    expect(name.endsWith(extension)).toBe(true);
    expect(saved.mime).toBe(mime);
    expect(readAttachment(name)).toEqual({ mime, bytes });
    const download = await openAttachmentStream(name);
    expect(download?.mime).toBe(mime);
    expect(await buffer(download!.stream)).toEqual(bytes);
  });

  it("rejects unsupported mimes, empty bodies, and oversize bodies", () => {
    expect(() => saveImage(Buffer.from("x"), "text/html")).toThrow(/unsupported file type/);
    expect(saveImage(Buffer.from("<svg/>"), "image/svg+xml").path.endsWith(".svg")).toBe(true);
    expect(() => saveImage(Buffer.alloc(0), "image/png")).toThrow(/empty/);
    expect(() => saveImage(Buffer.alloc(IMAGE_MAX_BYTES + 1), "image/png")).toThrow(/exceeds/);
  });
});

describe("readAttachment name lock", () => {
  beforeEach(() => {
    rmSync(ATTACHMENTS_DIR, { recursive: true, force: true });
  });
  afterEach(() => {
    rmSync(ATTACHMENTS_DIR, { recursive: true, force: true });
  });

  it("refuses a generated document replaced by a link or an oversized file", () => {
    const first = saveAttachment(Buffer.from("first"), "text/plain");
    const second = saveAttachment(Buffer.from("second"), "text/plain");
    const name = first.path.split(/[\\/]/).pop()!;
    rmSync(first.path);
    symlinkSync(second.path, first.path);
    expect(readAttachment(name)).toBeNull();
    truncateSync(second.path, FILE_MAX_BYTES + 1);
    expect(readAttachment(second.path.split(/[\\/]/).pop()!)).toBeNull();
  });

  it("refuses traversal, dotfiles, and names the saver never writes", () => {
    expect(readAttachment("..%2F..%2Fconfig.json")).toBeNull();
    expect(readAttachment(".env")).toBeNull();
    expect(readAttachment("a/b.png")).toBeNull();
    expect(readAttachment("no-extension")).toBeNull();
    expect(readAttachment("uuid.jpeg")).toBeNull(); // saved as .jpg
  });
});

describe("streamed attachment downloads", () => {
  afterEach(() => {
    rmSync(ATTACHMENTS_DIR, { recursive: true, force: true });
  });

  it("uses the verified descriptor and caps the response at its original length", async () => {
    const body = Buffer.alloc(512 * 1024, 17);
    const { path } = saveAttachment(body, "text/plain");
    const download = await openAttachmentStream(path.slice(ATTACHMENTS_DIR.length + 1));
    expect(download).toMatchObject({ mime: "text/plain", size: body.length });
    expect(download!.stream.bytesRead).toBe(0);
    appendFileSync(path, "late append");
    renameSync(path, path + ".old");
    writeFileSync(path, "replacement");
    expect((await buffer(download!.stream)).equals(body)).toBe(true);
    expect(download!.stream.closed).toBe(true);
  });

  it("stops a cancelled read without closing another reader or loading the entire file", async () => {
    const body = Buffer.alloc(2 * 1024 * 1024, 46);
    const { path } = saveAttachment(body, "application/pdf");
    const name = path.slice(ATTACHMENTS_DIR.length + 1);
    const [slow, other] = await Promise.all([openAttachmentStream(name), openAttachmentStream(name)]);
    const reader = slow!.stream;
    await once(reader, "readable");
    expect(reader.bytesRead).toBeLessThan(body.length);
    const closed = once(reader, "close");
    reader.destroy();
    await closed;
    expect(reader.closed).toBe(true);
    expect((await buffer(other!.stream)).equals(body)).toBe(true);
  });

  it("refuses symlinks, oversized files and non-store names", async () => {
    const { path } = saveAttachment(Buffer.from("sample"), "audio/mpeg");
    symlinkSync(path, join(ATTACHMENTS_DIR, "link.mp3"));
    expect(await openAttachmentStream("link.mp3")).toBeNull();
    truncateSync(path, FILE_MAX_BYTES + 1);
    expect(await openAttachmentStream(path.slice(ATTACHMENTS_DIR.length + 1))).toBeNull();
    for (const name of ["../file", "missing.txt", "a/b.png", "uuid.jpeg", ".env"]) {
      expect(await openAttachmentStream(name)).toBeNull();
    }
  });

  it("refuses a stored name hard-linked to a file outside the attachment directory", async () => {
    const { path } = saveAttachment(Buffer.from("fixture"), "text/plain");
    const outside = join(DATA_ROOT, "outside.txt");
    writeFileSync(outside, "fixture outside the attachment directory");
    try {
      const name = "hardlink.txt";
      linkSync(outside, join(ATTACHMENTS_DIR, name));
      expect(statSync(join(ATTACHMENTS_DIR, name)).nlink).toBe(2);
      const download = await openAttachmentStream(name);
      download?.stream.destroy();
      expect(download).toBeNull();
      expect(readAttachment(path.slice(ATTACHMENTS_DIR.length + 1))?.bytes.toString()).toBe("fixture");
    } finally {
      rmSync(outside, { force: true });
    }
  });

  it.skipIf(process.platform === "win32" || process.getuid?.() === 0)("refuses an attachment through a user-owned ancestor link", async () => {
    const { path } = saveAttachment(Buffer.from("fixture"), "text/plain");
    const moved = join(DATA_ROOT, "moved-attachments");
    renameSync(ATTACHMENTS_DIR, moved);
    try {
      symlinkSync(moved, ATTACHMENTS_DIR, "dir");
      const download = await openAttachmentStream(path.slice(ATTACHMENTS_DIR.length + 1));
      download?.stream.destroy();
      expect(download).toBeNull();
    } finally {
      rmSync(moved, { recursive: true, force: true });
    }
  });

  it("refuses and closes a descriptor whose listed path changed after open", async () => {
    const { path } = saveAttachment(Buffer.from("first fixture"), "text/plain");
    const name = path.slice(ATTACHMENTS_DIR.length + 1);
    let opened: FileHandle | undefined;
    const stale = await openAttachmentStream(name, async (...args) => {
      const handle = await open(...args);
      try {
        renameSync(path, `${path}.old`);
        writeFileSync(path, "replacement");
        opened = handle;
        return handle;
      } catch (error) {
        await handle.close();
        throw error;
      }
    });

    stale?.stream.destroy();
    expect(stale).toBeNull();
    expect(opened?.fd).toBe(-1);
    const replacement = await openAttachmentStream(name);
    expect((await buffer(replacement!.stream)).toString()).toBe("replacement");
  });
});

describe("sweepExpiredAudioAttachments", () => {
  beforeEach(() => {
    rmSync(ATTACHMENTS_DIR, { recursive: true, force: true });
  });
  afterEach(() => {
    rmSync(ATTACHMENTS_DIR, { recursive: true, force: true });
  });

  it("deletes audio files older than retentionDays (default 7) while keeping recent audio and non-audio files", () => {
    expect(DEFAULT_AUDIO_RETENTION_DAYS).toBe(7);
    const now = Date.now();
    const eightDaysAgo = new Date(now - 8 * 24 * 60 * 60 * 1_000);
    const twoDaysAgo = new Date(now - 2 * 24 * 60 * 60 * 1_000);

    const oldMp3 = saveAttachment(Buffer.from("old-mp3"), "audio/mpeg");
    const oldOpus = saveAttachment(Buffer.from("old-opus"), "audio/ogg");
    const freshMp3 = saveAttachment(Buffer.from("fresh-mp3"), "audio/mpeg");
    const oldPng = saveImage(Buffer.from("old-png"), "image/png");

    utimesSync(oldMp3.path, eightDaysAgo, eightDaysAgo);
    utimesSync(oldOpus.path, eightDaysAgo, eightDaysAgo);
    utimesSync(freshMp3.path, twoDaysAgo, twoDaysAgo);
    utimesSync(oldPng.path, eightDaysAgo, eightDaysAgo);

    const dry = sweepExpiredAudioAttachments(7, { nowMs: now, dryRun: true });
    expect(dry.removedFiles).toBe(2);
    expect(existsSync(oldMp3.path)).toBe(true);

    const result = sweepExpiredAudioAttachments(7, { nowMs: now });
    expect(result.removedFiles).toBe(2);
    expect(result.freedBytes).toBe(15);
    expect(existsSync(oldMp3.path)).toBe(false);
    expect(existsSync(oldOpus.path)).toBe(false);
    expect(existsSync(freshMp3.path)).toBe(true);
    expect(existsSync(oldPng.path)).toBe(true);

    // 0 means keep forever
    utimesSync(freshMp3.path, eightDaysAgo, eightDaysAgo);
    const forever = sweepExpiredAudioAttachments(0, { nowMs: now });
    expect(forever.removedFiles).toBe(0);
    expect(existsSync(freshMp3.path)).toBe(true);
  });
});
