// Atomic publication for the private files exchanged by the placement fixture.
import { closeSync, openSync, renameSync, rmSync, writeFileSync } from "node:fs";
import { randomUUID } from "node:crypto";

/** Write a complete owner-only sibling before making it visible at `path`. */
export function writePlacementFixtureFile(
  path: string,
  contents: string,
  beforePublish?: () => void,
): void {
  const temporaryPath = `${path}.tmp-${process.pid}-${randomUUID()}`;
  // Only the creator may clean this path up. An exclusive open failure
  // means we never owned the sibling.
  const descriptor = openSync(temporaryPath, "wx", 0o600);
  try {
    try {
      writeFileSync(descriptor, contents, "utf8");
    } finally {
      closeSync(descriptor);
    }
    beforePublish?.();
    renameSync(temporaryPath, path);
  } catch (error) {
    rmSync(temporaryPath, { force: true });
    throw error;
  }
}
