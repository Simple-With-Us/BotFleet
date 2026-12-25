// The real thing, not an injected errno.
//
// Codex's review of the working-folder repair was right that injecting
// `error.code = "ENOENT"` proves the wording but not the diagnosis: the
// point of the fix is that Node's ENOENT is ambiguous, and only a REAL spawn
// can show which of the two failures actually happened.
//
// These cases spawn for real: a working executable with a folder that is not
// there, and a folder that is there with an executable that is not. Both
// come back as ENOENT. Only the working folder check tells them apart.
import { describe, expect, it } from "vitest";
import { spawn } from "node:child_process";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

import { describeSpawnFailure } from "./procs.ts";

/** Spawn for real and hand back the error the child produced. */
function spawnError(command: string, args: string[], cwd: string): Promise<NodeJS.ErrnoException> {
  return new Promise((resolve, reject) => {
    const child = spawn(command, args, { cwd, stdio: ["ignore", "ignore", "ignore"] });
    child.on("error", (err) => resolve(err as NodeJS.ErrnoException));
    child.on("close", () => resolve(new Error("spawn did not fail") as NodeJS.ErrnoException));
    setTimeout(() => reject(new Error("spawn produced neither an error nor a close")), 10_000);
  });
}

describe("describeSpawnFailure against a real spawn", () => {
  it("names the missing folder when the executable is fine and the folder is gone", async () => {
    const missing = join(tmpdir(), "botfleet-real-absent-folder");
    rmSync(missing, { recursive: true, force: true });
    // The executable really exists (this very node), the folder really does not.
    const err = await spawnError(process.execPath, ["-e", "0"], missing);
    expect(err.code).toBe("ENOENT");

    const failure = describeSpawnFailure(err, "node", missing);
    expect(failure.message).toContain(missing);
    expect(failure.message).not.toContain("isn't installed");
    // The CLI is installed: an Install prompt would fail exactly the same way.
    expect(failure.setup).toBe(false);
  });

  it("calls it a missing CLI when the folder is fine and the executable is gone", async () => {
    const here = mkdtempSync(join(tmpdir(), "botfleet-real-present-folder-"));
    try {
      const err = await spawnError(join(here, "no-such-cli"), [], here);
      expect(err.code).toBe("ENOENT");

      const failure = describeSpawnFailure(err, "no-such-cli", here);
      expect(failure.message).toContain("isn't installed");
      expect(failure.setup).toBe(true);
    } finally {
      rmSync(here, { recursive: true, force: true });
    }
  });
});
