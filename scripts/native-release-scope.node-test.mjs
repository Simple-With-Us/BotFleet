import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import test from "node:test";
import { parse as parseYaml } from "yaml";

import {
  NATIVE_RELEASE_PATTERNS,
  isMacAppPath,
  isNativeReleasePath,
  matchesGitHubPathPattern,
} from "./ci-change-scope.mjs";

const ROOT = join(dirname(fileURLToPath(import.meta.url)), "..");
const workflow = readFileSync(join(ROOT, ".github/workflows/native-mac-release.yml"), "utf8");
const parsedWorkflow = parseYaml(workflow);

// The scope the native release answers for:  the Mac CI composition scope
// plus the release workflow's own file.  A change that makes the Mac app
// rebuild has to be able to start a release;  a change that cannot has to
// stay out of it.
const RELEASE_WORKFLOW_FILE = ".github/workflows/native-mac-release.yml";
function expectedScope(path) {
  return isMacAppPath(path) || path === RELEASE_WORKFLOW_FILE;
}

// The coalescer inside the release gate,  in its POSIX form.  It answers
// the same question as the push path filter,  because a newer main merge
// that touches the native release inputs supersedes the running release
// only when this matches.
const coalescerMatch = workflow.match(/range_touches_native\(\)\s*\{[\s\S]*?\n\s*\}/);
assert.ok(coalescerMatch, "the release gate has no range_touches_native function");
const grepMatches = [...workflow.matchAll(/grep -Eq '([^']+)'/g)];
assert.equal(grepMatches.length, 1, "the workflow must hold exactly one coalescer regex");
const COALESCER_SOURCE = grepMatches[0][1];
const coalescer = new RegExp(COALESCER_SOURCE);

// The paths Jet named,  one kind at a time:  an updater-only change,  an
// asset or shared-file-only change,  a package-only change,  the
// composition's own wiring,  and the changes that must never start a
// native release.
const POSITIVES = [
  "ios/MacApp/BotFleetMacApp.swift",
  "ios/MacUpdater/Updater.swift",
  "ios/Assets.xcassets/AppIcon.appiconset/Contents.json",
  "ios/Sources/CompanionCore/Models.swift",
  "ios/App/ThreadFactsStrip.swift",
  "ios/Package.swift",
  "ios/Package.resolved",
  "ios/BotFleet.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved",
  "ios/project.yml",
  "scripts/ci-change-scope.mjs",
  "scripts/ci-scope-diff.sh",
  "scripts/ios-assert-xcode.sh",
  "scripts/ios-ship-testflight.sh",
  "scripts/ios-fleet/shared-build.mjs",
  ".github/workflows/ci.yml",
  RELEASE_WORKFLOW_FILE,
];
const NEGATIVES = [
  "docs/architecture.md",
  "README.md",
  "ios/README.md",
  "ios/App/HomeView.swift",
  "ios/App/ThreadTabBar.swift",
  "ios/App/Assets.xcassets/Contents.json",
  "ios/Widgets/BotFleetWidgets.swift",
  "ios/Shared/CompanionSettings.swift",
  "other/Package.resolved",
  "electron/main.cjs",
  "server/index.ts",
  "mac-control/Sources/main.swift",
  "scripts/native-appcast.mjs",
];

// The boundaries around every pattern:  the same names one character away
// from matching,  and the shapes that sit just outside them.  GitHub's path
// filter only ever sees file paths,  so a directory-shaped path such as
// ios/Sources/CompanionCore is out of scope for the equivalence below:
// the glob matches it (a submodule bump reports the directory path)  while
// the composition scope asks for a path inside it.
const BOUNDARIES = [
  "ios/MacApp",
  "ios/MacApp/",
  "ios/MacAppX/main.swift",
  "ios/MacUpdater",
  "ios/MacUpdaterX/Updater.swift",
  "ios/Assets.xcassets",
  "ios/Assets.xcassetsX/Contents.json",
  "ios/Sources",
  "ios/Sources/CompanionCoreX/Foo.swift",
  "ios/App/ThreadFactsStrip.swift",
  "ios/App/ThreadFactsStrip.swift.bak",
  "ios/App/ThreadFactsStrip.swift/nested.swift",
  "ios/App/ThreadFactsStrip.swif",
  "ios/Package.swift",
  "ios/Package.swift.bak",
  "ios/Package.resolved.bak",
  "ios/a/b/c/Package.resolved",
  "ios/project.yml",
  "ios/project.yaml",
  "scripts/ci-change-scope.mjs",
  "scripts/ci-change-scope.mjs.bak",
  "scripts/ci-scope-diff.sh",
  "scripts/ios-",
  "scripts/iosx",
  "scripts/ios-assert-xcode.sh",
  ".github/workflows/ci.yml",
  ".github/workflows/ci.yaml",
  ".github/workflows/other.yml",
  ".github/workflows/native-mac-release.yml",
];

function repoFiles() {
  const result = spawnSync("git", ["ls-files"], {
    cwd: ROOT,
    encoding: "utf8",
    maxBuffer: 64 * 1024 * 1024,
  });
  if (result.status !== 0) return [];
  return result.stdout.split("\n").map((line) => line.trim()).filter(Boolean);
}

const corpus = [...POSITIVES, ...NEGATIVES, ...BOUNDARIES, ...repoFiles()];

test("the release path filter is the native release scope, exactly", () => {
  assert.deepEqual(parsedWorkflow.on.push.paths, [...NATIVE_RELEASE_PATTERNS]);
  assert.deepEqual(parsedWorkflow.on.push.branches, ["main"]);
});

test("the path filter patterns match the way GitHub matches them", () => {
  assert.equal(matchesGitHubPathPattern("ios/MacApp/main.swift", "ios/MacApp/**"), true);
  assert.equal(matchesGitHubPathPattern("ios/MacApp/main.swift", "ios/*/**"), true);
  assert.equal(matchesGitHubPathPattern("ios/a/b/main.swift", "ios/*/**"), true);
  assert.equal(matchesGitHubPathPattern("ios/a/b/main.swift", "ios/*/main.swift"), false);
  assert.equal(matchesGitHubPathPattern("ios/MacApp/main.swift", "ios/**"), true);
  assert.equal(matchesGitHubPathPattern("ios/Package.resolved", "ios/**/Package.resolved"), true);
  assert.equal(matchesGitHubPathPattern("ios/a/b/Package.resolved", "ios/**/Package.resolved"), true);
  assert.equal(matchesGitHubPathPattern("ios/a/b/Package.resolved", "ios/*/Package.resolved"), false);
});

test("every native release input starts a release and nothing else does", () => {
  for (const path of POSITIVES) {
    assert.equal(isNativeReleasePath(path), true, `expected a release trigger: ${path}`);
    assert.equal(expectedScope(path), true, `expected the composition scope: ${path}`);
  }
  for (const path of NEGATIVES) {
    assert.equal(isNativeReleasePath(path), false, `expected no release trigger: ${path}`);
    assert.equal(expectedScope(path), false, `expected outside the composition scope: ${path}`);
  }
});

test("the release scope covers every Mac CI composition input", () => {
  // No composition input may be missing:  a change that makes the Mac app
  // rebuild has to be able to start a release,  or the native build that
  // ships is stale.
  const missing = corpus.filter((path) => expectedScope(path) && !isNativeReleasePath(path));
  assert.deepEqual(missing, [], "a composition input would not start a release");
  // The release scope is the composition scope plus the release workflow's
  // own file,  plus the whole ios/Sources tree the C-86 lesson (BF-2486)
  // recorded.  Those two are the only paths allowed to start a release
  // without being a composition input,  and every one of them is named
  // here so a future widening has to be a decision.
  const extra = corpus.filter((path) => isNativeReleasePath(path) && !expectedScope(path));
  for (const path of extra) {
    assert.ok(
      path === RELEASE_WORKFLOW_FILE || path.startsWith("ios/Sources/"),
      `unexpected extra release trigger: ${path}`,
    );
  }
});

test("the coalescer regex answers the same question as the path filter", () => {
  for (const path of corpus) {
    assert.equal(
      coalescer.test(path),
      isNativeReleasePath(path),
      `the coalescer regex and the path filter disagree about ${path}`,
    );
  }
});

test("grep itself agrees with the coalescer regex", () => {
  const directory = mkdtempSync(join(tmpdir(), "native-release-scope-"));
  const file = join(directory, "corpus.txt");
  try {
    writeFileSync(file, corpus.join("\n") + "\n");
    const result = spawnSync("grep", ["-E", COALESCER_SOURCE, file], { encoding: "utf8" });
    assert.equal(result.status, 0, "grep found no match in the corpus");
    const matched = new Set(result.stdout.split("\n").map((line) => line.trim()).filter(Boolean));
    const expected = new Set(corpus.filter((path) => isNativeReleasePath(path)));
    assert.deepEqual([...matched].sort(), [...expected].sort());
  } finally {
    rmSync(directory, { recursive: true, force: true });
  }
});

test("the gate still releases the pinned commit and still coalesces on the same scope", () => {
  const gate = parsedWorkflow.jobs.gate;
  const wait = gate.steps.find((step) => step.name === "Wait for the pinned commit to pass and for newer merges to settle");
  assert.ok(wait, "the gate has no waiting step");
  assert.equal(wait.if, "${{ github.event_name == 'push' }}");
  assert.equal(wait.env.PINNED_SHA, "${{ github.sha }}");
  // The exact-head contract:  the release waits for the pinned SHA's own
  // required checks,  and a newer head only supersedes it when its own
  // checks passed,  the range touches the native scope and its own
  // release run is waiting.
  assert.match(wait.run, /checks_state "\$PINNED_SHA"/);
  assert.match(wait.run, /range_touches_native "\$PINNED_SHA" "\$head"/);
  assert.match(wait.run, /release_run_waiting "\$head"/);
  assert.match(wait.run, /"passing"/);
});

test("the manual dispatch backstop and the retired Electron path stay untouched", () => {
  assert.ok(parsedWorkflow.on.workflow_dispatch, "the manual dispatch backstop is gone");
  assert.ok(parsedWorkflow.on.workflow_dispatch.inputs, "the dispatch inputs are gone");
  for (const path of ["electron/main.cjs", "electron/package.json", "server/index.ts"]) {
    assert.equal(isNativeReleasePath(path), false, `${path} must not start a native release`);
  }
});
