// The native app against the sidecar's allowlist.
//
// The allowlist in routes.ts is default-deny, so a control the app offers
// before anyone adds its route here does not fail in review.  It fails in the
// person's hand, every time, with "no route" or "can only be changed in
// BotFleet on your computer".  That happened twice running: #323 narrowed the
// profile fields, then #709 put the controls back without touching the list;
// and the voice-recording playback and review calls shipped with no route.
//
// This reads the Swift client as text, because the two sides are written in
// different languages and nothing else ties them together.  It checks the
// part a script can: every route the client builds is on the list, and every
// field a profile save can carry is either on the list or deliberately not
// sent.  It cannot check a field's VALUE (the harness decides those, see
// proxy.test.ts) or a screen's wording.
import { readdirSync, readFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import { describe, expect, it } from "vitest";

import { bypassCoverageNote } from "../../shared/bypass-coverage.ts";
import { CODE_FILE_EXTENSIONS } from "../../shared/code-file.ts";
import { COMPANION_PROFILE_PATCH_FIELDS as sharedProfileFields } from "../../shared/cross-platform-profile-settings.ts";
import { COMPANION_PROFILE_PATCH_FIELDS, denyReason } from "../src/routes.ts";

const HERE = dirname(fileURLToPath(import.meta.url));
const CLIENT_DIR = join(HERE, "..", "..", "ios", "Sources", "CompanionCore");
const read = (file: string) => readFileSync(join(CLIENT_DIR, file), "utf8");

/** Every request the client builds with a literal method and path, with each
 * `\(interpolation)` standing in as a plain id so the path can be matched. */
function clientRoutes(): Array<{ method: string; path: string }> {
  const source = read("Client.swift");
  const found = new Map<string, { method: string; path: string }>();
  for (const call of source.matchAll(/makeRequest\(\s*"(GET|POST|PATCH|PUT|DELETE)",\s*"((?:[^"\\]|\\.)*)"/g)) {
    const path = call[2].replace(/\\\([^)]*\)/g, "1");
    found.set(`${call[1]} ${path}`, { method: call[1], path });
  }
  return [...found.values()];
}

describe("the native client against the allowlist", () => {
  it("offers the same inert source file extensions as the harness", () => {
    const declaration = read("ChatAttachments.swift").match(/let sourceExtensions: Set<String> = \[([^\]]+)\]/);
    expect(declaration).not.toBeNull();
    const extensions = [...(declaration?.[1] ?? "").matchAll(/"([^"]+)"/g)].map((match) => "." + match[1]);
    expect(extensions.sort()).toEqual([...CODE_FILE_EXTENSIONS].sort());
  });

  it("finds the routes it is meant to check", () => {
    // A guard that matched nothing would pass forever.
    const routes = clientRoutes();
    expect(routes.length).toBeGreaterThan(40);
    expect(routes).toContainEqual({ method: "PATCH", path: "/api/bots/1/profile" });
    expect(routes).toContainEqual({ method: "GET", path: "/api/threads/1/messages/1/recording" });
  });

  it("confines the paired text-file send to a native Mac and permits every other phone route", () => {
    const refused = clientRoutes()
      .map((route) => ({ route, denial: denyReason({ ...route, authenticated: true }) }))
      .filter(({ denial }) => denial !== null)
      .map(({ route, denial }) => `${route.method} ${route.path} -> ${denial!.status} ${denial!.error}`);
    // Older and hosted servers must reject this endpoint. A generic message
    // POST could silently discard the file and dispatch only its caption.
    expect(refused).toEqual([
      "POST /api/bots/1/send-text-file -> 404 no route: POST /api/bots/1/send-text-file",
    ]);
    expect(read("NativeCompanionServer.swift")).toContain('case ("bots", "send-text-file"): return .sendTextFile(id)');
    expect(read("Client.swift")).toContain("supportsNativeTextFileSend");
  });

  it("keeps the proxy, shared settings, Swift settings and phone patch fields in sync", () => {
    const source = read("Models.swift");
    const patch = source.slice(source.indexOf("public struct BotProfilePatch"));
    const keys = patch.match(/private enum CodingKeys: String, CodingKey \{\s*case ([^\n]+)/)?.[1];
    expect(keys, "BotProfilePatch.CodingKeys").toBeTruthy();
    const sendable = keys!.split(",").map((key) => key.trim());
    expect(sendable.length).toBeGreaterThan(10);

    // `section` is declared and never sent by any screen.  Anything else the
    // type can carry must be on the list, so the compiler, not a reviewer,
    // is what stops the sheet asking for a field that will be refused.
    const allowed = new Set<string>(COMPANION_PROFILE_PATCH_FIELDS);
    expect(allowed.has("section")).toBe(false);
    expect(new Set(sendable.filter((key) => key !== "section"))).toEqual(allowed);
    expect(new Set(sharedProfileFields)).toEqual(allowed);

    const swiftList = read("CrossPlatformProfileSettings.swift")
      .match(/\bcompanionPatchFields:\s*Set<String>\s*=\s*\[([^\]]+)\]/)?.[1];
    expect(swiftList, "CrossPlatformProfileSettings.companionPatchFields").toBeTruthy();
    const fields = Array.from(swiftList!.matchAll(/"(\w+)"/g), (match) => match[1]);
    expect(new Set(fields)).toEqual(allowed);
  });
});

describe("the routes only the Mac window builds", () => {
  // The team library, the file exports and the side question remain
  // computer-only. The shared transport takes a path but the paired phone
  // builds none of these calls.
  const macFiles = [
    "LocalSkillFolderReceipt.swift",
    "MacConversationSteps.swift",
    "MacFileExports.swift",
    "MacResourceTriggers.swift",
    "MacRoutineCancellation.swift",
    "MacTeamImport.swift",
    "MacWebhooks.swift",
    "SideQuestion.swift",
  ];

  /** Whether a Swift source is wrapped, whole, in a macOS-only condition. */
  const compiledOnMacOnly = (source: string) =>
    source.startsWith("#if os(macOS)\n") && source.trimEnd().endsWith("#endif");

  /** Every route a Mac-only file builds, read the way `clientRoutes()` does. */
  const macOnlyRoutes = (file: string) => {
    const found = new Map<string, { method: string; path: string }>();
    for (const call of read(file).matchAll(/computerRoute\(\s*"(GET|POST|PATCH|PUT|DELETE)",\s*"((?:[^"\\]|\\.)*)"/g)) {
      const path = call[2].replace(/\\\([^)]*\)/g, "1");
      found.set(`${call[1]} ${path}`, { method: call[1], path });
    }
    return [...found.values()];
  };

  it("are written in files the phone does not compile", () => {
    for (const file of macFiles) expect(compiledOnMacOnly(read(file)), file).toBe(true);
  });

  it("are routes the sidecar refuses the phone", () => {
    // A guard that matched nothing would pass forever.
    const routes = macFiles.flatMap(macOnlyRoutes);
    expect(routes).toEqual(expect.arrayContaining([
      { method: "POST", path: "/api/bots/1/skills" },
      { method: "GET", path: "/api/threads/1/events" },
      { method: "GET", path: "/api/threads/1/items/1/io" },
      { method: "POST", path: "/api/teams/export" },
      { method: "GET", path: "/api/transcripts/export" },
      { method: "POST", path: "/api/teams/preview" },
      { method: "GET", path: "/api/teams/scout" },
      { method: "GET", path: "/api/teams/scout/directory" },
      { method: "POST", path: "/api/teams/import" },
      { method: "POST", path: "/api/routine-runs/1/cancel-selected" },
    ]));
    for (const route of routes) {
      expect(denyReason({ ...route, authenticated: true }), `${route.method} ${route.path}`).not.toBeNull();
    }
  });

  it("reach the harness from no file the phone compiles", () => {
    // Every caller of the computer-only transport outside the client itself
    // is in a macOS-only file, in each tree the phone builds.  `Shared` is
    // compiled into the iOS app and its widget by ios/project.yml.
    const trees = ["Sources/CompanionCore", "App", "Widgets", "Shared"];
    const callers = trees.flatMap((tree) =>
      readdirSync(join(HERE, "..", "..", "ios", tree))
        // The client declares the transport;  it calls it nowhere.
        .filter((file) => file.endsWith(".swift") && file !== "Client.swift")
        .map((file) => ({ file, source: readFileSync(join(HERE, "..", "..", "ios", tree, file), "utf8") }))
        .filter(({ source }) => source.includes("computerRoute("))
        .map(({ file, source }) => ({ file, macOnly: compiledOnMacOnly(source) })),
    );
    expect(callers).toEqual(macFiles.map((file) => ({ file, macOnly: true })));
  });
});

describe("the native app's copies of what the desktop decides", () => {
  // Two lists the phone cannot import, because they are written in the other
  // language.  Each is copied once, and these fail when the copy drifts.
  it("warns about the same models before a bypass as the desktop does", () => {
    const desktop = readFileSync(join(HERE, "..", "..", "shared", "model-safety.ts"), "utf8");
    const desktopBlock = desktop.match(/const HIGH_RISK_PATTERNS[^=]*= \[([\s\S]*?)\n\];/)?.[1] ?? "";
    const desktopPatterns = [...desktopBlock.matchAll(/^\s*\/(.+)\/i,\s*$/gm)].map((match) => match[1]);

    const swift = read("BotExecutionPolicy.swift");
    const swiftBlock = swift.match(/static let highRiskPatterns: \[String\] = \[([\s\S]*?)\n    \]/)?.[1] ?? "";
    const swiftPatterns = [...swiftBlock.matchAll(/#"(.+)"#/g)].map((match) => match[1]);

    expect(desktopPatterns.length).toBeGreaterThan(8);
    expect(swiftPatterns).toEqual(desktopPatterns);
  });

  it("says the same thing as the desktop where Bypass Permissions does not simply work", () => {
    const swift = read("BotExecutionPolicy.swift");
    for (const coverage of ["native", "none"] as const) {
      const note = bypassCoverageNote(coverage)!;
      // The Swift source spells a no-break space as an escape.
      const asSwift = note.replaceAll("\u00A0", "\\u{00A0}");
      expect(swift, coverage).toContain(`"${asSwift}"`);
    }
    // The wire names the phone decodes are the ones the computer sends.
    expect(swift).toMatch(/case asks\s+case native\s+case none/);
  });
});
