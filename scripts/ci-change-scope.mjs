import { readFileSync, realpathSync } from "node:fs";
import { fileURLToPath } from "node:url";

const ROOT_DOCUMENTS = new Set([
  "AGENTS.md",
  "CODE_OF_CONDUCT.md",
  "CONTRIBUTING.md",
  "README.md",
  "SECURITY.md",
]);

const FULL_CI_DOCUMENTS = new Set(["docs/secrets.md"]);

// Code checked in under docs/ (for example the plugin examples) is still
// code.  It must take the full CI path, not the documentation fast path.
const DOCS_CODE_SUFFIXES = [
  ".mjs",
  ".cjs",
  ".js",
  ".mts",
  ".cts",
  ".ts",
  ".tsx",
  ".jsx",
  ".html",
  ".htm",
  ".sh",
  ".bash",
  ".zsh",
  ".py",
];

function isDocsCodePath(path) {
  return path.startsWith("docs/") && DOCS_CODE_SUFFIXES.some((suffix) => path.endsWith(suffix));
}

export function isDocumentationPath(path) {
  const marketingMarkdown = path.startsWith("marketing/") && path.endsWith(".md");
  return (
    !FULL_CI_DOCUMENTS.has(path) &&
    !isDocsCodePath(path) &&
    (ROOT_DOCUMENTS.has(path) || path.startsWith("docs/") || marketingMarkdown)
  );
}

// Per-area path filters feeding the expensive jobs' own `if` gates (mirrors
// the docs_only fast path already honoured inside those jobs).  Each area
// also mixes in .github/workflows/ci.yml where a workflow edit could change
// that job's own definition -- see the `ios` note below for why the others
// don't need it too: their steps live in dedicated scripts this classifier
// already tracks (scripts/prepare-*.mjs, scripts/package-*), so a change to
// just the job's YAML wiring with no script change is rare and low-cost.
export function isIosPath(path) {
  // ci.yml is the only place the `ios` job is defined -- the mac packaging
  // gate lives in its own workflow file -- so a workflow edit here can
  // change the job itself, not just build scripts.
  // The required check replays this classifier and scripts/ci-ios-gate.mjs.
  // Those files are iOS paths so a change to the proof cannot take the skip
  // path and approve itself.  scripts/ci-scope-diff.sh is the third one:  it
  // computes the changed-path list every workflow now reads,  so a pull
  // request that edits only the script could otherwise narrow its own scope
  // and skip the build it was supposed to trigger.
  return (
    path === ".github/workflows/ci.yml" ||
    path === "scripts/ci-change-scope.mjs" ||
    path === "scripts/ci-ios-gate.mjs" ||
    path === "scripts/ci-scope-diff.sh" ||
    path.startsWith("ios/") ||
    path.startsWith("scripts/ios-")
  );
}

export function isPackagingPath(path) {
  return (
    path === "electron-builder.yml" ||
    path === "package.json" ||
    path === "pnpm-lock.yaml" ||
    path.startsWith("electron/") ||
    path.startsWith("native/") ||
    path.startsWith("third_party/") ||
    path.startsWith("scripts/prepare-") ||
    path.startsWith("scripts/package-")
  );
}

/** The Mac app composition compiles in its own ci.yml job (mac-native-build,
 * BF-2628).  Its sources and xcodegen inputs are tracked so a wiring change
 * triggers exactly that job, and the classifier itself is a member:  an edit
 * that narrows the classification must not take the new job's skip path.
 */
export function isMacAppPath(path) {
  return (
    path.startsWith("ios/MacApp/") ||
    path.startsWith("ios/MacUpdater/") ||
    // Only AnimatedWebPAvatar.swift is compiled from Shared into
    // BotFleetMac (project.yml names the file, not the directory), so only
    // that file is a Mac composition input; the other Shared files are
    // iOS-only and must not trigger the Mac build or a native release.
    path === "ios/Shared/AnimatedWebPAvatar.swift" || path.startsWith("ios/Shared/AnimatedWebPAvatar.swift/") ||
    path.startsWith("ios/Assets.xcassets/") ||
    path.startsWith("ios/Sources/CompanionCore/") ||
    // ThreadFactsStrip lives under App/ but project.yml compiles it into
    // BotFleetMac too, so it is a Mac composition input.
    path === "ios/App/ThreadFactsStrip.swift" || path.startsWith("ios/App/ThreadFactsStrip.swift/") ||
    path === "ios/Package.swift" ||
    (path.startsWith("ios/") && path.endsWith("/Package.resolved")) ||
    path === "ios/project.yml" ||
    path === "scripts/ci-change-scope.mjs" ||
    path === "scripts/ci-scope-diff.sh" ||
    path === ".github/workflows/ci.yml" ||
    path.startsWith("scripts/ios-")
  );
}

/** The Mac pre-merge packaging gate (scripts/mac-package-gate.mjs) reuses
 * `isPackagingPath` and widens it.  Kept separate from `isPackagingPath` so a
 * widening only affects the gate, never the ci.yml jobs that consume the
 * shared classifier — this only needs to be additive.
 *
 * `mac-package-gate.yml` itself is intentionally absent.  Unlike `ios`, whose
 * job lives inside ci.yml so a workflow edit can change that job, this gate's
 * logic lives in scripts/mac-package-gate.mjs, which IS tracked here and is
 * unit-tested on every run.  Rewiring the gate's own YAML should not cost a
 * macOS runner.
 */
/**
 * The native release inputs, as GitHub path filter patterns.
 *
 * The native Mac release starts on a main merge that touches these paths,
 * and the coalescer inside the release gate asks the same question when it
 * decides whether a newer head supersedes a running release.  Two matchers
 * that answer it differently would let two releases run for one tree, so
 * the answer lives here once:  this list is the scope, isNativeReleasePath
 * is the predicate,  and the workflow's own path filter and its coalescer
 * regex are checked against it by scripts/native-release-scope.node-test.mjs.
 *
 * The scope is the Mac CI composition scope (isMacAppPath) plus this
 * workflow's own file:  a change that makes the Mac app rebuild has to be
 * able to start a release,  and a change that cannot must not.
 */
export const NATIVE_RELEASE_PATTERNS = [
  "ios/MacApp/**",
  "ios/MacUpdater/**",
  "ios/Assets.xcassets/**",
  "ios/Sources/**",
  // ThreadFactsStrip lives under App/ but project.yml compiles it into
  // BotFleetMac too, so it is a Mac composition input.
  "ios/App/ThreadFactsStrip.swift",
  "ios/App/ThreadFactsStrip.swift/**",
  // AnimatedWebPAvatar lives under Shared/ but project.yml compiles
  // it into BotFleetMac too, so it is a Mac composition input.
  "ios/Shared/AnimatedWebPAvatar.swift",
  "ios/Shared/AnimatedWebPAvatar.swift/**",
  // The local package manifest and its resolution files are the
  // CompanionCore inputs;  a change to either changes the Mac binary.
  "ios/Package.swift",
  "ios/**/Package.resolved",
  "ios/project.yml",
  // The composition's own wiring,  including the classifier itself.
  "scripts/ci-change-scope.mjs",
  "scripts/ci-scope-diff.sh",
  "scripts/ios-**",
  ".github/workflows/ci.yml",
  ".github/workflows/native-mac-release.yml",
];

/**
 * A GitHub path filter pattern,  matched the way GitHub matches it:  `*`
 * stops at a slash,  `**` crosses one,  and `?` is a single character that
 * is not a slash.  The path filters in a workflow are the only place this
 * vocabulary exists,  so the release scope has to speak it too.
 */
export function matchesGitHubPathPattern(path, pattern) {
  let source = "";
  let index = 0;
  while (index < pattern.length) {
    const character = pattern[index];
    if (character === "*") {
      if (pattern[index + 1] === "*") {
        index += 2;
        if (pattern[index] === "/") {
          // "**/" matches zero or more whole path segments.
          index += 1;
          source += "(?:[^/]+/)*";
        } else {
          source += ".*";
        }
      } else {
        source += "[^/]*";
        index += 1;
      }
      continue;
    }
    if (character === "?") {
      source += "[^/]";
      index += 1;
      continue;
    }
    source += character.replace(/[.+^${}()|[\]\\]/g, "\\$&");
    index += 1;
  }
  return new RegExp(`^${source}$`).test(path);
}

/** Does this path touch the native release inputs? */
export function isNativeReleasePath(path) {
  return NATIVE_RELEASE_PATTERNS.some((pattern) => matchesGitHubPathPattern(path, pattern));
}

export function isMacPackagingPath(path) {
  return (
    isPackagingPath(path) ||
    path.startsWith("mac-control/") ||
    // The post-merge build this gate pre-empts.  Changing it changes what the
    // Mac updater consumes, so it deserves the same pre-merge proof.
    path === ".github/workflows/mac-commit-build.yml" ||
    path === "scripts/mac-package-gate.mjs"
  );
}

export function classifyCIPaths(paths) {
  const changedPaths = paths.filter(Boolean);
  const hasChanges = changedPaths.length > 0;
  // Fail-closed the same way docsOnly already does: with no changed-path
  // information (an empty list, exactly the fallback the workflow's own
  // schedule/dispatch and missing-base-SHA branches also use) every area is
  // "changed" and the full job runs, rather than every area silently
  // skipping its expensive steps.
  return {
    changedCount: changedPaths.length,
    docsOnly: hasChanges && changedPaths.every(isDocumentationPath),
    iosChanged: !hasChanges || changedPaths.some(isIosPath),
    macAppChanged: !hasChanges || changedPaths.some(isMacAppPath),
    packagingChanged: !hasChanges || changedPaths.some(isPackagingPath),
  };
}

function main() {
  const paths = readFileSync(0)
    .toString("utf8")
    .split("\0")
    .filter(Boolean);
  const result = classifyCIPaths(paths);

  // This output is appended directly to GITHUB_OUTPUT.  Never echo a changed
  // filename here because pull requests control those bytes.
  process.stdout.write(
    `docs_only=${result.docsOnly}\n` +
      `changed_count=${result.changedCount}\n` +
      `ios_changed=${result.iosChanged}\n` +
      `mac_app_changed=${result.macAppChanged}\n` +
      `packaging_changed=${result.packagingChanged}\n`,
  );
}

// Compare physical paths.  Node's ESM loader realpaths the entry module, so an
// invocation through a symlinked directory (macOS /var -> /private/var) never
// matches process.argv[1] when compared as text.
function isEntryModule() {
  try {
    return realpathSync(process.argv[1]) === realpathSync(fileURLToPath(import.meta.url));
  } catch {
    return false;
  }
}

if (isEntryModule()) {
  main();
}
