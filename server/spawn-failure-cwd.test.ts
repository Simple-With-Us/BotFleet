import { describe, expect, it } from "vitest";
import { chmodSync, mkdtempSync, mkdirSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

import { describeSpawnFailure, missingWorkingFolder } from "./procs.ts";

/**
 * The three engines whose launchers failed on the Hetzner server. The
 * diagnosis is per CLI, because the message names the CLI: a reader has to
 * be told WHICH launcher could not start, and a fix has to cover all three.
 *
 * What these cases pin down: Node reports ENOENT for a `cwd` that does not
 * exist with the same code it reports for a binary that does not exist. The
 * two are indistinguishable from the errno alone, so the diagnosis checks
 * the working folder and names a missing folder as a missing folder. Before
 * the fix, every one of these three reported "isn't installed, or isn't on
 * this app's PATH" — a false statement about a CLI that was installed and
 * working, on a server where all three run.
 */
const ENGINES = [
  { label: "muse-code-acp", cli: "muse-code-acp" },
  { label: "grok", cli: "grok" },
  { label: "dsh", cli: "dsh" },
] as const;

function enoent(): NodeJS.ErrnoException {
  const error = new Error("spawn ENOENT") as NodeJS.ErrnoException;
  error.code = "ENOENT";
  return error;
}

describe("describeSpawnFailure: a missing working folder is not a missing CLI", () => {
  for (const { label, cli } of ENGINES) {
    it(`names the missing folder for ${label}, and does not claim the CLI is absent`, () => {
      const missing = join(tmpdir(), `botfleet-absent-folder-${label}`);
      const failure = describeSpawnFailure(enoent(), cli, missing);

      expect(failure.message).toContain(missing);
      expect(failure.message).toContain(cli);
      expect(failure.message).not.toContain("isn't installed");
      expect(failure.message).not.toContain("isn't on this app's PATH");
    });

    it(`does not offer an install for ${label} when only the folder is missing`, () => {
      const missing = join(tmpdir(), `botfleet-absent-folder-${label}`);
      // The CLI is installed; the folder is not. An "Install" prompt would
      // fail the same way, so the failure is not a setup problem.
      expect(describeSpawnFailure(enoent(), cli, missing).setup).toBe(false);
    });

    it(`still calls ${label} a setup problem when the CLI itself is absent`, () => {
      const failure = describeSpawnFailure(enoent(), cli, null);
      expect(failure.message).toContain("isn't installed");
      expect(failure.setup).toBe(true);
    });

    it(`still calls ${label} a setup problem when the folder exists and the CLI does not`, () => {
      const existing = mkdtempSync(join(tmpdir(), "botfleet-present-folder-"));
      try {
        const failure = describeSpawnFailure(enoent(), cli, existing);
        expect(failure.message).toContain("isn't installed");
        expect(failure.setup).toBe(true);
      } finally {
        rmSync(existing, { recursive: true, force: true });
      }
    });
  }
});

describe("missingWorkingFolder", () => {
  it("names a folder that does not exist", () => {
    const missing = join(tmpdir(), "botfleet-definitely-not-here");
    expect(missingWorkingFolder(missing)).toBe(missing);
  });

  it("returns null for a folder that is there", () => {
    const existing = mkdtempSync(join(tmpdir(), "botfleet-here-"));
    try {
      expect(missingWorkingFolder(existing)).toBeNull();
    } finally {
      rmSync(existing, { recursive: true, force: true });
    }
  });

  it("names a path that is a file, not a folder", () => {
    const existing = mkdtempSync(join(tmpdir(), "botfleet-file-"));
    const asFile = join(existing, "a-file");
    mkdirSync(existing, { recursive: true });
    // A plain file where a folder is expected cannot be entered either.
    writeFileSync(asFile, "x");
    try {
      expect(missingWorkingFolder(asFile)).toBe(asFile);
    } finally {
      rmSync(existing, { recursive: true, force: true });
    }
  });

  it("returns null when there is no folder to check", () => {
    expect(missingWorkingFolder(null)).toBeNull();
    expect(missingWorkingFolder(undefined)).toBeNull();
  });
});

describe("describeSpawnFailure: the other codes keep their meaning", () => {
  it("calls a non-executable CLI a setup problem", () => {
    const error = new Error("spawn EACCES") as NodeJS.ErrnoException;
    error.code = "EACCES";
    const failure = describeSpawnFailure(error, "grok", null);
    expect(failure.message).toContain("isn't executable");
    expect(failure.setup).toBe(true);
  });

  it("does not call an unknown failure a setup problem", () => {
    const error = new Error("spawn EAGAIN") as NodeJS.ErrnoException;
    error.code = "EAGAIN";
    const failure = describeSpawnFailure(error, "grok", null);
    expect(failure.setup).toBe(false);
  });
});

describe.skipIf(process.platform === "win32")("describeSpawnFailure: a folder that cannot be entered is not a missing CLI", () => {
  it("names a folder with no search permission instead of blaming the CLI", () => {
    // Mode 0600: the directory entry can be stat-ed, so the folder looks
    // like a directory, but it carries no search permission, so a child
    // process cannot enter it and the spawn fails with EACCES.
    const folder = mkdtempSync(join(tmpdir(), "botfleet-unsearchable-"));
    chmodSync(folder, 0o600);
    try {
      const error = new Error("spawn EACCES") as NodeJS.ErrnoException;
      error.code = "EACCES";
      const failure = describeSpawnFailure(error, "grok", folder);

      expect(failure.message).toContain(folder);
      expect(failure.message).not.toContain("isn't executable");
      expect(failure.setup).toBe(false);
      expect(failure.permanent).toBe(true);
    } finally {
      chmodSync(folder, 0o700);
      rmSync(folder, { recursive: true, force: true });
    }
  });

});

describe("describeSpawnFailure: a folder that can be entered", () => {
  it("still treats a folder that can be entered as usable", () => {
    const folder = mkdtempSync(join(tmpdir(), "botfleet-searchable-"));
    try {
      expect(missingWorkingFolder(folder)).toBeNull();
    } finally {
      rmSync(folder, { recursive: true, force: true });
    }
  });
});
