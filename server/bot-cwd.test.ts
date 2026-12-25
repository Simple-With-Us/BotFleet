import { mkdirSync, mkdtempSync, realpathSync, rmSync, symlinkSync, writeFileSync } from "node:fs";
import { homedir, tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { afterAll, describe, expect, it } from "vitest";

import {
  canonicalTrustedPath,
  credentialCwdDirs,
  cwdConfinementError,
  landsInCredentialDir,
  pathHazard,
  protectedCwdDirs,
  validateBotCwd,
  validateConfinedCwd,
} from "./bot-cwd.ts";

const dir = mkdtempSync(join(tmpdir(), "omb-cwd-"));
afterAll(() => rmSync(dir, { recursive: true, force: true }));

describe("validateBotCwd", () => {
  it("accepts an existing absolute directory", () => {
    expect(validateBotCwd(dir)).toEqual({ ok: true, cwd: dir });
  });

  it("treats null and empty as clearing the folder", () => {
    expect(validateBotCwd(null)).toEqual({ ok: true, cwd: null });
    expect(validateBotCwd("")).toEqual({ ok: true, cwd: null });
    expect(validateBotCwd("   ")).toEqual({ ok: true, cwd: null });
  });

  it("expands a leading ~ to the home folder", () => {
    // compare against homedir() itself: a Windows home like C:\Users\RUNNER~1
    // legitimately contains "~", so "no ~ in the output" is not a valid check
    expect(validateBotCwd("~")).toEqual({ ok: true, cwd: resolve(homedir()) });
  });

  it("rejects relative paths, files, and missing folders with a reason", () => {
    expect(validateBotCwd("relative/path")).toEqual({ ok: false, error: expect.stringMatching(/absolute/) });
    const file = join(dir, "a-file.txt");
    writeFileSync(file, "x");
    expect(validateBotCwd(file)).toEqual({ ok: false, error: expect.stringMatching(/not a folder/) });
    expect(validateBotCwd(join(dir, "nope"))).toEqual({ ok: false, error: expect.stringMatching(/doesn't exist/) });
    expect(validateBotCwd(42)).toEqual({ ok: false, error: expect.stringMatching(/path/) });
  });
});

describe("cwdConfinementError", () => {
  // a throwaway "home" so the protected list is relative to something we own
  const home = mkdtempSync(join(tmpdir(), "omb-cwd-home-"));
  const dataDir = join(home, ".botfleet");
  const workspaces = join(dataDir, "workspaces");
  const project = join(home, "code", "project");
  const nested = join(project, "src");
  const ssh = join(home, ".ssh");
  for (const folder of [join(workspaces, "bot-1"), nested, ssh, join(home, "elsewhere")]) {
    mkdirSync(folder, { recursive: true });
  }
  const confinement = { roots: [project, workspaces], protectedDirs: protectedCwdDirs(home, dataDir) };
  afterAll(() => rmSync(home, { recursive: true, force: true }));

  it("allows a granted root and anything under it", () => {
    expect(cwdConfinementError(project, confinement)).toBeNull();
    expect(cwdConfinementError(nested, confinement)).toBeNull();
  });

  it("refuses a folder nobody on the computer granted", () => {
    expect(cwdConfinementError(join(home, "elsewhere"), confinement)).toMatch(/not one this computer already shares/);
    expect(cwdConfinementError(home, confinement)).toMatch(/not one this computer already shares/);
  });

  it("refuses key stores and the data directory, while the workspaces under it are a root", () => {
    expect(cwdConfinementError(ssh, confinement)).toMatch(/keys or BotFleet/);
    expect(cwdConfinementError(dataDir, confinement)).toMatch(/keys or BotFleet/);
    expect(cwdConfinementError(join(workspaces, "bot-1"), confinement)).toBeNull();
  });

  it("keeps a protected folder refused even when the whole home folder is a root", () => {
    const wide = { roots: [home], protectedDirs: protectedCwdDirs(home, dataDir) };
    expect(cwdConfinementError(join(home, "elsewhere"), wide)).toBeNull();
    expect(cwdConfinementError(ssh, wide)).toMatch(/keys or BotFleet/);
    expect(cwdConfinementError(join(ssh, "deeper"), wide)).toMatch(/keys or BotFleet/);
    // a root that IS a protected folder loses the tie
    const tied = { roots: [ssh], protectedDirs: protectedCwdDirs(home, dataDir) };
    expect(cwdConfinementError(ssh, tied)).toMatch(/keys or BotFleet/);
  });

  it("follows a symlink inside a root before deciding", () => {
    const link = join(project, "keys");
    try {
      symlinkSync(ssh, link, "dir");
    } catch {
      return; // no symlink permission on this runner
    }
    expect(cwdConfinementError(link, confinement)).toMatch(/keys or BotFleet/);
  });

  it("validateConfinedCwd keeps clearing and plain validation intact", () => {
    expect(validateConfinedCwd(null, confinement)).toEqual({ ok: true, cwd: null });
    expect(validateConfinedCwd("", confinement)).toEqual({ ok: true, cwd: null });
    expect(validateConfinedCwd("relative", confinement)).toEqual({ ok: false, error: expect.stringMatching(/absolute/) });
    expect(validateConfinedCwd(nested, confinement)).toEqual({ ok: true, cwd: nested });
    expect(validateConfinedCwd(ssh, confinement)).toEqual({ ok: false, error: expect.stringMatching(/keys or BotFleet/) });
  });
});

describe("pathHazard", () => {
  it("reports no hazard for a path with no links", () => {
    expect(pathHazard(dir)).toBe("none");
    expect(canonicalTrustedPath(dir)).toEqual({ canonical: realpathSync(dir), hazard: "none" });
  });

  it("reports a dangling link", () => {
    const link = join(dir, "dangling-link");
    rmSync(link, { force: true });
    symlinkSync(join(dir, "gone"), link);
    expect(pathHazard(link)).toBe("dangling");
    expect(canonicalTrustedPath(link).hazard).toBe("dangling");
  });

  it("reports a live link that root does not own", () => {
    if (process.getuid?.() === 0) {
      // root owns the link, so it is a trusted link: there is nothing to
      // report.
      expect(pathHazard(dir)).toBe("none");
      return;
    }
    const target = join(dir, "rewritable-target");
    mkdirSync(target, { recursive: true });
    const link = join(dir, "rewritable-link");
    rmSync(link, { force: true });
    symlinkSync(target, link);
    expect(pathHazard(link)).toBe("untrusted");
    // The path is left as written: it is not canonicalized through a link
    // anybody can rewrite.
    expect(canonicalTrustedPath(link)).toEqual({ canonical: resolve(link), hazard: "untrusted" });
  });
});

describe("landsInCredentialDir", () => {
  it("catches a path that lands in a credential folder", () => {
    // The fixture is canonicalized: on macOS the temp folder is reached
    // through a symlink, and a path as written would not match the
    // credential folder the guard compares on its real path.
    const home = realpathSync(mkdtempSync(join(tmpdir(), "omb-cred-home-")));
    const credentials = join(home, ".ssh");
    mkdirSync(credentials, { recursive: true });
    expect(landsInCredentialDir(credentials, home)).toBe(true);
    expect(landsInCredentialDir(join(credentials, "keys"), home)).toBe(true);
    expect(landsInCredentialDir(join(home, "projects"), home)).toBe(false);
    expect(landsInCredentialDir(join(home, ".sshbox"), home)).toBe(false);
  });

  it("names the credential folders, and the data directory beside them", () => {
    const home = mkdtempSync(join(tmpdir(), "omb-cred-list-"));
    expect(credentialCwdDirs(home)).toContain(join(home, ".ssh"));
    expect(credentialCwdDirs(home)).not.toContain(join(home, "projects"));
    expect(protectedCwdDirs(home, "/srv/data")).toContain("/srv/data");
    expect(protectedCwdDirs(home, "/srv/data")).toContain(join(home, ".ssh"));
  });
});
