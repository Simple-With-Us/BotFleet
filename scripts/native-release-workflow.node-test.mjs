import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { createHash, generateKeyPairSync, sign } from "node:crypto";
import { mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import test from "node:test";
import { parse as parseYaml } from "yaml";
import { z } from "zod";
import { generateAppcast } from "./native-appcast.mjs";

import { assertFreshNativeBuild, nativeBuildPlan } from "./native-mac-build-plan.mjs";
import { NATIVE_RELEASE_PATTERNS } from "./ci-change-scope.mjs";

const ROOT = join(dirname(fileURLToPath(import.meta.url)), "..");
const workflow = readFileSync(join(ROOT, ".github/workflows/native-mac-release.yml"), "utf8");
const localScript = readFileSync(join(ROOT, "scripts/mac-package.sh"), "utf8");
const releaseStepSchema = z.object({
  id: z.string().optional(),
  name: z.string().optional(),
  uses: z.string().optional(),
  with: z.object({ ref: z.string().optional() }).optional(),
  env: z.record(z.string(), z.string()).optional(),
  run: z.string().optional(),
});
const releaseJobSchema = z.object({
  if: z.string(),
  needs: z.array(z.string()),
  steps: z.array(releaseStepSchema),
});
const concurrencySchema = z.object({ group: z.string(), "cancel-in-progress": z.boolean(), queue: z.literal("max") });
const releaseWorkflowSchema = z.object({
  concurrency: concurrencySchema,
  on: z.object({
    push: z.object({
      branches: z.array(z.string()),
      paths: z.array(z.string()),
    }),
    workflow_dispatch: z.object({
      inputs: z.object({ "promote-tag": z.object({ type: z.string() }) }),
    }),
  }),
  env: z.object({ NATIVE_TAG_SUFFIX: z.string().min(1) }),
  jobs: z.object({
    prepare: z.object({ if: z.string(), steps: z.array(releaseStepSchema) }),
    publish: releaseJobSchema,
    promote: releaseJobSchema.extend({
      concurrency: concurrencySchema,
      permissions: z.object({ contents: z.string() }),
    }),
  }),
});
const validatedWorkflow = releaseWorkflowSchema.parse(parseYaml(workflow));

test("only the native Mac target links Sparkle and retains explicit public update metadata", () => {
  const project = parseYaml(readFileSync(join(ROOT, "ios/project.yml"), "utf8"));
  const mac = project.targets.BotFleetMac;
  assert.equal(project.packages.Sparkle.exactVersion, "2.10.1");
  assert.ok(mac.dependencies.some((dependency) => dependency.package === "Sparkle"));
  assert.ok(!project.targets.BotFleet.dependencies.some((dependency) => dependency.package === "Sparkle"));
  assert.equal(mac.info.properties.SUFeedURL, "$(BOTFLEET_NATIVE_UPDATE_FEED_URL)");
  assert.equal(mac.info.properties.SUPublicEDKey, "$(BOTFLEET_NATIVE_UPDATE_PUBLIC_KEY)");
  assert.equal(mac.settings.base.BOTFLEET_NATIVE_UPDATE_FEED_URL, "");
  assert.equal(mac.settings.base.BOTFLEET_NATIVE_UPDATE_PUBLIC_KEY, "");
  assert.equal(mac.info.properties.SUAutomaticallyUpdate, false);
  const archive = parseYaml(workflow).jobs["mac-native"].steps.find((step) => step.name === "Archive BotFleetMac");
  for (const setting of ["BOTFLEET_NATIVE_UPDATE_FEED_URL", "BOTFLEET_NATIVE_UPDATE_PUBLIC_KEY"]) {
    assert.equal(archive.env[setting], "${{ env." + setting + " }}");
    assert.ok(archive.run.includes(`${setting}="$${setting}"`));
    assert.ok(localScript.includes(setting + '="${' + setting + ':-}"'));
  }
});

test("the archive consumes only canonical exports after the dedicated read-only metadata gate", () => {
  const steps = parseYaml(workflow).jobs["mac-native"].steps;
  const gate = steps.findIndex((step) => step.name === "Verify canonical native update configuration");
  const archive = steps.findIndex((step) => step.name === "Archive BotFleetMac");
  assert.ok(gate >= 0 && gate < archive);
  assert.equal(steps[gate].env.INFISICAL_NATIVE_RELEASE_READ_TOKEN, "${{ secrets.INFISICAL_NATIVE_RELEASE_READ_TOKEN }}");
  assert.match(steps[gate].run, /node scripts\/native-update-release-config\.mjs --output/);
  assert.match(steps[gate].run, /cat .* >> "\$GITHUB_ENV"/);
  for (const name of ["BOTFLEET_NATIVE_UPDATE_FEED_URL", "BOTFLEET_NATIVE_UPDATE_PUBLIC_KEY"]) {
    assert.equal(steps[gate].env[`MIRROR_${name}`], "${{ vars." + name + " }}");
    assert.equal(steps[archive].env[name], "${{ env." + name + " }}");
  }
  assert.doesNotMatch(JSON.stringify(steps[gate]), /GH_FALLBACK|CLIENT_SECRET|CLIENT_ID|allow-unconfigured/);
  assert.ok(localScript.indexOf("native-update-release-config.mjs") < localScript.indexOf("xcodebuild archive"));
});

test("trusted native assets are cryptographically verified with the canonical public key after packaging", () => {
  const parsed = parseYaml(workflow);
  assert.equal(parsed.on.workflow_dispatch.inputs["unsigned-draft"].default, false);
  assert.equal(parsed.jobs.draft.if, "${{ (inputs.draft || github.event_name == 'push') && !inputs.unsigned-draft }}");
  const steps = parsed.jobs["mac-native"].steps;
  const signing = steps.find((step) => step.name === "Generate and verify the appcast over the final bytes");
  assert.equal(signing.env.BOTFLEET_NATIVE_UPDATE_PUBLIC_KEY, "${{ env.BOTFLEET_NATIVE_UPDATE_PUBLIC_KEY }}");
  assert.match(signing.run, /--require-signature --public-key "\$BOTFLEET_NATIVE_UPDATE_PUBLIC_KEY"/);
  assert.match(signing.run, /test "\$UNSIGNED_DRAFT" = true \|\|/);
  const assemble = parsed.jobs.assemble.steps.find((step) => step.name === "Verify the appcast against the actual bytes");
  assert.equal(assemble.env.INFISICAL_NATIVE_RELEASE_READ_TOKEN, "${{ secrets.INFISICAL_NATIVE_RELEASE_READ_TOKEN }}");
  assert.match(assemble.run, /native-update-release-config\.mjs/);
  assert.match(assemble.run, /--require-signature --public-key "\$BOTFLEET_NATIVE_UPDATE_PUBLIC_KEY"/);
  assert.match(localScript, /--require-signature --public-key "\$BOTFLEET_NATIVE_UPDATE_PUBLIC_KEY"/);
  assert.ok(localScript.indexOf("Sparkle signing key file and sign_update") < localScript.indexOf("xcodebuild archive"));
  assert.equal(
    runEnvImport(assemble.run, "BOTFLEET_NATIVE_UPDATE_PUBLIC_KEY=Abcdef1234567890Abcdef1234567890Abcdef1234="),
    "Abcdef1234567890Abcdef1234567890Abcdef1234=",
    "the env import must keep base64 padding: bash strips a trailing '=' when IFS='=' splits the value",
  );
});

/** Run the workflow's assembled-config import loop in real bash against one env
 *  line and print the exported value, so the shipped text — not a copy of it —
 *  is what the regression check exercises.
 *
 *  The fixture is written FIRST and the loop runs exactly once, the way the
 *  workflow runs it.  A loop that also ran before its fixture existed failed
 *  its own redirection, and because only the final command's status was
 *  asserted that failure was swallowed: the check could not tell a working
 *  import from an import that never happened. */
function runEnvImport(stepRun, envLine) {
  const importLoop = stepRun.match(/while IFS= read -r config_line; do[\s\S]*?done < "\$RUNNER_TEMP\/assembled-native-update\.env"/);
  assert.ok(importLoop, "the assemble step must import the config with a first-'=' split that keeps padded values");
  const directory = mkdtempSync(join(tmpdir(), "botfleet-native-env-"));
  const envPath = join(directory, "assembled-native-update.env");
  try {
    // The fixture is written as a file, not through the shell: an env value or
    // a path carrying a quote would otherwise terminate the quoting and
    // corrupt the fixture the loop is about to read.
    writeFileSync(envPath, `${envLine}\n`);
    const loop = importLoop[0].replaceAll("$RUNNER_TEMP", directory);
    const result = runShell(
      `${loop}\n` +
      `printf '%s' "$BOTFLEET_NATIVE_UPDATE_PUBLIC_KEY"`,
    );
    assert.equal(result.status, 0, result.stderr);
    return result.stdout;
  } finally {
    rmSync(directory, { recursive: true, force: true });
  }
}

/** One top-level shell function, taken verbatim out of the script. */
function shellFunction(source, name) {
  const match = source.match(new RegExp(`^${name}\\(\\) \\{[\\s\\S]*?^\\}`, "m"));
  assert.ok(match, `${name}() must exist in the script`);
  return match[0];
}

/** Run a shell snippet and hand back its status and output. */
function runShell(script) {
  const result = spawnSync("bash", ["-c", script], { encoding: "utf8" });
  return { status: result.status, stdout: result.stdout ?? "", stderr: result.stderr ?? "" };
}

test("the Mac app composition retains one updater and starts its service once (BF-2628)", () => {
  // The rollout doc's composition contract:  the app retains exactly one
  // `NativeMacUpdater`, invokes `updater.service.start()` once at startup,
  // and installs `NativeUpdatesCommands(service: updater.service)`.  The
  // updater type itself is compile-checked;  this pins the composition so a
  // refactor cannot drop the start or duplicate the updater silently.
  const app = readFileSync(join(ROOT, "ios/MacApp/BotFleetMacApp.swift"), "utf8");
  assert.equal(app.match(/NativeMacUpdater\(\)/g)?.length, 1, "the app must retain exactly one NativeMacUpdater");
  assert.match(app, /private let updater: NativeMacUpdater/);
  assert.equal(app.match(/updater\.service\.start\(\)/g)?.length, 1, "service.start() must be invoked exactly once");
  assert.match(app, /NativeUpdatesCommands\(service: updater\.service\)/);
});

test("ci.yml compiles the Mac app composition out of the required gate (BF-2628)", () => {
  const ci = readFileSync(join(ROOT, ".github/workflows/ci.yml"), "utf8");
  assert.match(ci, /mac-native-build:/);
  assert.match(ci, /-scheme BotFleetMac/);
  assert.match(ci, /generic\/platform=macOS/);
  // Kept out of the required gate:  nothing may `needs` this job, so a
  // first-run failure cannot block merges.
  assert.doesNotMatch(ci, /needs:[^\n]*mac-native-build/);
});

test("the native workflow starts on gated main merges and publishes in the same run", () => {
  assert.match(workflow, /workflow_dispatch:/);
  // BF-2716:  the gated main-merge path.  The push trigger fires only on
  // main and only for the native release inputs (the C-86 path set plus
  // the remaining BotFleetMac composition inputs the Mac CI classifier
  // tracks), and prepare waits for the gate job, which holds a push run
  // until the pinned merge commit's required checks pass on that exact
  // SHA.
  assert.deepEqual(validatedWorkflow.on.push.branches, ["main"]);
  // The path filter is the native release scope itself
  // (NATIVE_RELEASE_PATTERNS in scripts/ci-change-scope.mjs).
  // scripts/native-release-scope.node-test.mjs proves that scope is the
  // Mac CI composition scope plus the release workflow,  and that the
  // coalescer regex answers the same question.
  assert.deepEqual(validatedWorkflow.on.push.paths, [...NATIVE_RELEASE_PATTERNS]);
  const parsed = parseYaml(workflow);
  assert.deepEqual(parsed.jobs.prepare.needs, ["gate"]);
  const gateWait = parsed.jobs.gate.steps.find((step) => step.name === "Wait for the pinned commit to pass and for newer merges to settle");
  assert.equal(gateWait.if, "${{ github.event_name == 'push' }}");
  assert.match(gateWait.run, /rules\/branches\/main/);
  assert.match(gateWait.run, /commits\/\$1\/check-runs/);
  // Owner ruling 2026-12-02:  Mac app publishing is automatic and never
  // waits on a manual publish.  The publish job runs after the asset
  // jobs, flips the assembled draft live, and the flip step is the one
  // place --draft=false may appear.
  const { publish } = validatedWorkflow.jobs;
  assert.deepEqual([...publish.needs].sort(), ["draft", "native-host-draft", "prepare"]);
  assert.match(publish.if, /needs\.draft\.result == 'success'/);
  // A skipped host attach counts only when no host was requested:  a
  // failed host build skips the attach job, and the release must not
  // publish without the requested artifact.
  assert.match(publish.if, /needs\.native-host-draft\.result == 'skipped' && !inputs\.native-host/);
  const flip = publish.steps.find((step) => step.name === "Publish the assembled draft and verify it is live");
  assert.match(flip.run, /gh release edit "\$tag" --repo "\$RELEASES_REPO" --draft=false/);
});

// GitHub path-filter glob semantics, reduced to what the trigger's own
// patterns use:  `*` stays inside one path segment, `**/` crosses zero
// or more directories, and a trailing `**` crosses everything below.
function githubPathGlobToRegExp(glob) {
  let source = "^";
  for (let i = 0; i < glob.length; i += 1) {
    const ch = glob[i];
    if (ch === "*" && glob[i + 1] === "*" && glob[i + 2] === "/") {
      source += "(?:.*/)?";
      i += 2;
    } else if (ch === "*" && glob[i + 1] === "*") {
      source += ".*";
      i += 1;
    } else if (ch === "*") {
      source += "[^/]*";
    } else if (ch === "?") {
      source += "[^/]";
    } else if ("+|()^${}.[]\\".includes(ch)) {
      source += `\\${ch}`;
    } else {
      source += ch;
    }
  }
  return new RegExp(`${source}$`);
}

test("both native release matchers cover the full Mac composition input set", () => {
  // The push trigger decides which main merges start a release, and the
  // gate's range matcher decides which newer merges supersede one.  The
  // two must agree exactly:  a path that starts a release but never
  // supersedes strands the older run, and the reverse cancels a run for
  // a change that could never have started one.  Both are pinned here
  // against the BotFleetMac composition inputs the Mac CI classifier
  // (scripts/ci-change-scope.mjs, isMacAppPath) tracks.
  const pushMatchers = validatedWorkflow.on.push.paths.map(githubPathGlobToRegExp);
  const parsed = parseYaml(workflow);
  const gateWait = parsed.jobs.gate.steps.find((step) => step.name === "Wait for the pinned commit to pass and for newer merges to settle");
  const gatePattern = gateWait.run.match(/grep -Eq '([^']+)'/)?.[1];
  assert.ok(gatePattern, "the gate's range matcher must stay a single grep -Eq pattern");
  const gateMatcher = new RegExp(gatePattern);
  const cases = [
    // The C-86 set the trigger shipped with.
    ["ios/MacApp/BotFleetMacApp.swift", true],
    ["ios/Sources/CompanionCore/Models.swift", true],
    ["ios/project.yml", true],
    [".github/workflows/native-mac-release.yml", true],
    // Updater-only:  MacUpdater is a BotFleetMac source in project.yml.
    ["ios/MacUpdater/NativeMacUpdater.swift", true],
    // Asset-only:  the shared catalog project.yml compiles into
    // BotFleetMac, not the iOS app's own catalog under App/.
    ["ios/Assets.xcassets/AppIcon.appiconset/Contents.json", true],
    ["ios/App/Assets.xcassets/Contents.json", false],
    // Shared-file-only:  the one App file compiled into BotFleetMac.
    // Every other App file is iPhone-only.
    ["ios/App/ThreadFactsStrip.swift", true],
    ["ios/App/ThreadTabBar.swift", false],
    // Package-only:  the local CompanionCore package manifest and its
    // resolution files, at the package root or nested under ios/.
    ["ios/Package.swift", true],
    ["ios/Package.resolved", true],
    ["ios/BotFleet.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved", true],
    ["ios/App/Package.swift", false],
    ["other/Package.resolved", false],
    // iPhone-only areas of the ios tree.
    ["ios/Widgets/BotFleetWidgets.swift", false],
    ["ios/Shared/CompanionSettings.swift", false],
    // Docs-only changes never start or supersede a release.
    ["README.md", false],
    ["docs/architecture.md", false],
    ["ios/README.md", false],
  ];
  for (const [path, expected] of cases) {
    assert.equal(pushMatchers.some((matcher) => matcher.test(path)), expected, `push paths matcher for ${path}`);
    assert.equal(gateMatcher.test(path), expected, `gate range matcher for ${path}`);
  }
});

test("only the guarded promotion job advances Latest", () => {
  const { prepare, publish, promote } = validatedWorkflow.jobs;
  const flip = publish.steps.find((step) => step.id === "publish");
  assert.match(flip.run, /gh release edit "\$tag" --repo "\$RELEASES_REPO" --draft=false --latest=false/);
  assert.equal(validatedWorkflow.on.workflow_dispatch.inputs["promote-tag"].type, "string");
  assert.equal(prepare.if, "${{ !inputs.promote-tag }}");
  const prepareCheckout = prepare.steps.find((entry) => entry.uses?.startsWith("actions/checkout@"));
  assert.equal(prepareCheckout.with.ref, "${{ inputs.ref || github.sha }}");
  assert.deepEqual(promote.needs, ["prepare", "publish"]);
  const promoteCheckout = promote.steps.find((entry) => entry.uses?.startsWith("actions/checkout@"));
  assert.equal(promoteCheckout.with.ref, "${{ github.sha }}");
  assert.match(promote.if, /!cancelled\(\) && \(inputs\.promote-tag != '' \|\|/);
  assert.match(promote.if, /github\.ref == 'refs\/heads\/main' && github\.ref_protected == true && needs\.publish\.result == 'success' && needs\.prepare\.outputs\.sha == github\.sha/);
  const step = promote.steps.find((entry) => entry.run);
  assert.equal(step.env.PREPARED_SHA, "${{ needs.prepare.outputs.sha }}");
  assert.equal(step.env.INPUT_VERSION, "${{ inputs.version }}");
  assert.equal(step.env.INPUT_BUILD, "${{ inputs.build }}");
  assert.equal(step.env.INFISICAL_NATIVE_RELEASE_READ_TOKEN, "${{ secrets.INFISICAL_NATIVE_RELEASE_READ_TOKEN }}");
  assert.deepEqual(validatedWorkflow.concurrency, {
    group: "native-mac-release-${{ (inputs.draft || github.event_name == 'push') && 'published' || github.run_id }}",
    "cancel-in-progress": false,
    queue: "max",
  });
  assert.deepEqual(promote.concurrency, {
    group: "native-mac-stable-latest",
    "cancel-in-progress": false,
    queue: "max",
  });
  assert.equal(promote.permissions.contents, "write");
});

const stableTag = "v0.1.0-202612031201-native";
const priorTag = "v0.1.0-202612022143-native";

function runPromotion({ tag = stableTag, latest = priorTag, ref = "refs/heads/main", draft = false,
  prerelease = false, missing = false, corrupt = false, foreignEnclosure = false,
  stuckLatest = false, inputRef = "", inputVersion = "", inputBuild = "",
  automatic = false, corruptMetadata = false, legacyAsset = false,
  suffix = validatedWorkflow.env.NATIVE_TAG_SUFFIX, candidate = stableTag,
  otherNativeTags = [priorTag],
  preparedSHA = automatic ? "a".repeat(40) : "" } = {}) {
  const step = validatedWorkflow.jobs.promote.steps.find((entry) => entry.run);
  const directory = mkdtempSync(join(tmpdir(), "botfleet-stable-release-"));
  try {
    const bin = join(directory, "bin"), fixture = join(directory, "fixture");
    mkdirSync(bin);
    mkdirSync(fixture);
    const { privateKey, publicKey } = generateKeyPairSync("ed25519");
    const key = publicKey.export({ format: "der", type: "spki" }).subarray(-32).toString("base64");
    const zip = "BotFleetMac-0.1.0.zip", dmg = "BotFleetMac-0.1.0.dmg";
    const bytes = Buffer.from("test archive");
    writeFileSync(join(fixture, zip), bytes);
    writeFileSync(join(fixture, dmg), "test disk image");
    writeFileSync(join(fixture, `${zip}.edsig`), sign(null, bytes, privateKey).toString("base64"));
    generateAppcast({ releaseDir: fixture, version: "0.1.0", build: "202612031201",
      tag: foreignEnclosure ? priorTag : candidate });
    if (corrupt) writeFileSync(join(fixture, zip), "bad  archive");
    const names = [zip, "appcast.xml", "BotFleetNativeHost-0.1.0-202612031201.dmg"];
    if (!missing) names.push(dmg);
    if (legacyAsset) names.push("latest-mac.yml");
    writeFileSync(join(fixture, "release.json"), JSON.stringify({
      id: 42, tag_name: candidate, draft, prerelease, published_at: "2026-12-03T18:01:00Z",
      assets: names.map((name, id) => {
        const data = [zip, dmg, "appcast.xml"].includes(name) ? readFileSync(join(fixture, name)) : Buffer.from("auxiliary asset");
        const size = data.length + Number(corruptMetadata && name === dmg);
        return { id, name, state: "uploaded", size, digest: `sha256:${createHash("sha256").update(data).digest("hex")}` };
      }),
    }));
    const published = (tagName) => ({ tag_name: tagName, draft: false, prerelease: false,
      published_at: "2026-12-03T18:01:00Z" });
    writeFileSync(join(fixture, "inventory.json"), JSON.stringify([
      [published(candidate), { ...published("v0.1.0-302612031201-native"), prerelease: true }],
      otherNativeTags.map(published),
    ]));
    writeFileSync(join(bin, "gh"), `#!/bin/bash
set -eu
case "$1 $2" in
  "api repos/Simple-With-Us/BotFleet/releases/tags/$CANDIDATE") cat "$FIXTURE/release.json" ;;
  "api repos/Simple-With-Us/BotFleet/releases?per_page=100") cat "$FIXTURE/inventory.json" ;;
  "api repos/Simple-With-Us/BotFleet/releases/latest")
    if [[ -f "$FIXTURE/patch" && "$STUCK_LATEST" == false ]]; then
      printf '%s\\n' "$CANDIDATE"
    else
      printf '%s\\n' "$LATEST_FIXTURE"
    fi ;;
  "api --method") printf '%s\\n' "$*" > "$FIXTURE/patch" ;;
  "release download")
    [[ "$3" == "$CANDIDATE" && "$6" == --dir ]]
    cp "$FIXTURE/"{BotFleetMac-0.1.0.zip,BotFleetMac-0.1.0.dmg,appcast.xml} "$7" ;;
  *) exit 99 ;;
esac
`, { mode: 0o755 });
    writeFileSync(join(bin, "node"), `#!/bin/bash
set -eu
if [[ "$1" == scripts/native-update-release-config.mjs ]]; then
  printf 'BOTFLEET_NATIVE_UPDATE_PUBLIC_KEY=%s\\n' "$FIXTURE_KEY" > "$3"
else
  exec "$REAL_NODE" "$@"
fi
`, { mode: 0o755 });
    const result = spawnSync("bash", ["-eo", "pipefail", "-c", step.run], {
      cwd: ROOT, encoding: "utf8", env: { ...process.env, PATH: `${bin}:${process.env.PATH}`,
        FIXTURE: fixture, FIXTURE_KEY: key, REAL_NODE: process.execPath, LATEST_FIXTURE: latest,
        STUCK_LATEST: String(stuckLatest), GITHUB_REF: ref, INPUT_REF: inputRef,
        INPUT_VERSION: inputVersion, INPUT_BUILD: inputBuild, INPUT_DRAFT: "false",
        INPUT_UNSIGNED: "false", INPUT_HOST: "false", CANDIDATE: candidate, NATIVE_TAG_SUFFIX: suffix,
        GITHUB_SHA: "a".repeat(40), PREPARED_SHA: preparedSHA,
        PROMOTE_TAG: automatic ? "" : tag, PUBLISHED_TAG: automatic ? tag : "", RELEASES_REPO: "Simple-With-Us/BotFleet" },
    });
    let patch;
    try { patch = readFileSync(join(fixture, "patch"), "utf8"); }
    catch (error) { if (error.code !== "ENOENT") throw error; }
    return { status: result.status, output: result.stdout + result.stderr, patch };
  } finally {
    rmSync(directory, { recursive: true, force: true });
  }
}

test("manual and automatic stable promotion patch only Latest after verifying the published archive", () => {
  for (const automatic of [false, true]) {
    const result = runPromotion({ automatic });
    assert.equal(result.status, 0, result.output);
    assert.match(result.output, /Ed25519 verified/);
    assert.match(result.output, /Verified v0\.1\.0-202612031201-native is Latest/);
    assert.equal(result.patch, "api --method PATCH repos/Simple-With-Us/BotFleet/releases/42 -f make_latest=true\n");
  }
  const current = runPromotion({ latest: stableTag });
  assert.equal(current.status, 0, current.output);
  assert.match(current.output, /already Latest/);
  assert.equal(current.patch, undefined);
});

test("stable promotion uses the configured suffix and orders different build lengths numerically", () => {
  const suffix = "-native.release";
  const candidate = "v0.1.0-202612031201" + suffix;
  const result = runPromotion({ tag: candidate, latest: "v0.1.0-99999999999" + suffix, suffix, candidate });
  assert.equal(result.status, 0, result.output);
  assert.match(result.patch, /make_latest=true/);
});

test("a historical Electron Latest can be replaced with the newest published stable native tag", () => {
  const result = runPromotion({ latest: "v1.0.2040" });
  assert.equal(result.status, 0, result.output);
  assert.match(result.patch, /make_latest=true/);
});

test("stable promotion refuses bad inputs, release state, artifacts and backward builds before writing", () => {
  for (const [fixture, error] of [
    [{ ref: "refs/heads/feature" }, /from main/],
    [{ inputRef: "feature" }, /on its own/],
    [{ inputVersion: "0.1.0" }, /on its own/],
    [{ inputBuild: "202612031201" }, /on its own/],
    [{ automatic: true, inputRef: "feature", preparedSHA: "b".repeat(40) }, /verified source to match/],
    [{ tag: "v1.0.2040" }, /stable .*native tag/],
    [{ draft: true }, /published stable release/],
    [{ prerelease: true }, /published stable release/],
    [{ missing: true }, /named ZIP, DMG and appcast/],
    [{ legacyAsset: true }, /named ZIP, DMG and appcast/],
    [{ corrupt: true }, /signature verification failed/],
    [{ corruptMetadata: true }, /does not match its metadata/],
    [{ foreignEnclosure: true }, /this release's verified ZIP/],
    [{ latest: "v0.1.0-202612040000-native" }, /newer than the current native channel/],
    [{ otherNativeTags: ["v0.1.0-202612040000-native"] }, /newer than the current native channel/],
    [{ latest: "v1.0.2040", otherNativeTags: ["v0.1.0-202612040000-native"] }, /newer than the current native channel/],
  ]) {
    const result = runPromotion(fixture);
    assert.equal(result.status, 1, result.output);
    assert.match(result.output, error);
    assert.equal(result.patch, undefined);
  }
  const stuck = runPromotion({ stuckLatest: true });
  assert.equal(stuck.status, 1, stuck.output);
  assert.ok(stuck.patch);
  assert.match(stuck.output, /did not resolve to the promoted tag/);
});

test("a publish-only retry verifies the same released bytes and never uploads or retimestamps", () => {
  const publish = parseYaml(workflow).jobs.publish.steps.find((step) => step.id === "publish");
  const root = mkdtempSync(join(tmpdir(), "botfleet-native-publish-"));
  try {
    const sha = "a".repeat(40), tag = "v0.1.0-202612051200-native";
    const names = ["BotFleetMac-0.1.0.zip", "BotFleetMac-0.1.0.dmg", "appcast.xml"];
    const expected = Object.fromEntries(names.map((name) => [name, `sha256:${"b".repeat(64)}`]));
    const fixture = join(root, "release.json"), output = join(root, "output");
    writeFileSync(join(root, "gh"), `#!/bin/bash
case "$1 $2" in
  "api repos/test/repo/releases/42") cat "$FIXTURE" ;;
  "api repos/test/repo/git/ref/tags/$TAG") echo "$SHA" ;;
  *) echo "Unexpected release action" >&2; exit 90 ;;
esac
`, { mode: 0o755 });
    for (const sameBytes of [true, false]) {
      const assets = names.map((name) => ({ name, state: "uploaded", digest: sameBytes ? expected[name] : "wrong" }));
      writeFileSync(fixture, JSON.stringify({ tag_name: tag, target_commitish: sha, prerelease: false,
        draft: false, html_url: "https://example.invalid/release", assets }));
      writeFileSync(output, "");
      const result = spawnSync("bash", ["-eo", "pipefail", "-c", publish.run], { encoding: "utf8", env: {
        ...process.env, PATH: `${root}:${process.env.PATH}`, RELEASES_REPO: "test/repo", RELEASE_ID: "42",
        GITHUB_OUTPUT: output, FIXTURE: fixture, SHA: sha, TAG: tag, NATIVE_TAG_SUFFIX: "-native",
        VERSION: "0.1.0", BUILD: "202612051200", GUI_ASSETS: JSON.stringify(expected), HOST_ASSETS: "", WITH_HOST: "false",
      }});
      assert.equal(result.status, sameBytes ? 0 : 1, result.stdout + result.stderr);
      assert.equal(readFileSync(output, "utf8"), sameBytes ? `tag=${tag}\n` : "");
    }
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test("native draft attachment fails closed on inventory, source, and same-name asset conflicts", () => {
  const run = parseYaml(workflow).jobs.draft.steps.find((step) => step.id === "attach").run;
  assert.match(run, /gh api --paginate --slurp/);
  assert.match(run, /native-mac-build-plan\.mjs fresh/);
  assert.match(run, /\.tag_name == \$tag and \.draft == true/);
  assert.match(run, /\.target_commitish == \$sha/);
  assert.match(run, /draft does not name the pinned source commit/);
  assert.match(run, /draft has no valid release ID/);
  assert.match(run, /refusing to replace/);
  assert.doesNotMatch(run, /--clobber/);
});

test("draft attachment trusts the create receipt without waiting for the paged list and reuses existing drafts", () => {
  const attach = parseYaml(workflow).jobs.draft.steps.find((step) => step.id === "attach");
  const version = "0.1.0", build = "202612051200", tag = `v${version}-${build}-native`;
  const sha = "a".repeat(40), repo = "test/repo";
  const root = mkdtempSync(join(tmpdir(), "botfleet-native-draft-"));
  try {
    const bin = join(root, "bin"), output = join(root, "output"), calls = join(root, "calls");
    mkdirSync(bin);
    mkdirSync(join(root, "assets"));
    const names = [`BotFleetMac-${version}.zip`, `BotFleetMac-${version}.dmg`, "appcast.xml"];
    const assets = names.map((name) => {
      const data = Buffer.from(`fixture ${name}`);
      writeFileSync(join(root, "assets", name), data);
      return { name, state: "uploaded", digest: `sha256:${createHash("sha256").update(data).digest("hex")}` };
    });
    const entry = { id: 42, tag_name: tag, target_commitish: sha, draft: true };
    writeFileSync(join(bin, "gh"), `#!/bin/bash
set -eu
case "$1 $2" in
  "api --paginate")
    [[ "$3" == --slurp && "$4" == 'repos/test/repo/releases?per_page=100' ]]
    [[ ! -f "$RUNNER_TEMP/inventory-read" ]]
    touch "$RUNNER_TEMP/inventory-read"
    printf 'inventory\n' >> "$CALLS"
    cat "$RUNNER_TEMP/inventory.json" ;;
  "api --method")
    [[ "$3" == POST && "$4" == repos/test/repo/releases ]]
    printf 'create\n' >> "$CALLS"
    printf '%s\n' "$@" > "$RUNNER_TEMP/create-args"
    cat "$RUNNER_TEMP/created.json" ;;
  "release upload")
    [[ "$3" == "$EXPECTED_TAG" && "$5" == --repo && "$6" == test/repo ]]
    printf 'upload %s\n' "$4" >> "$CALLS" ;;
  *) exit 99 ;;
esac
`, { mode: 0o755 });
    writeFileSync(join(bin, "node"), `#!/bin/bash
set -eu
case "$1" in
  scripts/native-update-release-config.mjs)
    [[ "$2" == --output ]]
    printf 'BOTFLEET_NATIVE_UPDATE_FEED_URL=https://example.invalid/appcast.xml\n' > "$3" ;;
  .release-workflow/scripts/native-mac-build-plan.mjs)
    [[ "$2" == fresh && "$3" == "$VERSION" && "$4" == "$BUILD" && -s "$5" && -f "$6" && "$7" == "$EXPECTED_TAG" ]]
    printf 'freshness\n' >> "$CALLS" ;;
  *) exit 98 ;;
esac
`, { mode: 0o755 });
    writeFileSync(join(bin, "curl"), `#!/bin/bash
set -eu
while [[ "$1" != -o ]]; do shift; done
touch "$2"
`, { mode: 0o755 });

    for (const reused of [false, true]) {
      rmSync(join(root, "inventory-read"), { force: true });
      writeFileSync(calls, "");
      writeFileSync(output, "");
      writeFileSync(join(root, "inventory.json"), JSON.stringify(reused ? [[{ ...entry, assets }]] : [[]]));
      writeFileSync(join(root, "created.json"), JSON.stringify({ ...entry, assets: [] }));
      const result = spawnSync("bash", ["-eo", "pipefail", "-c", attach.run], {
        cwd: root, encoding: "utf8", env: {
          ...process.env, PATH: `${bin}:${process.env.PATH}`, RUNNER_TEMP: root, GITHUB_OUTPUT: output,
          CALLS: calls, RELEASES_REPO: repo, NATIVE_TAG_SUFFIX: "-native", VERSION: version,
          BUILD: build, SHA: sha, EXPECTED_TAG: tag,
        },
      });
      assert.equal(result.status, 0, result.stdout + result.stderr);
      const expectedCalls = ["inventory", "freshness", ...(reused ? [] : ["create", ...names.map((name) => `upload assets/${name}`)])];
      assert.deepEqual(readFileSync(calls, "utf8").trim().split("\n"), expectedCalls);
      const expected = Object.fromEntries(assets.map(({ name, digest }) => [name, digest]));
      assert.equal(readFileSync(output, "utf8"), `tag=${tag}\nrelease_id=42\nassets=${JSON.stringify(expected)}\n`);
      if (!reused) {
        assert.deepEqual(readFileSync(join(root, "create-args"), "utf8").trim().split("\n"), [
          "api", "--method", "POST", `repos/${repo}/releases`,
          "--raw-field", `tag_name=${tag}`, "--raw-field", `target_commitish=${sha}`,
          "--raw-field", `name=BotFleet ${version} (${build}, native)`, "--field", "draft=true",
          "--raw-field", "body=Assembled by the native release workflow and published automatically in the same run.",
        ]);
      }
    }
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test("draft attachment reports why a release cannot be reused before uploading", () => {
  const attach = parseYaml(workflow).jobs.draft.steps.find((step) => step.id === "attach");
  const checks = attach.run.slice(attach.run.indexOf('if ! jq -e --arg tag'), attach.run.indexOf("expected='{}'"));
  const tag = "v0.1.0-202612051200-native", sha = "a".repeat(40);
  const entry = { id: 42, tag_name: tag, target_commitish: sha, draft: true };
  for (const [record, diagnostic] of [
    [entry, null],
    [{ ...entry, draft: false }, /not the intended draft/],
    [{ ...entry, tag_name: "v0.1.0-202612051201-native" }, /not the intended draft/],
    [{ ...entry, target_commitish: "main" }, /does not name the pinned source commit/],
    [{ ...entry, id: "42" }, /no valid release ID/],
  ]) {
    const result = spawnSync("bash", ["-e", "-c", checks + 'printf "%s" "$release_id"'], {
      encoding: "utf8", env: { ...process.env, tag, SHA: sha, existing: JSON.stringify(record) },
    });
    if (diagnostic) {
      assert.equal(result.status, 1, result.stderr);
      assert.match(result.stdout, diagnostic);
    } else {
      assert.equal(result.status, 0, result.stderr);
      assert.equal(result.stdout, "42");
    }
  }
});

test("the native archive job captures the version and build once and hands its artifact downstream", () => {
  const jobs = parseYaml(workflow).jobs;
  assert.deepEqual(Object.keys(jobs.prepare.outputs), ["sha"]);
  const mac = jobs["mac-native"];
  const id = mac.steps.findIndex((step) => step.id === "identity");
  const inventory = mac.steps.findIndex((step) => step.name === "Read the current native release and Sparkle inventory");
  const archive = mac.steps.findIndex((step) => step.name === "Archive BotFleetMac");
  assert.ok(inventory >= 0 && inventory < id && id < archive);
  assert.match(mac.steps[inventory].run, /gh api --paginate --slurp/);
  assert.match(mac.steps[inventory].run, /curl -fsSL/);
  assert.doesNotMatch(mac.steps[id].run, /gh api|curl/);
  assert.match(mac.steps[id].run, /"\$RUNNER_TEMP\/stable-native-appcast\.xml" ""/);
  assert.match(mac.steps[id].run, /plan=\$\(node \.release-workflow\/scripts\/native-mac-build-plan\.mjs plan/);
  assert.match(mac.steps[id].run, /\$GITHUB_RUN_ATTEMPT/);
  assert.equal(mac.steps[archive].env.BUILD, "${{ steps.identity.outputs.build }}");
  assert.match(mac.steps[archive].run, /CURRENT_PROJECT_VERSION="\$build"/);
  assert.equal(mac.steps.at(-1).with.name, "${{ steps.identity.outputs.artifact }}");
  assert.equal(jobs.assemble.steps.find((step) => step.with?.path === "assets").with.name, "${{ needs.mac-native.outputs.artifact }}");
  assert.equal(jobs.draft.steps.find((step) => step.with?.path === "assets").with.name, "${{ needs.assemble.outputs.artifact }}");
});

test("only signed public releases require an explicit full source SHA and verify the checkout", () => {
  const prepare = parseYaml(workflow).jobs.prepare;
  const guard = prepare.steps[0];
  assert.equal(guard.if, "${{ inputs.draft && !inputs.unsigned-draft && inputs.ref != '' }}");
  assert.equal(prepare.steps[1].with.ref, "${{ inputs.ref || github.sha }}");
  const fullSHA = "a".repeat(40);
  for (const ref of [fullSHA, "main", "refs/tags/v0.1.0", "aaaaaaa"]) {
    const result = spawnSync("bash", ["-e", "-c", guard.run], {
      encoding: "utf8", env: { ...process.env, SOURCE_REF: ref },
    });
    assert.equal(result.status, ref === fullSHA ? 0 : 1, result.stdout + result.stderr);
    if (ref !== fullSHA) assert.match(result.stdout, /full 40-character commit SHA/);
  }
  const pin = prepare.steps.find((step) => step.id === "pin");
  const mockedGit = `git() { echo ${fullSHA}; }\n`;
  for (const [ref, signed, status] of [[fullSHA, "true", 0], ["b".repeat(40), "true", 1], ["main", "false", 0]]) {
    const result = spawnSync("bash", ["-e", "-c", mockedGit + pin.run.replace('>> "$GITHUB_OUTPUT"', "")], {
      encoding: "utf8", env: { ...process.env, SOURCE_REF: ref, PUBLISH_SIGNED: signed },
    });
    assert.equal(result.status, status, result.stdout + result.stderr);
    assert.match(result.stdout, status === 0 ? /sha=a{40}/ : /does not match the pinned source commit/);
  }
});

test("native archive timestamps use Chicago run time, while valid overrides are exact", () => {
  const marketingFloor = "0.1.0";
  const defaultPlan = (clock) => nativeBuildPlan({ clock: new Date(clock), marketingFloor });
  assert.equal(defaultPlan("2026-12-05T06:00:00Z").build, "202612050000");
  assert.equal(defaultPlan("2026-03-08T07:59:00Z").build, "202603080159");
  assert.equal(defaultPlan("2026-03-08T08:00:00Z").build, "202603080300");
  assert.equal(defaultPlan("2026-11-01T06:30:00Z").build, defaultPlan("2026-11-01T07:30:00Z").build);
  assert.deepEqual(nativeBuildPlan({ marketingFloor, version: "0.01.2", build: "202612051200" }),
    { version: "0.01.2", build: "202612051200" });
  assert.throws(() => nativeBuildPlan({ marketingFloor, version: "0.0.9" }), /floor/);
  assert.throws(() => nativeBuildPlan({ marketingFloor, build: "42" }), /12-digit/);
});

test("native inventory rejects collisions, higher draft and outlier releases, and malformed Sparkle floors", () => {
  const version = "0.1.0", build = "202612051200";
  const candidate = { tag_name: `v${version}-${build}-native`, draft: true };
  const old = { tag_name: "v1.0.2304-native", draft: false };
  const check = (pages, extra = {}) => assertFreshNativeBuild({ version, build, pages, ...extra });
  assert.doesNotThrow(() => check([[old, { tag_name: "v1.0.999999999999", draft: false }]]));
  for (const bad of [null, {}, [], 7, "tag", { tag_name: " ", draft: false },
    { tag_name: { toString: "native" }, draft: false }, { tag_name: "v1.0.2304-native", draft: "false" }]) {
    assert.throws(() => check([[candidate], [bad]]), /Malformed release inventory/);
  }
  assert.throws(() => check([[old], [candidate]]), /already has a draft.*original artifacts/);
  assert.doesNotThrow(() => check([[old], [candidate]], { exemptDraftTag: candidate.tag_name }));
  assert.throws(() => check([[{ ...candidate, draft: false }]], { exemptDraftTag: candidate.tag_name }), /at or below/);
  assert.throws(() => check([[old], [{ tag_name: "v0.1.0-202612051201-native", draft: false }]]), /at or below/);
  assert.throws(() => check([[old]], { appcast: "<rss/>" }), /Sparkle/);
  assert.throws(() => check([[old]], { appcast: "<item><sparkle:version>202612051200</sparkle:version><sparkle:shortVersionString>0.1.0</sparkle:shortVersionString></item>" }), /at or below/);
  const otherSuffix = { ...candidate, tag_name: `v${version}-${build}-test-channel` };
  assert.throws(() => check([[otherSuffix]], { tagSuffix: "-test-channel" }), /already has a draft/);
  assert.doesNotThrow(() => check([[otherSuffix]], { tagSuffix: "-test-channel", exemptDraftTag: otherSuffix.tag_name }));
});

test("the codesign gate runs before any notarization submission", () => {
  const gate = workflow.indexOf("codesign --verify --deep --strict");
  const submit = workflow.indexOf("notarytool submit");
  assert.ok(gate !== -1 && submit !== -1 && gate < submit);
  const localGate = localScript.indexOf("codesign --verify --deep --strict");
  const localSubmit = localScript.indexOf("notarytool submit");
  assert.ok(localGate !== -1 && (localSubmit === -1 || localGate < localSubmit));
});

test("the appcast is generated after stapling, over the final bytes", () => {
  const staple = workflow.indexOf("stapler staple");
  const appcast = workflow.indexOf("native-appcast.mjs");
  assert.ok(staple !== -1 && appcast > staple);
  assert.match(workflow, /verify-native-release\.mjs/);
});

test("native asset names cannot collide with the Electron feed", () => {
  assert.match(workflow, /BotFleetMac-\$VERSION\.zip/);
  assert.doesNotMatch(workflow, /BotFleet-\$VERSION/);
  assert.match(localScript, /BotFleetMac-\$\{VERSION\}/);
});

test("signing secrets are only ever decoded into files, never printed", () => {
  // The sanctioned shape, copied from release.yml, is
  // `echo "$SECRET" | base64 --decode > file`: the value reaches a file,
  // never the log.  Any other echo of a secret variable is a leak.
  for (const text of [workflow, localScript]) {
    for (const line of text.split("\n")) {
      if (/echo.*\$(MAC_CERT|APPLE_API_KEY_P8|SPARKLE)/.test(line)) {
        assert.match(line, /base64 --decode/, `secret echoed without a decode pipe: ${line.trim()}`);
      }
    }
    assert.doesNotMatch(text, /cat .*\.p12/);
  }
});

test("the local script refuses beta toolchains and labels dev builds", () => {
  assert.match(localScript, /grep -qi beta/);
  assert.match(localScript, /NOT DISTRIBUTABLE/);
  assert.match(localScript, /spctl --assess/);
});

// The notary's own output is the only place the reason for a rejection is
// written down, so it has to be printed before the step fails.
test("the notarization output is printed before the failure", () => {
  for (const text of [workflow, localScript]) {
    const submits = text.match(/notarytool submit/g) ?? [];
    assert.ok(submits.length > 0, "there must be a notarization to check");
    // EVERY submission must print its captured output before it fails: the
    // notary's output is the only place the reason is written down.
    const prints = text.match(/\|\| \{\s*\n\s*echo "\$out"/g) ?? [];
    assert.equal(
      prints.length,
      submits.length,
      "every notarytool submission must print its output before failing",
    );
  }
});

// sign_update is not on the runner image, so the Sparkle branch could never
// run: a provisioned key still produced an unsigned feed, silently.
test("the Sparkle signing branch can actually run", () => {
  // brew's sparkle cask has been disabled (Gatekeeper, 2026-09-01), so the signer comes from
  // Sparkle's own pinned 2.10.1 release (NOTICE's pin) with the archive hash checked before use, the PATH wiring that makes bare `sign_update` resolve, and a key with
  // no working tool remains a hard error, not a warning.
  assert.match(workflow, /sparkle-project\/Sparkle\/releases\/download\/2\.10\.1\/Sparkle-2\.10\.1\.tar\.xz/);
  assert.match(workflow, /shasum -a 256 --check --status/);
  assert.match(workflow, /test -x "\$sparkle_bin\/sign_update" \|\| \{/);
  assert.match(workflow, /echo "\$sparkle_bin" >> "\$GITHUB_PATH"/);
  assert.match(workflow, /export PATH="\$sparkle_bin:\$PATH"/);
  assert.match(workflow, /command -v sign_update > \/dev\/null \|\| \{/);
  assert.match(workflow, /::error::sign_update is not installed/);
  // This round runs both key-format interpretations on the live dispatch (the signer produced no
  // output last time), so the guard pins the diagnostic's own contract as ONE ordered block:  the
  // EXIT trap is installed before the umask-guarded writes, both attempt responses are summarized as
  // digests only (tool diagnostics may include decoded key material), the files are removed and the umask
  // restored together before any exit, and the format label branches explicitly instead of a
  // parameter expansion that would emit the signature value.  The no-GitHub-fallback rule is scoped to this step:  the certificate and
  // notarization steps' fallbacks are their own sanctioned design.
  // The whole key contract is asserted in ORDER by walking the workflow text:  a reordered,
  // duplicated or externally added key write fails the walk instead of passing loose scans.
  // The cleanup lives in the trap body the walk passes through, so every exit path removes both
  // key files and restores the umask.
  let pos = 0;
  const ordered = [
    "old_umask=$(umask)",
    "cleanup_keys() {",
    "rm -f \"$key\" \"$keyraw\"",
    "umask \"$old_umask\"",
    "trap cleanup_keys EXIT",
    "umask 077",
    "printf '%s' \"$SPARKLE_EDDSA_PRIVATE_KEY_B64\" > \"$key\"",
    "printf '%s' \"$SPARKLE_EDDSA_PRIVATE_KEY_B64\" | base64 --decode > \"$keyraw\"",
    "echo \"--- text-format attempt digest ---\"",
    "shasum -a 256 \"$RUNNER_TEMP/su-text.txt\"",
    "echo \"--- raw-format attempt digest ---\"",
    "shasum -a 256 \"$RUNNER_TEMP/su-raw.txt\"",
    "if [ -n \"$sig_text\" ]; then",
    "elif [ -n \"$sig_raw\" ]; then",
    "::error::sign_update produced no signature in either key format",
  ];
  for (const needle of ordered) {
    const at = workflow.indexOf(needle, pos);
    assert.notEqual(at, -1, `missing or reordered in the workflow: ${needle}`);
    pos = at + needle.length;
  }

  assert.doesNotMatch(workflow, /name: signer-attempt-logs/);
  assert.doesNotMatch(workflow, /cat "\$RUNNER_TEMP\/su-(?:raw|text)\.txt"/);
  assert.match(workflow, /cleanup_keys\(\) \{[\s\S]*?rm -f "\$key" "\$keyraw"[\s\S]*?umask "\$old_umask"[\s\S]*?\}/);
  const sparkleStep = workflow.split("Load the Sparkle EdDSA key")[1]?.split("- name:")[0] ?? "";
  assert.doesNotMatch(sparkleStep, /GH_FALLBACK_/);
});

// The key never stays at a path: it is decoded into a private file, that
// file is opened on a descriptor and unlinked at once, and notarytool reads
// it through the descriptor.
test("the signing key is passed through a descriptor, never at a path", () => {
  for (const text of [workflow, localScript]) {
    assert.match(text, /--key \/dev\/fd\/3/);
    assert.doesNotMatch(text, /--key "\$RUNNER_TEMP\/notary\.p8"/);
    assert.doesNotMatch(text, /--key "\$P8_FILE"/);
  }
});

// release.yml owns the v<version> release: it verifies that release's asset
// set is exactly the Electron set and deletes every asset it does not
// recognise.  The native assets therefore live on their own tag.
test("the native assets live on their own release tag", () => {
  assert.match(workflow, /NATIVE_TAG_SUFFIX: "-native"/);
  // The tag is used for the release, for the published guard, and for the
  // appcast's enclosure URL, or the feed would point at a release that does
  // not carry the bytes.  It carries the build, so two releases of the same
  // fixed marketing version cannot collide on one tag (BF-2588).
  assert.match(workflow, /tag="v\$\{VERSION\}-\$\{BUILD\}\$\{NATIVE_TAG_SUFFIX\}"/);
  assert.match(
    workflow,
    /node scripts\/native-appcast\.mjs native-upload "\$VERSION" "v\$\{VERSION\}-\$\{BUILD\}\$\{NATIVE_TAG_SUFFIX\}"/,
  );
  assert.match(localScript, /native-appcast\.mjs" "\$OUT" "\$VERSION" "v\$VERSION\$\{NATIVE_TAG_SUFFIX\}"/);
});

// A signature left over from an earlier run of the same version describes
// different bytes, and the appcast would publish it as the signature of the
// new ZIP.
test("a stale signature never rides along with a new ZIP", () => {
  const remove = localScript.indexOf('rm -f "$OUT/${APP_NAME}.zip.edsig"');
  const sign = localScript.indexOf("sign_update --ed-key-file");
  assert.ok(remove !== -1, "the stale sidecar must be removed");
  assert.ok(sign !== -1 && remove < sign, "the sidecar goes before the signing, never after");
});

// An un-notarized build must never look like a release build.
test("an un-notarized build gets its own directory and no feed", () => {
  assert.match(localScript, /OUT="\$OUT\/UNSIGNED"/);
  const unsigned = localScript.indexOf('OUT="$OUT/UNSIGNED"');
  const appcast = localScript.indexOf("native-appcast.mjs");
  assert.ok(unsigned !== -1 && appcast > unsigned);
  // The script leaves before the appcast when notarization was skipped.
  assert.match(localScript, /NOT DISTRIBUTABLE; no appcast generated/);
});

// The EXIT trap runs after the last command, so a trap body that ends on a
// false test used to turn a successful packaging run into a failed one.
test("the EXIT trap cannot flip a successful run to a failure", () => {
  const cleanup = shellFunction(localScript, "cleanup");
  const harness = [
    "#!/usr/bin/env bash",
    "set -euo pipefail",
    'P8_FILE=""',
    "P8_FD_OPEN=0",
    'WORK="$(mktemp -d)"',
    cleanup,
    "trap cleanup EXIT",
    "echo body-ok",
  ].join("\n");
  const result = runShell(harness);
  assert.equal(result.status, 0, `a successful run must exit 0: ${result.stderr}`);
  assert.match(result.stdout, /body-ok/);
});

// One key file serves every notarization in the run, and it never outlives
// it: the second notarization must not orphan a second copy of the key.
test("one key file serves every notarization, and it leaves no copy behind", () => {
  const openApiKey = shellFunction(localScript, "open_api_key");
  // One file for the whole run: a second notarization must not create a
  // second copy of the key.
  assert.equal(
    (openApiKey.match(/mktemp/g) ?? []).length,
    1,
    "the key file must be created once",
  );
  assert.match(
    openApiKey,
    /P8_FD_OPEN" -eq 1 \]; then return 0; fi/,
    "a second notarization must reuse the open descriptor",
  );
  const directory = mkdtempSync(join(tmpdir(), "botfleet-p8-"));
  try {
    const harness = [
      "#!/usr/bin/env bash",
      "set -euo pipefail",
      `export TMPDIR="${directory}"`,
      'APPLE_API_KEY_P8="dummy-not-a-real-key"',
      'P8_FILE=""',
      "P8_FD_OPEN=0",
      openApiKey,
      "open_api_key",
      "open_api_key",
      'echo "fd=$P8_FD_OPEN"',
      'echo "path=[$P8_FILE]"',
      `echo "left=$(ls -1 "$TMPDIR" | wc -l | tr -d ' ')"`,
    ].join("\n");
    const result = runShell(harness);
    assert.equal(result.status, 0, result.stderr);
    assert.match(result.stdout, /fd=1/, "the key must be opened exactly once");
    assert.match(result.stdout, /path=\[\]/, "the key file must not stay at a path");
    assert.match(
      result.stdout,
      /left=0/,
      `no copy of the key may be left in the temp directory: ${result.stdout}`,
    );
  } finally {
    rmSync(directory, { recursive: true, force: true });
  }
});

// The store is the only source (owner ruling, November 22, 2026):  the
// notarization credentials and the keychain profile are the store's
// answers, and an inherited value is cleared before the read.
test("the notarization credentials are resolved from the store only", () => {
  // The Infisical leg reads through the shared scoped reader, with the
  // folder the names live in and the consumer's own account.  The retired
  // command must not come back.
  assert.match(localScript, /fleet_secret_get APPLE_API_KEY_P8/);
  assert.match(localScript, /fleet_secret_get APPLE_API_KEY_ID/);
  assert.match(localScript, /fleet_secret_get APPLE_API_ISSUER_ID/);
  assert.match(localScript, /fleet-infisical-read\.sh/);
  assert.match(localScript, /NOTARY_SECRET_FOLDER="\/asc"/);
  assert.doesNotMatch(localScript, /fleet-secrets/);
  const resolver = localScript.indexOf("resolve_notary_credentials");
  const call = localScript.indexOf("resolve_notary_credentials\n");
  assert.ok(resolver !== -1 && call !== -1, "the resolver must run before notarization");
  // The keychain profile is named by the store:  there is no default
  // profile and no ambient fallback.
  assert.match(localScript, /--keychain-profile/);
  assert.match(localScript, /fleet_secret_get NOTARY_PROFILE/);
  assert.doesNotMatch(localScript, /NOTARY_PROFILE:-AC_PASSWORD/);
  // An inherited copy of any of these names is cleared before the read.
  assert.match(localScript, /unset NOTARY_PROFILE/);
  assert.match(localScript, /unset APPLE_API_KEY_P8 APPLE_API_KEY_ID APPLE_API_ISSUER_ID/);
  // The Sentry DSN is the store's answer as well.
  assert.match(localScript, /unset SENTRY_DSN/);
});

// XcodeGen REWRITES the Mac Info.plist and the Mac entitlements file from
// the target's `info:` and `entitlements:` blocks in ios/project.yml.  A key
// that lives only in the generated file is therefore dropped the next time
// `xcodegen generate` runs, and both the release script and the native
// release workflow run that before the archive is built.  macOS TERMINATES an
// app that asks for a permission whose usage description is missing, so a
// privacy string that only lives in the plist takes the Mac app down with a
// crash instead of a permission refusal.  These tests pin the declarations
// to the project file, which is the only place that survives a regeneration.
const projectYml = parseYaml(readFileSync(join(ROOT, "ios/project.yml"), "utf8"));
const macTarget = projectYml.targets.BotFleetMac;
const macInfoProperties = macTarget?.info?.properties ?? {};
const macEntitlementProperties = macTarget?.entitlements?.properties ?? {};
const macPlist = readFileSync(join(ROOT, "ios/MacApp/Info.plist"), "utf8");
const macEntitlements = readFileSync(join(ROOT, "ios/MacApp/BotFleetMac.entitlements"), "utf8");

/** A plist entry, matched with the whitespace XcodeGen actually writes. */
function plistHas(document, key, value) {
  const escaped = value.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
  // A boolean is written as a self-closing tag, a string as an open/close pair.
  const selfClosing = new RegExp(`<key>${key}</key>\\s*<(?:string|true|false)\\s*/>`);
  const withValue = new RegExp(
    `<key>${key}</key>\\s*<(?:string|true|false)>[^<]*${escaped}[^<]*</(?:string|true|false)>`,
  );
  return selfClosing.test(document) || withValue.test(document);
}

test("the Mac app declares its privacy strings in the project, not only in the generated plist", () => {
  for (const key of ["NSMicrophoneUsageDescription", "NSSpeechRecognitionUsageDescription"]) {
    const declared = macInfoProperties[key];
    assert.equal(
      typeof declared,
      "string",
      `${key} must be declared under targets.BotFleetMac.info.properties, or xcodegen drops it`,
    );
    assert.ok(declared.trim().length > 0, `${key} must not be empty`);
    assert.ok(
      plistHas(macPlist, key, declared.trim()),
      `the generated plist must carry the declared ${key}`,
    );
  }
});

test("the Mac app declares the audio-input entitlement in the project", () => {
  assert.equal(
    macEntitlementProperties["com.apple.security.device.audio-input"],
    true,
    "the audio-input entitlement must be declared under targets.BotFleetMac.entitlements.properties",
  );
  assert.ok(
    plistHas(macEntitlements, "com.apple.security.device.audio-input", ""),
    "the generated entitlements file must carry the declared audio-input entitlement",
  );
});

test("the Mac app declares its version keys in the project", () => {
  assert.equal(macInfoProperties.CFBundleShortVersionString, "$(MARKETING_VERSION)");
  assert.equal(macInfoProperties.CFBundleVersion, "$(CURRENT_PROJECT_VERSION)");
});

test("the Mac app declares the botfleet URL scheme in the project, not only in the generated plist", () => {
  // The scheme is the whole route for a deep link.  Without it macOS never
  // delivers a botfleet:// URL to the app, so the settings router and the
  // voice failure recovery link are both unreachable.
  const declared = macInfoProperties.CFBundleURLTypes;
  assert.ok(
    Array.isArray(declared) && declared.length > 0,
    "CFBundleURLTypes must be declared under targets.BotFleetMac.info.properties, or xcodegen drops it",
  );
  const schemes = declared.flatMap((entry) => entry?.CFBundleURLSchemes ?? []);
  assert.ok(
    schemes.includes("botfleet"),
    "the Mac bundle must register the botfleet scheme",
  );
  assert.match(
    macPlist,
    /<key>CFBundleURLTypes<\/key>[\s\S]*?<string>botfleet<\/string>/,
    "the generated plist must carry the declared botfleet scheme",
  );
});

test("the release path regenerates the Mac plist, so the plist cannot be the only home of a key", () => {
  // This is the reason the declarations above exist.  If the release stopped
  // regenerating the plist, the declarations would be redundant rather than
  // wrong, so assert the regeneration is still there.
  assert.match(localScript, /xcodegen generate/);
  assert.match(workflow, /xcodegen generate/);
});

// The optional native headless host (BF-2635) rides the same dispatch as an
// opt-in job and shares what the app's release is pinned to:  one commit, one
// planned build, one Developer ID certificate.  Its separation from the GUI
// release is proved in scripts/native-host-independent-path.node-test.mjs;
// these hold the host job to the release's own pins.
test("the optional native host is built from the pinned commit with its own captured build and the app certificate", () => {
  const parsed = parseYaml(workflow);
  const host = parsed.jobs["mac-native-host"];
  const checkout = host.steps.find((step) => String(step.uses).startsWith("actions/checkout"));
  assert.equal(checkout.with.ref, "${{ needs.prepare.outputs.sha }}");
  assert.equal(checkout.with["persist-credentials"], false);
  assert.equal(checkout.uses, parsed.jobs["mac-native"].steps[0].uses);
  assert.equal(host.env.DEVELOPER_DIR, parsed.jobs["mac-native"].env.DEVELOPER_DIR);
  assert.ok(host.steps.some((step) => step.run === "bash scripts/ios-assert-xcode.sh 27.0"));
  const packager = host.steps.find((step) => step.name === "Package, sign and notarize the native host");
  assert.equal(packager.env.BUILD, "${{ steps.host_identity.outputs.build }}");
  assert.match(packager.run, /--build "\$BUILD"/);
  // The packager reads the notarization credentials itself, with the lane's
  // own read token and from the folder that token covers.  The APPLE trio is
  // never handed to it through the environment, so no step here carries it.
  assert.equal(packager.env.INFISICAL_NATIVE_RELEASE_READ_TOKEN, "${{ secrets.INFISICAL_NATIVE_RELEASE_READ_TOKEN }}");
  assert.deepEqual(Object.keys(packager.env).sort(), ["BUILD", "INFISICAL_NATIVE_RELEASE_READ_TOKEN"]);
  // It signs through the throwaway keychain the import step fills, with the
  // identity selector the app's archive uses, and it never builds unsigned.
  assert.match(packager.run, /--sign-identity "Developer ID Application"/);
  assert.match(packager.run, /--keychain "\$RUNNER_TEMP\/native-host\.keychain-db"/);
  assert.doesNotMatch(packager.run, /--unsigned-dev/);
  const imported = host.steps.find((step) => step.name === "Import the Developer ID certificate into a throwaway keychain");
  assert.match(imported.run, /KEYCHAIN="\$RUNNER_TEMP\/native-host\.keychain-db"/);
  const certificate = host.steps.find((step) => step.uses === "./.github/actions/infisical-secrets");
  assert.equal(certificate.name, "Load the Developer ID certificate for the native host");
  assert.deepEqual(certificate.with.names.split(/\s+/), ["MAC_CERT_P12_BASE64", "MAC_CERT_PASSWORD"]);
  assert.equal(certificate.with.required, certificate.with.names);
  // The output lands outside the checkout:  the packager refuses to write
  // inside the repository, and it refuses a dirty tree for a release build.
  assert.match(packager.run, /--repo-root \./);
  assert.match(packager.run, /--output "\$RUNNER_TEMP\/native-host"/);
});

test("the native host artifact is verified against the pins before anything is uploaded, and re-checked before it is attached", () => {
  const parsed = parseYaml(workflow);
  const host = parsed.jobs["mac-native-host"];
  const names = host.steps.map((step) => step.name);
  const order = ["Package, sign and notarize the native host",
    "Verify the packaged native host against the pinned commit and build", "Stage the native host artifact and its receipt"];
  const positions = order.map((name) => names.indexOf(name));
  assert.ok(positions.every((position, index) => position > (positions[index - 1] ?? -1)), `host steps run out of order: ${names.join(", ")}`);
  // The upload is the last step of the job, and its artifact is its own.
  const upload = host.steps.at(-1);
  assert.ok(String(upload.uses).startsWith("actions/upload-artifact"));
  assert.equal(upload.with.name, "${{ steps.host_identity.outputs.artifact }}");
  assert.notEqual(upload.with.name, parsed.jobs["mac-native"].steps.at(-1).with.name);
  const verify = host.steps.find((step) => step.id === "verify");
  assert.equal(verify.env.SOURCE_COMMIT, "${{ needs.prepare.outputs.sha }}");
  assert.equal(verify.env.BUILD, "${{ steps.host_identity.outputs.build }}");
  assert.match(verify.run, /verify-native-host-artifact\.mjs release "\$RUNNER_TEMP\/native-host" \\\n\s+--source "\$SOURCE_COMMIT" --build "\$BUILD"\)" \|\| \{/);
  const staged = host.steps.find((step) => step.name === "Stage the native host artifact and its receipt");
  assert.equal(staged.env.ARTIFACT, "${{ steps.verify.outputs.artifact }}");
  assert.match(staged.run, /cp "\$RUNNER_TEMP\/native-host\/\$ARTIFACT" "\$RUNNER_TEMP\/native-host-upload\/"/);

  const attach = parsed.jobs["native-host-draft"];
  assert.equal(attach.steps.find((step) => String(step.uses).startsWith("actions/download-artifact")).with.name, "${{ needs.mac-native-host.outputs.upload_artifact }}");
  const recheck = attach.steps.find((step) => step.name === "Verify the downloaded bytes are the ones the macOS job verified");
  assert.equal(recheck.env.ARTIFACT_SHA256, "${{ needs.mac-native-host.outputs.artifact_sha256 }}");
  assert.match(recheck.run, /release host-assets \\\n\s+--source "\$SOURCE_COMMIT" --build "\$BUILD" \\\n\s+--expect-artifact-sha256 "\$ARTIFACT_SHA256" --no-mount/);
  const attachNames = attach.steps.map((step) => step.name);
  assert.ok(attachNames.indexOf(recheck.name) < attachNames.indexOf("Attach the native host artifact to the draft"));
  const attachStep = attach.steps.find((step) => step.name === "Attach the native host artifact to the draft");
  assert.equal(attachStep.env.ARTIFACT, "${{ needs.mac-native-host.outputs.artifact }}");
  // The same tag the app's draft job uploads to, the same draft guard, and
  // only the verified artifact:  the receipt stays an Actions artifact.
  assert.equal(attachStep.env.GUI_TAG, "${{ needs.draft.outputs.tag }}");
  assert.match(attachStep.run, /gh api "repos\/\$RELEASES_REPO\/releases\/\$RELEASE_ID"/);
  assert.match(attachStep.run, /gh release upload "\$tag" "\$ARTIFACT" --repo "\$RELEASES_REPO"/);
  assert.doesNotMatch(attachStep.run, /--clobber/);
});

/** Run the host job's verify step in real bash against a stand-in for the verifier, so the shipped step text is what is exercised. */
function runHostVerifyStep(verifierStatus, verifierStdout) {
  const step = parseYaml(workflow).jobs["mac-native-host"].steps.find((entry) => entry.id === "verify");
  const directory = mkdtempSync(join(tmpdir(), "botfleet-native-host-verify-"));
  try {
    const bin = join(directory, "bin"), spoken = join(directory, "verifier.out"), output = join(directory, "github-output");
    mkdirSync(bin);
    writeFileSync(spoken, verifierStdout);
    writeFileSync(output, "");
    writeFileSync(join(bin, "node"), '#!/bin/sh\ncat "${SPOKEN}"\nexit "${VERIFIER_STATUS}"\n', { mode: 0o755 });
    const result = runShell(
      `export PATH="${bin}:$PATH"\nexport SPOKEN="${spoken}" VERIFIER_STATUS=${verifierStatus}\n` +
        `export RUNNER_TEMP="${directory}" GITHUB_OUTPUT="${output}" SOURCE_COMMIT=${"a".repeat(40)} BUILD=202611270252\n` +
        step.run);
    return { status: result.status, stdout: result.stdout, stderr: result.stderr, output: readFileSync(output, "utf8") };
  } finally {
    rmSync(directory, { recursive: true, force: true });
  }
}

test("the host verify step hands the verifier's artifact and digest onward, and stops the job when the verifier refuses", () => {
  const digest = "b".repeat(64), artifact = "BotFleetNativeHost-0.1.0-202611270252.dmg";
  const passing = [
    `PASS native host artifact ${artifact}: source ${"a".repeat(40)}, build 202611270252, arm64+x86_64, developer-id, signature verified, mounted and verified.`,
    `artifact=${artifact}`,
    `artifact_sha256=${digest}`,
  ].join("\n");
  const ok = runHostVerifyStep(0, passing);
  assert.equal(ok.status, 0, ok.stderr);
  assert.match(ok.stdout, /^PASS native host artifact/m);
  assert.equal(ok.output, `artifact=${artifact}\nartifact_sha256=${digest}\n`);
  // A refusal fails the step, and publishes no artifact or digest for a later
  // job to attach.
  const refused = runHostVerifyStep(1, "");
  assert.equal(refused.status, 1);
  assert.equal(refused.output, "");
  assert.match(refused.stdout + refused.stderr, /did not verify against the pinned commit and build/);
  // A pass line without a digest is not a pass:  the step fails rather than
  // exporting an empty pin.
  const truncated = runHostVerifyStep(0, `PASS native host artifact x.\nartifact=${artifact}\n`);
  assert.equal(truncated.status, 1);
  assert.equal(truncated.output, "");
});
