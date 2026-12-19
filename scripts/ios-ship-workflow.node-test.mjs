import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { copyFileSync, readFileSync, mkdtempSync, mkdirSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import test from "node:test";

const ROOT = join(dirname(fileURLToPath(import.meta.url)), "..");

function read(rel) {
  return readFileSync(join(ROOT, rel), "utf8");
}

function extractPushPaths(block) {
  return [...block.matchAll(/^\s+-\s+['"]?([^'"\s]+)['"]?\s*(?:#.*)?$/gm)].map((m) => m[1]);
}

function extractGatePrefixes(block) {
  return [...block.matchAll(/^\s*--path-prefix\s+['"]?([^'"\s]+)['"]?\s*(?:\\\s*)?(?:#.*)?$/gm)].map((m) => m[1]);
}

test("ios-ship.yml targets botfleet / ios on the GitHub-hosted xcode-27 image", () => {
  const yml = read(".github/workflows/ios-ship.yml");
  const wrapper = read("scripts/ios-ship-testflight.sh");
  const prepare = read("scripts/ios-appstore-gm-prepare.sh");

  assert.match(yml, /ios\/\*\*/);
  // The scheduled backstop must watch the same path set as on.push.paths:
  // a merge that only touched ship tooling ships no push-filtered run when
  // its push event is missed, so the gate is the only thing that ships it
  // (owner rule 2026-10-29: "unless they built recently they should
  // automatically build").
  // Self-check (Jay review 2026-10-29): both extractors accept single,
  // double and unquoted values, keep entries with trailing comments, and
  // the gate extractor skips full-line comments.
  assert.deepEqual(
    extractPushPaths("    paths:\n      - 'a/**'\n      - \"b/**\"\n      - c/**\n      - 'd/**' # reason\n"),
    ["a/**", "b/**", "c/**", "d/**"]
  );
  assert.deepEqual(
    extractGatePrefixes(
      "          # One --path-prefix per on.push.paths entry above\n" +
        "            --path-prefix 'a/**' \\\n" +
        '            --path-prefix "b/**" \\\n' +
        "            --path-prefix c/** \\\n" +
        "            --path-prefix 'd/**' # reason\n"
    ),
    ["a/**", "b/**", "c/**", "d/**"]
  );
  const pushStart = yml.indexOf("\n    paths:");
  const pushEnd = yml.indexOf("\n  workflow_dispatch:");
  const ignoreAt = yml.indexOf("\n    paths-ignore:", pushStart);
  const pushBlock = yml.slice(pushStart, ignoreAt !== -1 && ignoreAt < pushEnd ? ignoreAt : pushEnd);
  const pushPaths = extractPushPaths(pushBlock);
  assert.ok(pushPaths.length >= 9, `expected the full push path set, got ${pushPaths.length}`);
  const gateStep = yml.slice(
    yml.indexOf("name: Scheduled ship gate"),
    yml.indexOf("- name: Assert stable Xcode")
  );
  const gatePrefixes = extractGatePrefixes(gateStep);
  for (const p of pushPaths) {
    assert.ok(gatePrefixes.includes(p), `gate must watch push path ${p}`);
  }
  assert.equal(
    gatePrefixes.length,
    pushPaths.length,
    "gate watches exactly the push path set (no fewer, no extras)"
  );
  assert.match(read("scripts/ios-fleet/scheduled-ship-gate.sh"), /repeatable/);
  assert.match(yml, /scripts\/ios-fleet\/\*\*/);
  assert.match(yml, /runs-on:\s*xcode-27\s*$/m);
  assert.doesNotMatch(yml, /runs-on:\s*macos-latest/);
  assert.doesNotMatch(yml, /runs-on:\s*\[self-hosted/);
  assert.match(yml, /DEVELOPER_DIR:\s*\/Applications\/Xcode_27\.0\.app\/Contents\/Developer/);
  assert.match(yml, /bash scripts\/ios-assert-xcode\.sh 27\.0/);
  // Standing TestFlight testers: emails only from the secret, never a red ship.
  assert.match(yml, /name: Sync standing TestFlight testers/);
  assert.match(yml, /ASC_STANDING_TESTERS:\s*\$\{\{\s*secrets\.ASC_STANDING_TESTERS\s*\}\}/);
  assert.match(yml, /ensure-standing-testers "\$appleid"/);
  assert.match(yml, /::add-mask::/);
  const syncStep = yml.slice(yml.indexOf("name: Sync standing TestFlight testers"));
  assert.match(syncStep, /continue-on-error:\s*true/);
  assert.match(read("scripts/ios-fleet/asc-api.mjs"), /method === "ensure-standing-testers"/);
  // Safety rails against a misconfigured secret: cap the list, reject malformed
  // entries, and never fail the ship when the appleId lookup breaks.
  assert.match(read("scripts/ios-fleet/asc-api.mjs"), /emails\.length\s*>\s*5/);
  assert.match(read("scripts/ios-fleet/asc-api.mjs"), /EMAIL_RE\s*=/);
  assert.match(syncStep, /appleid_rc/);
  // Reuse a tester stored with different letter case (create answers 409), and
  // never skip the review submission silently when buildBetaDetail can't be read.
  // The recovery helper does the app-scoped lookup, and both 409 paths (create
  // refused, or another app's record refused) go through it.
  assert.match(
    read("scripts/ios-fleet/asc-api.mjs"),
    /const recoverFromCrossApp[\s\S]*filter\[apps\]=[\s\S]*res\.status === 409[\s\S]*recoverFromCrossApp\(\)[\s\S]*res\.status === 409[\s\S]*recoverFromCrossApp\(\)/
  );
  assert.match(read("scripts/ios-fleet/asc-api.mjs"), /buildBetaDetail`\);\s*if \(!detail\.ok\)/);
  // Every group/tester/build mutation is gated on a successful tester listing.
  assert.match(read("scripts/ios-fleet/asc-api.mjs"), /if \(!inGroupRes\.ok\)/);
  assert.match(read("scripts/ios-fleet/ship-testflight.sh"), /sentry_redact/);
  const shipPath = read("scripts/ios-fleet/ship-testflight.sh");
  assert.match(
    shipPath,
    /export PATH="\/usr\/bin:\/bin:\/usr\/sbin:\/sbin:\/opt\/homebrew\/bin:\/usr\/local\/bin:\$\{PATH\}"/
  );
  // Sentry org is centralized, not triple-hardcoded: verified 2026-10-09 the
  // botfleet project lives in org simple-with-us while the vault token was
  // still scoped to the retired slug jays-services ("organization not found",
  // issue #1023).  A mismatch must name the rotation, never a secret value.
  const shipScript = read("scripts/ios-fleet/ship-testflight.sh");
  assert.match(shipScript, /sentry_org="\$\{SENTRY_ORG:-simple-with-us\}"/);
  assert.doesNotMatch(shipScript, /SENTRY_ORG=simple-with-us/);
  assert.match(shipScript, /sentry_org_mismatch_hint/);
  assert.match(shipScript, /organization not found\|embedded in token/);
  assert.match(shipScript, /mint an org token for/);
  const ci = read(".github/workflows/ci.yml");
  // The unsigned build is a literal xcode-27 job.  The old runner ternary
  // (`ubuntu-latest` or `xcode-27`) was the echo fast path.
  assert.match(ci, /^ {4}runs-on: xcode-27$/m);
  assert.doesNotMatch(ci, /\|\| 'xcode-27' \}\}/);
  assert.match(ci, /DEVELOPER_DIR:\s*\/Applications\/Xcode_27\.0\.app\/Contents\/Developer/);
  assert.match(yml, /fetch-depth:\s*0/);
  assert.match(yml, /cancel-in-progress:\s*false/);
  assert.match(yml, /github\.event\.repository\.fork == false/);
  assert.match(yml, /ios-observe-ship\.mjs bash scripts\/ios-ship-testflight\.sh/);
  assert.doesNotMatch(yml, /--force-ship/);
  assert.match(yml, /ios-appstore-gm-prepare\.sh/);
  // Signing material comes from Infisical prod, through the shared
  // composite action; identity stays on GitHub -- a read-only service token
  // scoped to this project, environment and folder, NOT the machine
  // identity this pipeline used to hold.
  assert.match(yml, /Load Infisical signing secrets/);
  assert.match(yml, /secrets\.INFISICAL_PROJECT_ID/);
  assert.match(yml, /secrets\.INFISICAL_IOS_SHIP_READ_TOKEN/);
  assert.doesNotMatch(yml, /secrets\.INFISICAL_UNIVERSAL_AUTH_CLIENT_ID/);
  assert.doesNotMatch(yml, /secrets\.INFISICAL_UNIVERSAL_AUTH_CLIENT_SECRET/);
  assert.match(yml, /uses:\s*\.\/\.github\/actions\/infisical-secrets/);
  assert.match(yml, /APPLE_API_KEY_ID/);
  assert.match(yml, /IOS_CERT_P12_BASE64/);
  // SENTRY_DSN and SENTRY_AUTH_TOKEN come from Infisical prod at ship time,
  // with the GitHub secret as a synced fallback read from step env -- never
  // a job-level `secrets.SENTRY_DSN`, which is re-applied per step and
  // would fight the later GITHUB_ENV write. The actual warning text now
  // lives in scripts/infisical-fetch.mjs (asserted below), not the yml.
  assert.match(yml, /GH_FALLBACK_SENTRY_DSN/);
  assert.match(yml, /GH_FALLBACK_SENTRY_AUTH_TOKEN/);
  assert.doesNotMatch(yml, /^\s*SENTRY_DSN:\s*\$\{\{\s*secrets\.SENTRY_DSN\s*\}\}\s*$/m);
  assert.doesNotMatch(yml, /^\s*SENTRY_AUTH_TOKEN:\s*\$\{\{\s*secrets\.SENTRY_AUTH_TOKEN\s*\}\}\s*$/m);
  assert.doesNotMatch(yml, /secrets\.APPLE_API_KEY_ID/);
  assert.doesNotMatch(yml, /secrets\.APPLE_API_ISSUER_ID/);
  assert.doesNotMatch(yml, /secrets\.APPLE_API_KEY_P8_BASE64/);
  assert.doesNotMatch(yml, /secrets\.IOS_CERT_P12_BASE64/);
  assert.doesNotMatch(yml, /secrets\.IOS_CERT_PASSWORD/);
  assert.doesNotMatch(yml, /secrets\.ASC_KEY_ID/);
  assert.doesNotMatch(yml, /if:.*secrets\./);
  assert.match(yml, /cron:\s*'18,48 \* \* \* \*'/);
  assert.match(yml, /workflow_dispatch/);
  assert.match(yml, /xcodegen/);
  assert.doesNotMatch(yml, /ios-v\*/);
  assert.doesNotMatch(yml, /extra-ship/);
  assert.doesNotMatch(yml, /CloudAgent/);
  assert.doesNotMatch(yml, /Composer/);
  assert.doesNotMatch(yml, /IOS_PROVISIONING_PROFILE/);
  assert.doesNotMatch(yml, /--allow-dirty/);
  assert.doesNotMatch(yml, /--allow-unverified-seq/);
  assert.doesNotMatch(yml, /--version /);
  assert.doesNotMatch(yml, /plan-build|--plan-build-only|--build /);
  assert.match(yml, /IOS_DEFER_SENTRY_RECEIPT: "1"/);
  assert.match(yml, /BUILD: \$\{\{ steps\.ship\.outputs\.ios_ship_build \}\}/);

  // CI invokes the complete package test chain; ci-change-scope checks that
  // workflow contract.  Keep this ship contract included in the same chain.
  const testChain = JSON.parse(read("package.json")).scripts.test.split("&&").map((part) => part.trim());
  assert.ok(testChain.includes("pnpm test:ios-ship"));

  const project = read("ios/project.yml");
  assert.match(project, /DEVELOPMENT_TEAM:\s*CC8UTF7ATG/);
  assert.match(project, /PRODUCT_BUNDLE_IDENTIFIER:\s*app\.botfleet\.ios/);
  assert.match(project, /MARKETING_VERSION:\s*"0\.1\.0"/);
  assert.match(project, /CURRENT_PROJECT_VERSION:\s*"202610290000"/);
  assert.match(project, /configs:\s*\n\s*Release:\s*\n\s*CODE_SIGN_STYLE:\s*Manual/);
  assert.match(project, /PROVISIONING_PROFILE_SPECIFIER:\s*"BotFleet iOS App Store \(API\)"/);
  assert.match(project, /PROVISIONING_PROFILE_SPECIFIER:\s*"BotFleet Widgets App Store \(API\)"/);
  assert.match(project, /INFOPLIST_KEY_CFBundleDisplayName:\s*BotFleet\r?\n/);
  assert.match(project, /INFOPLIST_KEY_CFBundleDisplayName:\s*BotFleet Widgets/);
  assert.match(yml, /IOS_MANUAL_SIGN:\s*"1"/);
  assert.match(yml, /scripts\/ios-install-appstore-profiles\.sh/);
  assert.match(project, /projectFormat:\s*xcode16_3/);
  assert.match(project, /xcodeVersion:\s*'27\.0'/);
  assert.match(project, /postGenCommand:\s*bash \.\.\/scripts\/ios-xcodegen-post\.sh/);
  assert.match(project, /IPHONEOS_DEPLOYMENT_TARGET:\s*'27\.0'/);
  assert.match(project, /INFOPLIST_KEY_LSApplicationCategoryType:\s*public\.app-category\.developer-tools/);
  // The shipped category is info.properties (XcodeGen writes App/Info.plist);
  // INFOPLIST_KEY_* only mirrors it for Xcode's General > App Category picker.
  assert.match(project, /^\s+LSApplicationCategoryType:\s*public\.app-category\.developer-tools\s*$/m);
  assert.match(read("scripts/ios-xcodegen-post.sh"), /objectVersion = 100/);
  assert.match(read("scripts/ios-xcodegen-post.sh"), /Xcode 27\.0/);

  assert.match(wrapper, /scripts\/ios-fleet\/ship-testflight\.sh/);
  assert.match(wrapper, /IN_REPO="\$\{ROOT\}\/scripts\/ios-fleet\/ship-testflight\.sh"/);
  assert.match(wrapper, /if \[\[ -f "\$IN_REPO" \]\]/);
  assert.match(wrapper, /exec bash "\$IN_REPO" botfleet --repo-root "\$ROOT"/);
  assert.match(wrapper, /botfleet --repo-root/);
  assert.doesNotMatch(wrapper, /--force-ship/);
  // The plan-build job captures this wrapper's stdout as the 12-digit build,
  // so every diagnostic it prints must go to stderr (PR #1404 review).
  for (const line of wrapper.split("\n")) {
    if (line.includes("[ios-ship]") && /(echo|\bsed\b)/.test(line)) assert.match(line, />&2/);
  }

  assert.match(prepare, /APPLE_API_KEY_P8_BASE64/);
  assert.match(prepare, /IOS_CERT_P12_BASE64/);
  assert.doesNotMatch(prepare, /echo "\$ASC_KEY_P8"/);
  assert.doesNotMatch(prepare, /echo "\$APPLE_API_KEY_P8/);
  assert.doesNotMatch(prepare, /echo "\$IOS_DIST_P12/);
  assert.doesNotMatch(prepare, /echo "\$IOS_CERT_P12/);
});

test("ios-ship.yml restores and saves ship state with run_attempt and drops stale lockdirs", () => {
  const yml = read(".github/workflows/ios-ship.yml");
  assert.match(yml, /uses: actions\/cache\/restore@/);
  assert.match(yml, /uses: actions\/cache\/save@/);
  assert.doesNotMatch(yml, /uses: actions\/cache@[^\n]*# v6\.1\.0/);
  const shipJob = yml.slice(yml.indexOf("  ship:"), yml.indexOf("  report-sentry-deployment:"));
  assert.equal(
    (shipJob.match(/ios-fleet-botfleet-\$\{\{ github\.run_id \}\}-\$\{\{ github\.run_attempt \}\}/g) ?? []).length,
    2,
    "restore and save share one run_id+run_attempt key",
  );
  assert.match(shipJob, /restore-keys:\s*\|\s*\n\s*ios-fleet-botfleet-\$\{\{ github\.run_id \}\}-\s*\n\s*ios-fleet-botfleet-/);
  assert.match(shipJob, /name: Clear stale ship-state lockdirs after cache restore/);
  assert.match(shipJob, /name: Remove ship-state lockdirs before saving cache/);
  assert.equal((shipJob.match(/\*\.lockdir/g) ?? []).length, 2, "both lockdir sweeps glob *.lockdir");
  assert.match(shipJob, /name: Save iOS ship state[\s\S]*if: always\(\)/);
});

test("ios-ship.yml skips the unvendored icon audit only on the hosted ship step", () => {
  const yml = read(".github/workflows/ios-ship.yml");
  const shipStep = yml.slice(
    yml.indexOf("name: Ship BotFleet to TestFlight"),
    yml.indexOf("name: Sync standing TestFlight testers")
  );
  assert.ok(shipStep.length > 0, "the Ship BotFleet to TestFlight step is present");
  assert.match(shipStep, /FLEET_ICON_AUDIT:\s*"off"/);
  assert.match(shipStep, /Mac-side fleet tool/);
  assert.match(shipStep, /not vendored/);
  assert.match(shipStep, /hosted ship cannot run it/);
  assert.match(shipStep, /default block gate/);
  assert.equal((yml.match(/FLEET_ICON_AUDIT:/g) || []).length, 1);
});

test("wrapper --plan-build-only keeps stdout clean for the plan-build capture", () => {
  // Git bash on windows-latest may exist while /usr/bin/python3 does not.
  if (process.platform === "win32") return;
  // IOS_FLEET_NODE=/bin/false makes the ASC client fail immediately, so this
  // proves the stdout/stderr split without touching the network: the wrapper
  // must fail with empty stdout and the diagnosis on stderr.  Before the
  // PR #1404 fix, the "using in-repo fleet script" line went to stdout and
  // broke the workflow's 12-digit validation on every run.
  const tmp = mkdtempSync(join(tmpdir(), "ios-plan-stdout-"));
  try {
    const run = spawnSync("bash", [join(ROOT, "scripts/ios-ship-testflight.sh"), "--plan-build-only"], {
      encoding: "utf8",
      env: { PATH: process.env.PATH || "", HOME: tmp, IOS_FLEET_NODE: "/bin/false" },
    });
    if (run.error && run.error.code === "ENOENT") {
      return;
    }
    assert.notEqual(run.status, 0);
    assert.equal(run.stdout, "");
    assert.match(run.stderr, /using in-repo fleet script/);
  } finally {
    rmSync(tmp, { recursive: true, force: true });
  }
});

test("the shared Infisical action masks every value, warns rather than fails on a non-required empty name, and never prints one", () => {
  const action = read(".github/actions/infisical-secrets/action.yml");
  const fetcher = read("scripts/infisical-fetch.mjs");

  assert.match(action, /Fetch named secrets from Infisical/);
  assert.match(action, /run:\s*node "\$GITHUB_ACTION_PATH\/\.\.\/\.\.\/\.\.\/scripts\/infisical-fetch\.mjs"/);

  // Every resolved value (Infisical or GH_FALLBACK_<NAME>) is masked before
  // anything else touches it.
  assert.match(fetcher, /::add-mask::\$\{line\}/);
  // A name missing everywhere warns by default -- required is the only
  // path that fails the job, and it fails by throwing (a non-zero exit at
  // the CLI entry point), never a silent skip.
  assert.match(fetcher, /::warning::\$\{message\}/);
  assert.match(fetcher, /::error::\$\{message\}/);
  assert.match(fetcher, /is empty after the Infisical \$\{environment\} export and the GitHub secret fallback/);
  assert.match(fetcher, /required\.has\(name\)/);
  assert.match(fetcher, /Missing required Infisical name\(s\)/);
  // Managed CI never authenticates a machine identity.
  assert.doesNotMatch(fetcher, /universal-auth\/login|loginUniversalAuth/);
  assert.doesNotMatch(action, /inputs\.client-id|inputs\.client-secret/);
});

test("retired ios-testflight.yml is gone so hosted ships do not double-upload", () => {
  let existed = false;
  try {
    read(".github/workflows/ios-testflight.yml");
    existed = true;
  } catch (err) {
    assert.equal(err.code, "ENOENT");
  }
  assert.equal(existed, false);
});

test("vendored ios-fleet ships app.botfleet.ios on the 1.0.N train", () => {
  const apps = JSON.parse(read("scripts/ios-fleet/apps.json"));
  const botfleet = apps.apps.botfleet;
  assert.equal(apps.teamId, "CC8UTF7ATG");
  assert.equal(botfleet.bundleId, "app.botfleet.ios");
  assert.equal(botfleet.scheme, "BotFleet");
  assert.equal(botfleet.appleId, 6820175685);
  assert.equal(botfleet.xcodegenDir, "ios");
  assert.match(botfleet.marketingVersionDefault, /^1\.0\.\d+$/);
  assert.equal(botfleet.fixedMarketingVersion, "0.1.0");
  assert.deepEqual(botfleet.extraBundleIds, ["app.botfleet.ios.widgets"]);
  assert.equal(Object.keys(apps.apps).join(","), "botfleet");

  const ship = read("scripts/ios-fleet/ship-testflight.sh");
  // The scheme (owner directive 2026-10-24, AFC-517):  the marketing version
  // is the next patch on the App Store Connect train, and the build number is
  // the repo commit count raised above the App Store Connect floor.  The two
  // numbers are independent, so assert the mechanism, not the retired
  // 1.0.<commit_count> shape.
  assert.match(ship, /MARKETING_VERSION\s+= <prefix>\.<P\+1>/);
  assert.match(ship, /CURRENT_PROJECT_VERSION = the repo commit count/);
  assert.match(ship, /rev-list --count HEAD/);
  assert.match(ship, /botfleet/);
  assert.match(ship, /DEFAULT_MIN_INTERVAL_SEC=3600/);
  assert.match(ship, /FORCE_SHIP=0/);
  assert.match(ship, /MANUAL_SIGN/);
  assert.match(ship, /ios-install-appstore-profiles\.sh/);
  assert.match(ship, /write_manual_export_plists/);
  // The retired UTC stamp must not come back: no build number is minted from
  // the clock, and there is no timestamp fallback for the case where the
  // commit count cannot be read.
  assert.doesNotMatch(ship, /date -u \+%Y%m%d%H%M/);
  assert.doesNotMatch(ship, /utc_build_stamp/);
  assert.match(ship, /-allowProvisioningUpdates/);

  const profileMap = JSON.parse(read("ios/appstore-profiles.json"));
  assert.deepEqual(profileMap, {
    "app.botfleet.ios": "BotFleet iOS App Store (API)",
    "app.botfleet.ios.widgets": "BotFleet Widgets App Store (API)",
  });

  const installer = read("scripts/ios-install-appstore-profiles.sh");
  assert.match(installer, /ensure-appstore-profiles/);
  assert.match(installer, /com\.apple\.security\.application-groups/);
  assert.match(installer, /IOS_REQUIRED_APP_GROUP/);

  const asc = read("scripts/ios-fleet/asc-api.mjs");
  assert.match(asc, /ensure-appstore-profiles/);
});

test("ship-testflight.sh --help lists botfleet and the case accepts it", () => {
  // Git bash on windows-latest may exist while /usr/bin/python3 does not.
  if (process.platform === "win32") return;
  const script = join(ROOT, "scripts/ios-fleet/ship-testflight.sh");
  const bash = spawnSync("bash", [script, "--help"], { encoding: "utf8" });
  if (bash.error && bash.error.code === "ENOENT") {
    return;
  }
  assert.equal(bash.status, 2);
  assert.match(bash.stdout, /botfleet/);
  assert.doesNotMatch(bash.stderr, /unknown arg: botfleet/);

  const accepted = spawnSync("bash", [script, "botfleet", "--help"], {
    encoding: "utf8",
  });
  assert.equal(accepted.status, 2);
  assert.doesNotMatch(accepted.stderr, /unknown arg: botfleet/);
  assert.match(accepted.stdout, /botfleet/);

  const rejected = spawnSync("bash", [script, "not-an-app"], {
    encoding: "utf8",
  });
  assert.notEqual(rejected.status, 0);
  assert.match(rejected.stderr, /unknown app key or incomplete registry: not-an-app/);
});

test("scheduled-ship-gate skips empty last-ship on schedule", () => {
  if (process.platform === "win32") return;
  const script = join(ROOT, "scripts/ios-fleet/test-scheduled-ship-gate.sh");
  const run = spawnSync("bash", [script], { encoding: "utf8" });
  assert.equal(run.status, 0, run.stdout + run.stderr);
  assert.match(run.stdout, /scheduled-ship-gate: all tests passed/);
});

// A GitHub-hosted macos-latest runner has no Infisical machine identity. Before
// 2026-10-02 asc-api.mjs read ONLY the local credential file, so a
// runner holding a perfectly good APPLE_API_* credential in the environment
// still could not authenticate -- and ship-testflight.sh piped asc-api.mjs's
// stderr to /dev/null, so the reason never reached the run log.
test("asc-api.mjs resolves its credential from the store only", () => {
  const asc = read("scripts/ios-fleet/asc-api.mjs");
  assert.match(asc, /function resolveCredential/);
  // The store is the only source (owner ruling, November 22, 2026):  the
  // environment carries no copy of a value, so none of these names is read.
  assert.doesNotMatch(asc, /process[.]env[.]ASC_KEY_ID/);
  assert.doesNotMatch(asc, /process[.]env[.]ASC_KEY_P8/);
  assert.doesNotMatch(asc, /process[.]env[.]APPLE_API_KEY_ID/);
  assert.doesNotMatch(asc, /process[.]env[.]APPLE_API_KEY_P8_BASE64/);
  // The store is read through the shared scoped reader, with the folder and
  // the consumer's own account (AFC-359).
  assert.match(asc, /scopedRead[(]"ASC_KEY_ID", folder, account[)]/);
  assert.match(asc, /scopedRead[(]"ASC_ISSUER_ID", folder, account[)]/);
  assert.match(asc, /scopedRead[(]"ASC_KEY_P8", folder, account[)]/);
  assert.doesNotMatch(asc, /homedir[(][)], "[.]secrets"/);
  // The material may be a PEM or the base64 of one, and both are parsed
  // before they are accepted.
  assert.match(asc, /Buffer[.]from[(]cleaned, "base64"[)]/);
  assert.match(asc, /normalizePrivateKey/);
  // Never print a value -- only the source and the key-id LENGTH.
  assert.match(asc, /key id length/);
  assert.doesNotMatch(asc, /console[.](log|error)[(][^)]*privateKeyPem/);
});

test("asc-api.mjs never reads a named path as a credential source", () => {
  // AFC-459 (Kody rule 42 on the CodeCaps PR #271 review):  a path on disk
  // is not an approved secret source, so the client never reads one.  The
  // shell layer owns the credential and hands the key over in the environment.
  const asc = read("scripts/ios-fleet/asc-api.mjs");
  assert.doesNotMatch(asc, /process\.env\.ASC_KEY_PATH/);
  assert.doesNotMatch(asc, /fromFile\(/);
  // The message names the path as the wrong thing to reach for.
  assert.match(asc, /ASC_KEY_PATH is not/);
  // Every environment PEM is parsed before it is accepted, so a truncated key
  // is a credential error rather than a signer stack trace.
  assert.match(asc, /normalizePrivateKey/);
  assert.match(asc, /import \{ normalizePrivateKey, writePrivateKeyFile \} from "\.\/asc-key\.mjs"/);
});

test("asc-api.mjs says what it tried instead of failing on a missing file", () => {
  const tmp = mkdtempSync(join(tmpdir(), "asc-nohome-"));
  try {
    const clean = { PATH: process.env.PATH || "", HOME: tmp };
    // No credential anywhere: name every source rather than dying on ENOENT.
    const none = spawnSync(process.execPath, [join(ROOT, "scripts/ios-fleet/asc-api.mjs"), "latest-build-seq", "app.botfleet.ios", "1.0"], {
      encoding: "utf8",
      env: clean,
    });
    assert.equal(none.status, 1);
    assert.match(none.stderr, /no App Store Connect credential found/);
    // The refusal names the store it needed, and the names it looks for.
    assert.match(none.stderr, /The store is the only source/);
    assert.match(none.stderr, /[/]asc/);
    assert.match(none.stderr, /ASC_KEY_ID or APPLE_API_KEY_ID/);

    // A complete environment is not a source:  the client still refuses, and
    // the refusal names the store rather than the environment.
    const bad = spawnSync(process.execPath, [join(ROOT, "scripts/ios-fleet/asc-api.mjs"), "latest-build-seq", "app.botfleet.ios", "1.0"], {
      encoding: "utf8",
      env: {
        ...clean,
        APPLE_API_KEY_ID: "AAAAAAAAAA",
        APPLE_API_ISSUER_ID: "00000000-0000-0000-0000-000000000000",
        APPLE_API_KEY_P8_BASE64: "bm90LWEtcGVt",
      },
    });
    assert.equal(bad.status, 1);
    assert.match(bad.stderr, /no App Store Connect credential found/);
    assert.doesNotMatch(bad.stderr, /bm90LWEtcGVt/, "the environment value reached the output");
  } finally {
    rmSync(tmp, { recursive: true, force: true });
  }
});

test("asc-api.mjs stays dependency-free: it runs from a bare directory with no node_modules", () => {
  // The hosted ios-ship workflow runs this client with plain `node` BEFORE any
  // `pnpm install`, so a package import (zod, an autofix's favorite) throws
  // ERR_MODULE_NOT_FOUND and breaks every TestFlight ship.  Running it from a
  // copy in a temp directory is the only check that cannot resolve a package
  // from this repo's node_modules.
  const src = read("scripts/ios-fleet/asc-api.mjs");
  const specs = [...src.matchAll(/^\s*import\s[^;]*?from\s+["']([^"']+)["']/gm)].map((m) => m[1]);
  assert.deepEqual(specs.filter((spec) => !spec.startsWith("node:") && !spec.startsWith(".")), [], "asc-api.mjs may only import node: builtins");
  const tmp = mkdtempSync(join(tmpdir(), "asc-bare-"));
  try {
    // The copy keeps the checkout's layout, because the client imports the
    // shared reader helper from ../lib:  a missing sibling is
    // ERR_MODULE_NOT_FOUND, which is the same failure this test exists to
    // catch.
    const client = join(tmp, "ios-fleet");
    const lib = join(tmp, "lib");
    mkdirSync(client, { recursive: true });
    mkdirSync(lib, { recursive: true });
    const copy = join(client, "asc-api.mjs");
    writeFileSync(copy, src);
    // The client imports asc-key.mjs, version-plan.mjs and shared-build.mjs, so the bare copy
    // needs them too:  a missing sibling is ERR_MODULE_NOT_FOUND, which is
    // the same failure this test exists to catch.
    writeFileSync(join(client, "asc-key.mjs"), read("scripts/ios-fleet/asc-key.mjs"));
    writeFileSync(join(client, "version-plan.mjs"), read("scripts/ios-fleet/version-plan.mjs"));
    writeFileSync(join(client, "shared-build.mjs"), read("scripts/ios-fleet/shared-build.mjs"));
    writeFileSync(join(lib, "fleet-infisical-read.mjs"), read("scripts/lib/fleet-infisical-read.mjs"));
    // The client reads the store through the shared fetch helper, which sits one
    // level up from scripts/ios-fleet:  a missing sibling is
    // ERR_MODULE_NOT_FOUND, which is the same failure this test exists to catch.
    writeFileSync(join(tmp, "infisical-fetch.mjs"), read("scripts/infisical-fetch.mjs"));
    const run = spawnSync(process.execPath, [copy, "latest-build-seq", "app.botfleet.ios", "1.0"], {
      encoding: "utf8",
      env: { PATH: process.env.PATH || "", HOME: tmp },
    });
    assert.doesNotMatch(run.stderr, /ERR_MODULE_NOT_FOUND|Cannot find (package|module)/);
    assert.match(run.stderr, /no App Store Connect/, "must reach main() and stop on the missing key, not on an import");
  } finally {
    rmSync(tmp, { recursive: true, force: true });
  }
});

test("the ASC version queries surface asc-api stderr and do not require the env file", () => {
  const ship = read("scripts/ios-fleet/ship-testflight.sh");
  // The old line threw away the only diagnostic that says WHY (HTTP 401).
  assert.doesNotMatch(ship, /asc-api\.mjs" latest-build-seq[^\n]*2>\/dev\/null/);
  assert.match(ship, /2>"\$errf"/);
  assert.match(ship, /logerr "asc-patch: \$\{line\}"/);
  assert.match(ship, /logerr "asc-floor: \$\{line\}"/);
  // A missing local credential file is no longer an automatic UNVERIFIED.
  assert.match(ship, /asc_credential_available\(\)/);
  assert.doesNotMatch(ship, /if \[\[ ! -f "\$SECRETS_ENV" \]\]; then\n\s*logerr "asc-seq: no /);
  // Cleanup must not write to the captured-value stream: an `rm` wrapper that
  // reports on stdout once turned a correct sequence into an arithmetic error.
  assert.match(ship, /rm -f "\$errf" >\/dev\/null 2>&1 \|\| true/);
});

test("the version plan is independent:  the marketing version is the next patch, the build is the commit count", () => {
  const ship = read("scripts/ios-fleet/ship-testflight.sh");
  // The three log lines the owner asked for, verbatim.
  assert.match(
    ship,
    /log "version plan: asc_patch=\$\{PLAN_ASC_PATCH\} -> marketing=\$\{MARKETING\}; build floors: train=\$\{PLAN_TRAIN_FLOOR\} app=\$\{PLAN_APP_FLOOR\} commit_count=\$\{PLAN_COMMIT_COUNT\} -> build=\$\{BUILD_NUM\}"/
  );
  assert.match(ship, /log "marketing=\$\{MARKETING\} build=\$\{BUILD_NUM\}"/);
  assert.match(ship, /log "App Store Connect will show this as: \$\{MARKETING\} \(\$\{BUILD_NUM\}\)"/);
  // --build no longer moves the marketing version:  the two numbers are
  // independent, so the build can never be derived from the version.
  assert.doesNotMatch(ship, /MARKETING="\$\{MARKETING_PREFIX\}\.\$\{BUILD_NUM\}"/);
  // The retired floor paths are gone:  App Store Connect is the only record
  // that shipping advances.
  assert.doesNotMatch(ship, /resolve_seq_floor/);
  assert.doesNotMatch(ship, /next_build_seq/);
  assert.doesNotMatch(ship, /local_seq/);
  assert.doesNotMatch(ship, /asc_latest_seq/);
  // The two new App Store Connect queries, and the node seam they run under.
  assert.match(ship, /asc_client latest-marketing-patch/);
  assert.match(ship, /asc_client build-floor/);
  assert.match(ship, /ASC_NODE="\$\{IOS_FLEET_NODE:-node\}"/);
  assert.match(ship, /ASC_PLATFORM="IOS"/);
  // An unreachable App Store Connect is fatal unless the operator opts out.
  assert.match(ship, /die "cannot determine the next marketing version\./);
  assert.match(ship, /die "cannot determine the build floor for \$\{MARKETING\}\./);
  assert.match(ship, /--allow-unverified-seq set; the marketing version is planned from an UNVERIFIED patch \(P=0\)/);
  assert.match(ship, /--allow-unverified-seq set; the build floor is UNVERIFIED \(0\)/);
});

// ---------------------------------------------------------------------------
// Internal TestFlight group (GH #1018): a new bundle ID is a new App Store
// Connect record with no groups, so 14 green ships reached no tester.  These
// tests drive the real helpers in asc-api.mjs against an in-memory fake of the
// handful of App Store Connect endpoints they use.
// ---------------------------------------------------------------------------
function fakeAsc({ groups = [], users = [], testers = [], failCreateGroup = false, usersReadable = true, userPages = null, failUsersPage = -1 } = {}) {
  const state = {
    groups: groups.map((g) => ({ ...g, members: new Set(g.members || []) })),
    testers: testers.map((t) => ({ ...t })),
    calls: []
  };
  let nextId = 100;
  const ok = (data, status = 200) => ({ status, ok: true, parsed: { data }, text: "" });
  const bad = (status, code, detail) => ({ status, ok: false, parsed: { errors: [{ code, detail }] }, text: "" });
  const api = async (method, path, body) => {
    state.calls.push(`${method} ${path.split("?")[0]}`);
    const json = body ? JSON.parse(body) : null;
    if (method === "GET" && /^\/v1\/apps\/\d+\/betaGroups/.test(path)) {
      return ok(state.groups.map((g) => ({ id: g.id, type: "betaGroups", attributes: { name: g.name, isInternalGroup: g.isInternalGroup, hasAccessToAllBuilds: g.hasAccessToAllBuilds } })));
    }
    if (method === "POST" && path === "/v1/betaGroups") {
      if (failCreateGroup) return bad(409, "ENTITY_ERROR", "cannot create");
      const a = json.data.attributes;
      const g = { id: `g${nextId++}`, name: a.name, isInternalGroup: a.isInternalGroup === true, hasAccessToAllBuilds: a.hasAccessToAllBuilds === true, members: new Set(), created: a };
      state.groups.push(g);
      return ok({ id: g.id, type: "betaGroups", attributes: { name: g.name } }, 201);
    }
    if (method === "GET" && (path.startsWith("/v1/users") || path.startsWith("https://api.appstoreconnect.apple.com/v1/users"))) {
      if (userPages) {
        const idx = Number((path.match(/cursor=(\d+)/) || [0, 0])[1]);
        if (idx === failUsersPage) return bad(500, "UNEXPECTED", "page failed");
        const body = { data: userPages[idx].map((u) => ({ type: "users", id: u, attributes: { username: u } })) };
        if (idx + 1 < userPages.length) body.links = { next: `https://api.appstoreconnect.apple.com/v1/users?cursor=${idx + 1}` };
        return { status: 200, ok: true, parsed: body, text: "" };
      }
      return usersReadable ? ok(users.map((u) => ({ type: "users", id: u, attributes: { username: u } }))) : bad(403, "FORBIDDEN", "no");
    }
    let m = path.match(/^\/v1\/betaGroups\/([^/]+)\/betaTesters/);
    if (method === "GET" && m) {
      const g = state.groups.find((x) => x.id === m[1]);
      return ok([...g.members].map((e) => ({ type: "betaTesters", id: `t-${e}`, attributes: { email: e } })));
    }
    // Tester records are per app on Apple's side: an address has one record for
    // each app it was ever added to, and filter[email] alone returns them all.
    m = path.match(/^\/v1\/betaTesters\?filter\[email\]=([^&]+)(?:&filter\[apps\]=(\d+))?/);
    if (method === "GET" && m) {
      const e = decodeURIComponent(m[1]);
      const rows = state.testers.filter((t) => t.email === e && (!m[2] || t.appId === m[2]));
      return ok(rows.map((t) => ({ type: "betaTesters", id: t.id, attributes: { email: t.email } })));
    }
    m = path.match(/^\/v1\/betaGroups\/([^/]+)\/relationships\/betaTesters$/);
    if (method === "POST" && m) {
      const g = state.groups.find((x) => x.id === m[1]);
      const t = state.testers.find((x) => x.id === json.data[0].id);
      if ((t.appId || "1") !== "1") return bad(409, "STATE_ERROR", "Tester(s) cannot be assigned");
      g.members.add(t.email);
      return { status: 204, ok: true, parsed: {}, text: "" };
    }
    if (method === "POST" && path === "/v1/betaTesters") {
      const email = json.data.attributes.email;
      let rec = state.testers.find((t) => t.email === email && (t.appId || "1") === "1");
      if (!rec) {
        rec = { id: `t-${email}`, email, appId: "1" };
        state.testers.push(rec);
      }
      state.groups.find((x) => x.id === json.data.relationships.betaGroups.data[0].id).members.add(email);
      return ok({ type: "betaTesters", id: rec.id }, 201);
    }
    return bad(500, "UNEXPECTED", `${method} ${path}`);
  };
  return { api, state };
}

test("ensureInternalTesterGroup creates an all-builds internal group and adds only App Store Connect users, then is idempotent", async () => {
  const { ensureInternalTesterGroup, INTERNAL_GROUP_NAME } = await import("./ios-fleet/asc-api.mjs");
  const emails = ["alice@example.com", "bob@example.org", "carol@example.net"];
  const { api, state } = fakeAsc({
    groups: [{ id: "ext1", name: "Public Beta", isInternalGroup: false, hasAccessToAllBuilds: null, members: ["alice@example.com"] }],
    users: ["alice@example.com", "carol@example.net"],
    testers: [{ id: "t-alice@example.com", email: "alice@example.com" }]
  });
  const logs = [];
  const warns = [];
  const first = await ensureInternalTesterGroup({ api, appId: "1", emails, log: (m) => logs.push(m), warn: (m) => warns.push(m) });
  assert.equal(first.created, true);
  assert.equal(first.added, 2);
  assert.equal(first.external, 1, "bob is not an ASC user and stays external-only");
  assert.equal(first.warnings, 0);
  assert.deepEqual(warns, []);
  const group = state.groups.find((g) => g.id === first.groupId);
  assert.equal(group.name, INTERNAL_GROUP_NAME);
  assert.equal(group.isInternalGroup, true);
  assert.equal(group.hasAccessToAllBuilds, true, "the group must see every build, with no per-build assignment");
  assert.deepEqual([...group.members].sort(), ["alice@example.com", "carol@example.net"]);
  assert.equal(state.groups.find((g) => g.id === "ext1").members.size, 1, "the external group is untouched");
  assert.ok(!logs.join("\n").match(/alice|bob|carol/), `emails must be masked in logs: ${logs.join(" | ")}`);

  const callsAfterFirst = state.calls.length;
  const second = await ensureInternalTesterGroup({ api, appId: "1", emails, log: (m) => logs.push(m), warn: (m) => warns.push(m) });
  assert.equal(second.created, false);
  assert.equal(second.added, 0);
  assert.equal(second.alreadyIn, 2);
  assert.equal(state.groups.length, 2, "no duplicate group");
  assert.ok(
    state.calls.slice(callsAfterFirst).every((c) => c.startsWith("GET ")),
    "an idempotent re-run only reads"
  );
});

test("ensureInternalTesterGroup reuses an existing all-builds internal group whatever its name", async () => {
  const { ensureInternalTesterGroup } = await import("./ios-fleet/asc-api.mjs");
  const { api, state } = fakeAsc({
    groups: [{ id: "int1", name: "BotFleet Testers", isInternalGroup: true, hasAccessToAllBuilds: true, members: [] }],
    users: ["alice@example.com"],
    testers: [{ id: "t-alice@example.com", email: "alice@example.com" }]
  });
  const out = await ensureInternalTesterGroup({ api, appId: "1", emails: ["alice@example.com"], log: () => {}, warn: () => {} });
  assert.equal(out.created, false);
  assert.equal(out.groupId, "int1");
  assert.equal(out.added, 1);
  assert.ok(!state.calls.includes("POST /v1/betaGroups"), "must not create a second internal group");
});

test("ensureInternalTesterGroup warns loudly when nobody can be an internal tester, and never throws on API failure", async () => {
  const { ensureInternalTesterGroup } = await import("./ios-fleet/asc-api.mjs");
  const none = fakeAsc({ users: ["someone-else@example.com"] });
  const warns = [];
  const out = await ensureInternalTesterGroup({ api: none.api, appId: "1", emails: ["bob@example.org"], log: () => {}, warn: (m) => warns.push(m) });
  assert.equal(out.testers, 0);
  assert.ok(out.warnings >= 1);
  assert.match(warns.join("\n"), /nobody can install builds without Beta App Review/);

  const broken = fakeAsc({ failCreateGroup: true });
  const warns2 = [];
  const out2 = await ensureInternalTesterGroup({ api: broken.api, appId: "1", emails: ["bob@example.org"], log: () => {}, warn: (m) => warns2.push(m) });
  assert.equal(out2.groupId, null);
  assert.match(warns2.join("\n"), /could not create internal group.*create it by hand/);

  // An unreadable user list falls back to trying every email and letting Apple answer.
  const noUsers = fakeAsc({ usersReadable: false });
  const out3 = await ensureInternalTesterGroup({ api: noUsers.api, appId: "1", emails: ["bob@example.org"], log: () => {}, warn: () => {} });
  assert.equal(out3.added, 1);
});

test("ensureInternalTesterGroup reads every page of App Store Connect users, and a failed later page means unreadable, not everyone external", async () => {
  const { ensureInternalTesterGroup } = await import("./ios-fleet/asc-api.mjs");
  // The standing email is only on the SECOND page of users.
  const paged = fakeAsc({ userPages: [["zed@example.com"], ["alice@example.com"]] });
  const out = await ensureInternalTesterGroup({ api: paged.api, appId: "1", emails: ["alice@example.com"], log: () => {}, warn: () => {} });
  assert.equal(out.added, 1, "a user beyond the first page must still be recognised");
  assert.equal(out.external, 0);

  // Page 2 fails after page 1 succeeded: the list is incomplete, so try the email
  // rather than deciding alice is not an ASC user.
  const flaky = fakeAsc({ userPages: [["zed@example.com"], ["alice@example.com"]], failUsersPage: 1 });
  const logs = [];
  const out2 = await ensureInternalTesterGroup({ api: flaky.api, appId: "1", emails: ["alice@example.com"], log: (m) => logs.push(m), warn: () => {} });
  assert.equal(out2.added, 1);
  assert.equal(out2.external, 0, "a partial user list must not push every standing email to external-only");
  assert.match(logs.join("\n"), /could not read App Store Connect users/);
});

test("addTesterToGroup does not attach another app's tester record to this app's group", async () => {
  const { ensureInternalTesterGroup } = await import("./ios-fleet/asc-api.mjs");
  // The first record filter[email] returns belongs to ANOTHER app; assigning it
  // here answers 409 STATE_ERROR.  This is the live failure from 2026-10-09.
  const { api, state } = fakeAsc({
    groups: [{ id: "int1", name: "Internal Testers", isInternalGroup: true, hasAccessToAllBuilds: true, members: [] }],
    users: ["alice@example.com"],
    testers: [
      { id: "t-other-app", email: "alice@example.com", appId: "9" },
      { id: "t-this-app", email: "alice@example.com", appId: "1" }
    ]
  });
  const warns = [];
  const out = await ensureInternalTesterGroup({ api, appId: "1", emails: ["alice@example.com"], log: () => {}, warn: (m) => warns.push(m) });
  assert.deepEqual(warns, []);
  assert.equal(out.added, 1);
  assert.deepEqual([...state.groups[0].members], ["alice@example.com"]);
  assert.equal(state.testers.length, 2, "reused this app's record, created nothing");
});

test("addTesterToGroup falls back to the app-scoped lookup when the create is refused", async () => {
  const { addTesterToGroup } = await import("./ios-fleet/asc-api.mjs");
  const calls = [];
  const api = async (method, path, body) => {
    calls.push(`${method} ${path.split("?")[0]}${path.includes("filter[apps]") ? " (apps)" : ""}`);
    if (method === "POST" && path === "/v1/betaTesters") return { status: 409, ok: false, parsed: { errors: [{ code: "ENTITY_ERROR" }] }, text: "" };
    if (method === "GET" && path.includes("filter[apps]=1&limit=5")) {
      return { status: 200, ok: true, parsed: { data: [{ id: "rec", attributes: { email: "Alice@Example.com" } }] }, text: "" };
    }
    if (method === "POST" && path === "/v1/betaGroups/g1/relationships/betaTesters") {
      assert.equal(JSON.parse(body).data[0].id, "rec");
      return { status: 204, ok: true, parsed: {}, text: "" };
    }
    return { status: 500, ok: false, parsed: {}, text: "" };
  };
  const out = await addTesterToGroup({ api, appId: "1", groupId: "g1", email: "alice@example.com", createFirst: true });
  assert.equal(out.ok, true);
  assert.equal(out.existing, true);
  assert.ok(calls[0] === "POST /v1/betaTesters" && calls[1] === "GET /v1/betaTesters (apps)", calls.join(" > "));
});

test("addTesterToGroup recovers from a 409 on another app's record with this app's own record", async () => {
  const { addTesterToGroup } = await import("./ios-fleet/asc-api.mjs");
  const calls = [];
  const api = async (method, path, body) => {
    calls.push(`${method} ${path.split("?")[0]}`);
    // The app-scoped lookup finds nothing, so the plain lookup returns a record
    // that belongs to another app.
    if (method === "GET" && path.includes("filter[email]=") && path.includes("filter[apps]=1")) {
      return { status: 200, ok: true, parsed: { data: [] }, text: "" };
    }
    if (method === "GET" && path.includes("filter[email]=")) {
      return { status: 200, ok: true, parsed: { data: [{ id: "foreign", attributes: { email: "alice@example.com" } }] }, text: "" };
    }
    if (method === "GET" && path.startsWith("/v1/betaTesters?filter[apps]=1&limit=200")) {
      return { status: 200, ok: true, parsed: { data: [{ id: "own", attributes: { email: "alice@example.com" } }] }, text: "" };
    }
    if (method === "POST" && path === "/v1/betaGroups/g1/relationships/betaTesters") {
      const id = JSON.parse(body).data[0].id;
      return id === "own"
        ? { status: 204, ok: true, parsed: {}, text: "" }
        : { status: 409, ok: false, parsed: { errors: [{ code: "STATE_ERROR", detail: "Tester(s) cannot be assigned" }] }, text: "" };
    }
    return { status: 500, ok: false, parsed: {}, text: "" };
  };
  const out = await addTesterToGroup({ api, appId: "1", groupId: "g1", email: "alice@example.com" });
  assert.equal(out.ok, true, "the 409 on the foreign record must not be the final answer");
  assert.equal(out.existing, true, "the recovered record is reported as an existing tester");
  assert.equal(calls.filter((c) => c === "POST /v1/betaGroups/g1/relationships/betaTesters").length, 2);
});

test("countInternalTesters counts only members of internal all-builds groups", async () => {
  const { countInternalTesters } = await import("./ios-fleet/asc-api.mjs");
  const empty = fakeAsc({
    groups: [{ id: "ext1", name: "Public Beta", isInternalGroup: false, hasAccessToAllBuilds: null, members: ["a@example.com", "b@example.com", "c@example.com"] }]
  });
  assert.deepEqual(await countInternalTesters({ api: empty.api, appId: "1" }), { ok: true, groups: 0, testers: 0 });
  const mixed = fakeAsc({
    groups: [
      { id: "ext1", name: "Public Beta", isInternalGroup: false, hasAccessToAllBuilds: null, members: ["a@example.com"] },
      { id: "int1", name: "Some Builds", isInternalGroup: true, hasAccessToAllBuilds: false, members: ["b@example.com"] },
      { id: "int2", name: "Internal Testers", isInternalGroup: true, hasAccessToAllBuilds: true, members: ["c@example.com", "d@example.com"] }
    ]
  });
  assert.deepEqual(await countInternalTesters({ api: mixed.api, appId: "1" }), { ok: true, groups: 1, testers: 2 });
  const failing = await countInternalTesters({ api: async () => ({ status: 500, ok: false, parsed: {}, text: "" }), appId: "1" });
  assert.equal(failing.ok, false, "an unreadable count is not reported as zero");
});

test("countInternalTesters follows pagination and reports an unreadable later page as unreadable, not as a smaller count", async () => {
  const { countInternalTesters } = await import("./ios-fleet/asc-api.mjs");
  const group = { id: "int1", type: "betaGroups", attributes: { name: "Internal Testers", isInternalGroup: true, hasAccessToAllBuilds: true } };
  const page = (emails, next) => {
    const parsed = { data: emails.map((e) => ({ type: "betaTesters", id: e, attributes: { email: e } })) };
    if (next) parsed.links = { next };
    return { status: 200, ok: true, text: "", parsed };
  };
  const make = (failSecond) => async (method, path) => {
    if (path.startsWith("/v1/apps/1/betaGroups")) return { status: 200, ok: true, parsed: { data: [group] }, text: "" };
    if (path.startsWith("/v1/betaGroups/int1/betaTesters")) return page(["a@example.com", "b@example.com"], "https://api.appstoreconnect.apple.com/v1/betaGroups/int1/betaTesters?cursor=2");
    if (path.includes("cursor=2")) return failSecond ? { status: 500, ok: false, parsed: {}, text: "" } : page(["b@example.com", "c@example.com"]);
    return { status: 500, ok: false, parsed: {}, text: "" };
  };
  assert.deepEqual(await countInternalTesters({ api: make(false), appId: "1" }), { ok: true, groups: 1, testers: 3 }, "unique testers across both pages");
  const broken = await countInternalTesters({ api: make(true), appId: "1" });
  assert.equal(broken.ok, false);
});

test("countInternalTesters counts a tester once when two all-builds groups both hold them", async () => {
  const { countInternalTesters } = await import("./ios-fleet/asc-api.mjs");
  const { api } = fakeAsc({
    groups: [
      { id: "int1", name: "Internal Testers", isInternalGroup: true, hasAccessToAllBuilds: true, members: ["a@example.com", "b@example.com"] },
      { id: "int2", name: "Also Internal", isInternalGroup: true, hasAccessToAllBuilds: true, members: ["B@Example.com", "c@example.com"] }
    ]
  });
  // b@ is in both groups (and differs only by case): three people, not four.
  assert.deepEqual(await countInternalTesters({ api, appId: "1" }), { ok: true, groups: 2, testers: 3 });
});

test("ascAllRows follows links.next, refuses a next link that leaves App Store Connect, and never returns a partial list as whole", async () => {
  const { ascAllRows } = await import("./ios-fleet/asc-api.mjs");
  const row = (id) => ({ type: "betaTesters", id, attributes: { email: `${id}@example.com` } });
  const pages = {
    "/v1/x?limit=2": { data: [row("a"), row("b")], links: { next: "https://api.appstoreconnect.apple.com/v1/x?cursor=2" } },
    "https://api.appstoreconnect.apple.com/v1/x?cursor=2": { data: [row("c")] }
  };
  const apiOk = async (_m, path) => ({ status: 200, ok: true, parsed: pages[path], text: "" });
  const all = await ascAllRows({ api: apiOk, url: "/v1/x?limit=2" });
  assert.equal(all.ok, true);
  assert.deepEqual(all.rows.map((r) => r.id), ["a", "b", "c"]);

  // The bearer token must not be sent to a host the API named in a link.
  const calls = [];
  const apiEvil = async (_m, path) => {
    calls.push(path);
    return { status: 200, ok: true, parsed: { data: [row("a")], links: { next: "https://evil.example.com/steal" } }, text: "" };
  };
  const evil = await ascAllRows({ api: apiEvil, url: "/v1/x" });
  assert.equal(evil.ok, false);
  assert.deepEqual(calls, ["/v1/x"], "the off-host link was never requested");

  // A page that never ends is capped, and a capped read is "unreadable", not a short list.
  const apiLoop = async () => ({ status: 200, ok: true, parsed: { data: [row("a")], links: { next: "https://api.appstoreconnect.apple.com/v1/x?cursor=n" } }, text: "" });
  const looped = await ascAllRows({ api: apiLoop, url: "/v1/x" });
  assert.equal(looped.ok, false);
  assert.match(looped.error, /more than \d+ pages/);
});

test("rows without a string id and an attributes object are dropped by hand-written checks, not by zod", async () => {
  const { ascAllRows, countInternalTesters } = await import("./ios-fleet/asc-api.mjs");
  const good = { type: "betaTesters", id: "ok", attributes: { email: "ok@example.com" } };
  const bad = [null, "text", 7, {}, { id: 7, attributes: {} }, { id: "no-attrs" }, { id: "arr", attributes: [] }, { id: "nul", attributes: null }];
  const api = async () => ({ status: 200, ok: true, parsed: { data: [...bad, good] }, text: "" });
  const out = await ascAllRows({ api, url: "/v1/x" });
  assert.deepEqual(out.rows.map((r) => r.id), ["ok"]);
  // A malformed group row neither throws nor counts as an internal group.
  const apiGroups = async (_m, path) => {
    if (path.startsWith("/v1/apps/")) return { status: 200, ok: true, parsed: { data: [{ id: "g", attributes: null }, null, { id: 1 }] }, text: "" };
    return { status: 500, ok: false, parsed: {}, text: "" };
  };
  assert.deepEqual(await countInternalTesters({ api: apiGroups, appId: "1" }), { ok: true, groups: 0, testers: 0 });
  // Pin the by-hand check so nobody swaps it for a package import.
  assert.match(read("scripts/ios-fleet/asc-api.mjs"), /const isAscRow = \(row\) =>/);
});

test("ensureInternalTesterGroup reads every page of the group's members, so a member on page 2 is not re-added", async () => {
  const { ensureInternalTesterGroup } = await import("./ios-fleet/asc-api.mjs");
  const member = (e) => ({ type: "betaTesters", id: `t-${e}`, attributes: { email: e } });
  const posts = [];
  const api = async (method, path, body) => {
    if (method === "GET" && path.startsWith("/v1/apps/1/betaGroups")) {
      return { status: 200, ok: true, parsed: { data: [{ id: "int1", type: "betaGroups", attributes: { name: "Internal Testers", isInternalGroup: true, hasAccessToAllBuilds: true } }] }, text: "" };
    }
    if (method === "GET" && path.startsWith("/v1/users")) {
      return { status: 200, ok: true, parsed: { data: [{ id: "u1", attributes: { username: "alice@example.com" } }] }, text: "" };
    }
    if (method === "GET" && path === "/v1/betaGroups/int1/betaTesters?limit=200&fields[betaTesters]=email") {
      return { status: 200, ok: true, parsed: { data: [member("zed@example.com")], links: { next: "https://api.appstoreconnect.apple.com/v1/betaGroups/int1/betaTesters?cursor=2" } }, text: "" };
    }
    if (method === "GET" && path.includes("betaGroups/int1/betaTesters?cursor=2")) {
      return { status: 200, ok: true, parsed: { data: [member("alice@example.com")] }, text: "" };
    }
    if (method !== "GET") posts.push(`${method} ${path} ${body || ""}`);
    return { status: 500, ok: false, parsed: {}, text: "" };
  };
  const out = await ensureInternalTesterGroup({ api, appId: "1", emails: ["alice@example.com"], log: () => {}, warn: () => {} });
  assert.equal(out.alreadyIn, 1, "alice sits on page 2 of the members and is already in the group");
  assert.equal(out.added, 0);
  assert.deepEqual(posts, [], "nothing is written for a member the second page already shows");
});

test("every ship submits the newest build for Beta App Review to the external group, in code", () => {
  // AC: the newest build is submitted to Beta App Review for the external
  // "Public Beta" group.  ensure-standing-testers runs after every ship (the
  // "Sync standing TestFlight testers" step), assigns the build to the external
  // group, and POSTs the submission whenever externalBuildState is
  // READY_FOR_BETA_SUBMISSION.
  const yml = read(".github/workflows/ios-ship.yml");
  const mjs = read("scripts/ios-fleet/asc-api.mjs");
  assert.match(yml, /name: Sync standing TestFlight testers[\s\S]*ensure-standing-testers "\$appleid"/);
  const branch = mjs.slice(mjs.indexOf('method === "ensure-standing-testers"'), mjs.indexOf('method === "ensure-tf-ready"'));
  assert.match(branch, /relationships\/builds/, "the build is assigned to the external group");
  assert.match(branch, /ext === "READY_FOR_BETA_SUBMISSION"[\s\S]*\/v1\/betaAppReviewSubmissions/);
  assert.match(branch, /submitted \$\{buildLabel\} for Beta App Review/);
});

test("the ship readiness is external installability, and never prints a false success line", () => {
  const sh = read("scripts/ios-fleet/ship-testflight.sh");
  const mjs = read("scripts/ios-fleet/asc-api.mjs");
  // Owner directive 2026-10-18/19: public external testing only, so there is no
  // internal group to count.  ensure-tf-ready decides rc=0/5/6 from the shipped
  // build's external-group assignment and public-link state instead.
  const readyBranch = mjs.slice(mjs.indexOf('method === "ensure-tf-ready"'));
  assert.doesNotMatch(readyBranch, /countInternalTesters\(/);
  assert.match(readyBranch, /exactExternalReadiness\(/);
  assert.match(readyBranch, /process\.exit\(readiness\.rc\)/);
  const rcSh = read("scripts/ios-fleet/tf-ready-rc.sh");
  assert.match(rcSh, /no reachable external TestFlight group containing this build/);
  assert.match(rcSh, /::warning title=TestFlight has no reachable external tester::/);
  assert.doesNotMatch(rcSh, /can install this build/);
  assert.match(rcSh, /installability is unverified/);
  assert.match(rcSh, /::warning title=TestFlight installability unverified::/);
  assert.match(sh, /source "\$\{FLEET_DIR\}\/tf-ready-rc\.sh"/);
  assert.match(sh, /handle_ensure_tf_ready_rc "\$rc"/);
  assert.equal(rcSh.split("TestFlight external install path is verified for ${BUNDLE_ID} build ${BUILD_NUM}").length - 1, 1);
  assert.doesNotMatch(sh, /TestFlight external testers can install this build/);
  assert.doesNotMatch(sh, /TestFlight internal testers can install this build/);
  // The sync step must NOT re-create the internal group; it deletes leftovers.
  const syncStart = mjs.indexOf('method === "ensure-standing-testers"');
  const syncEnd = mjs.indexOf('method === "ensure-tf-ready"');
  assert.ok(syncStart >= 0, 'ensure-standing-testers dispatch marker exists');
  assert.ok(syncEnd > syncStart, 'ensure-tf-ready dispatch marker follows it');
  const syncBranch = mjs.slice(syncStart, syncEnd);
  // The branch comments name ensureInternalTesterGroup on purpose; only an
  // awaited call would re-create the group.
  assert.doesNotMatch(syncBranch, /await ensureInternalTesterGroup\(/);
  assert.match(syncBranch, /await deleteInternalGroups\(/);
  // After assigning the build to the external group, the sync independently
  // verifies membership through the group-side builds read (Apple forbids
  // reading a build's betaGroups).
  assert.match(syncBranch, /\/v1\/betaGroups\/\$\{group\.id\}\/builds/);
  assert.match(syncBranch, /verified \$\{buildLabel\} is in group/);
  // Standing testers join the external group with createFirst so an email
  // whose only tester record belongs to another app still gets an app-scoped
  // record (the cross-app 409 path cannot recover one that does not exist).
  assert.match(syncBranch, /createFirst: true/);
  // ensureInternalTesterGroup stays exported: this repo's own suite is its
  // living consumer (see the behavior tests above).
  assert.match(mjs, /export async function ensureInternalTesterGroup\(/);
});

test("standing-tester sync is followed by a post-sync ensure-tf-ready summary step", () => {
  const yml = read(".github/workflows/ios-ship.yml");
  const syncAt = yml.indexOf("name: Sync standing TestFlight testers");
  const postAt = yml.indexOf("name: Re-check TestFlight readiness after tester sync");
  assert.ok(syncAt > -1 && postAt > syncAt, "post-sync readiness follows tester sync");
  const postStep = yml.slice(postAt).split(/\n\s+- name:/)[0];
  assert.match(postStep, /ios-post-sync-tf-ready\.sh/);
  assert.match(postStep, /continue-on-error:\s*true/);
  assert.match(postStep, /IOS_TF_READY_TIMEOUT_SEC/);
  assert.match(postStep, /steps\.ship\.outputs\.uploaded == 'true'/);
  assert.match(yml, /iOS ship summary \(TestFlight readiness after sync\)/);
  const postSh = read("scripts/ios-post-sync-tf-ready.sh");
  assert.match(postSh, /failed to read BotFleet app metadata/);
  assert.match(postSh, /incomplete BotFleet app metadata/);
  assert.match(postSh, /IOS_POST_SYNC_TEST_MODE/);
  assert.match(postSh, /GITHUB_ACTIONS/);
  assert.doesNotMatch(postSh, /GITHUB_STEP_SUMMARY/);
  assert.match(yml, /IOS_DEFER_SENTRY_RECEIPT/);
  assert.match(yml, /steps\.post_sync_tf\.outputs\.sentry_receipt/);
});

test("BotFleet rechecks the iOS build floor on both archive upload routes", () => {
  const ship = read("scripts/ios-fleet/ship-testflight.sh");
  const beforeUpload = /if \[\[ "\$APP_KEY" == "botfleet" \]\]; then botfleet_require_fresh_build; fi/;
  const xcodeUpload = ship.slice(ship.indexOf('log "exporting + uploading to App Store Connect..."'));
  assert.match(xcodeUpload, new RegExp(`${beforeUpload.source}\\s+set \\+e\\s+xcodebuild -exportArchive`));
  const altoolUpload = ship.slice(ship.indexOf('link_private_key "${ASC_KEY_PATH}" "${ASC_KEY_ID}"'));
  assert.match(altoolUpload, new RegExp(`${beforeUpload.source}\\s+log "uploading package via altool \\(api key\\)"\\s+set \\+e\\s+xcrun altool --upload-package`));
});

test("ios-observe-ship marks gate-skip as not uploaded", async () => {
  const fakeShip = join(ROOT, "scripts", ".tmp-fake-ship.sh");
  const outFile = join(ROOT, "scripts", ".tmp-github-output.txt");
  writeFileSync(
    fakeShip,
    '#!/bin/sh\necho "[ios-ship] ship-gate: exiting 0 before any build number is consumed (sequence untouched)"\nexit 0\n',
    { mode: 0o755 },
  );
  try {
    const r = spawnSync("node", ["scripts/ios-observe-ship.mjs", "sh", fakeShip], {
      cwd: ROOT,
      env: { ...process.env, GITHUB_OUTPUT: outFile },
    });
    assert.equal(r.status, 0);
    const out = readFileSync(outFile, "utf8");
    assert.match(out, /uploaded=false/);
    assert.match(out, /ship_observed=skipped/);
    assert.match(out, /ship_exit_code=0/);
  } finally {
    rmSync(fakeShip, { force: true });
    rmSync(outFile, { force: true });
  }
});

test("ios-observe-ship spawn failure writes uploaded=false and nonzero exit code", () => {
  const outFile = join(ROOT, "scripts", ".tmp-github-output-spawn.txt");
  try {
    const r = spawnSync(
      "node",
      ["scripts/ios-observe-ship.mjs", "/no/such/ios-observe-ship-binary"],
      { cwd: ROOT, env: { ...process.env, GITHUB_OUTPUT: outFile } },
    );
    assert.notEqual(r.status, 0);
    const out = readFileSync(outFile, "utf8");
    assert.match(out, /uploaded=false/);
    assert.match(out, /ship_observed=spawn_error/);
    assert.match(out, /ship_exit_code=1/);
  } finally {
    rmSync(outFile, { force: true });
  }
});

test("ios-observe-ship matches upload markers after a large log tail", () => {
  const fakeShip = join(ROOT, "scripts", ".tmp-big-log-ship.sh");
  const outFile = join(ROOT, "scripts", ".tmp-github-output-biglog.txt");
  writeFileSync(
    fakeShip,
    '#!/bin/sh\nfor i in $(seq 1 8000); do echo "noise line $i padding"; done\necho "[ios-ship] upload submitted; watch TestFlight processing for app.botfleet.ios build 202501011201"\nexit 0\n',
    { mode: 0o755 },
  );
  try {
    const r = spawnSync("node", ["scripts/ios-observe-ship.mjs", "sh", fakeShip], {
      cwd: ROOT,
      env: { ...process.env, GITHUB_OUTPUT: outFile },
    });
    assert.equal(r.status, 0);
    const out = readFileSync(outFile, "utf8");
    assert.match(out, /uploaded=true/);
    assert.match(out, /ship_observed=uploaded/);
  } finally {
    rmSync(fakeShip, { force: true });
    rmSync(outFile, { force: true });
  }
});

function observeRegexDecl(source, name) {
  const start = source.indexOf(`const ${name} =`);
  assert.ok(start >= 0, name);
  const end = source.indexOf(";", start);
  assert.ok(end > start, name);
  return source.slice(start, end + 1);
}

test("ios-observe-ship upload/skip regexes match ship-testflight.sh log() output", () => {
  const observe = read("scripts/ios-observe-ship.mjs");
  const uploadedDecl = observeRegexDecl(observe, "uploadedRe");
  const skippedDecl = observeRegexDecl(observe, "skippedRe");
  for (const decl of [uploadedDecl, skippedDecl]) {
    assert.doesNotMatch(decl, /\/(?:\\.|[^/])*\^/);
    assert.match(decl, /\\\[ios-ship\\\]/);
  }
  const ship = read("scripts/ios-fleet/ship-testflight.sh");
  assert.match(ship, /log\(\) \{ echo "\[ios-ship\] \$\*"; \}/);
  const cases = [
    { line: "[ios-ship] upload path succeeded via xcodebuild export (destination=upload)", wantUpload: true },
    {
      line: "[ios-ship] build 1.0.5 (202501011201) submitted for app.botfleet.ios",
      wantUpload: true,
    },
    {
      line: "[ios-ship] upload submitted; watch TestFlight processing for app.botfleet.ios build 202501011201",
      wantUpload: true,
    },
    {
      line: "[ios-ship] ship-gate: exiting 0 before any build number is consumed (sequence untouched)",
      wantSkip: true,
    },
  ];
  try {
    for (const { line, wantUpload, wantSkip } of cases) {
      const fake = join(ROOT, "scripts", ".tmp-prefixed-ship.sh");
      const outFile = join(ROOT, "scripts", `.tmp-github-output-prefixed-${wantUpload ? "up" : "skip"}.txt`);
      writeFileSync(
        fake,
        `#!/bin/sh
cat <<'EOF'
${line}
EOF
exit 0
`,
        { mode: 0o755 },
      );
      const r = spawnSync("node", ["scripts/ios-observe-ship.mjs", "sh", fake], {
        cwd: ROOT,
        env: { ...process.env, GITHUB_OUTPUT: outFile },
      });
      assert.equal(r.status, 0, line);
      const out = readFileSync(outFile, "utf8");
      if (wantUpload) {
        assert.match(out, /uploaded=true/, line);
      } else if (wantSkip) {
        assert.match(out, /uploaded=false/, line);
        assert.match(out, /ship_observed=skipped/, line);
      }
      rmSync(fake, { force: true });
      rmSync(outFile, { force: true });
    }
  } finally {
    rmSync(join(ROOT, "scripts", ".tmp-prefixed-ship.sh"), { force: true });
  }
});

test("ios-observe-ship ignores bare upload markers without [ios-ship] log prefix", () => {
  const fakeShip = join(ROOT, "scripts", ".tmp-bare-marker-ship.sh");
  const outFile = join(ROOT, "scripts", ".tmp-github-output-bare.txt");
  writeFileSync(
    fakeShip,
    "#!/bin/sh\ncat <<'EOF'\nupload submitted; watch TestFlight processing for app.botfleet.ios build 202501011201\nEOF\nexit 0\n",
    { mode: 0o755 },
  );
  try {
    const r = spawnSync("node", ["scripts/ios-observe-ship.mjs", "sh", fakeShip], {
      cwd: ROOT,
      env: { ...process.env, GITHUB_OUTPUT: outFile },
    });
    assert.equal(r.status, 0);
    const out = readFileSync(outFile, "utf8");
    assert.match(out, /uploaded=false/);
  } finally {
    rmSync(fakeShip, { force: true });
    rmSync(outFile, { force: true });
  }
});

test("ios-observe-ship keeps separate rolling tails for stdout and stderr", () => {
  const src = read("scripts/ios-observe-ship.mjs");
  assert.match(src, /function createStreamFeeder/);
  assert.match(src, /const stdoutFeed = createStreamFeeder/);
  assert.match(src, /const stderrFeed = createStreamFeeder/);
  const feeder = src.slice(src.indexOf("function createStreamFeeder"), src.indexOf("function writeShipOutputs"));
  assert.doesNotMatch(feeder, /\.split\("\\n"\)/);
  assert.match(feeder, /const window = tail \+ text/);
});

test("ios-observe-ship does not match upload marker stitched across stdout and stderr", () => {
  const fakeShip = join(ROOT, "scripts", ".tmp-cross-stream-ship.sh");
  const outFile = join(ROOT, "scripts", ".tmp-github-output-cross-stream.txt");
  writeFileSync(
    fakeShip,
    "#!/bin/sh\nprintf 'upload submit'\nprintf 'ted; watch TestFlight processing' >&2\nexit 0\n",
    { mode: 0o755 },
  );
  try {
    const r = spawnSync("node", ["scripts/ios-observe-ship.mjs", "sh", fakeShip], {
      cwd: ROOT,
      env: { ...process.env, GITHUB_OUTPUT: outFile },
    });
    assert.equal(r.status, 0);
    const out = readFileSync(outFile, "utf8");
    assert.match(out, /uploaded=false/);
  } finally {
    rmSync(fakeShip, { force: true });
    rmSync(outFile, { force: true });
  }
});

test("post-sync tf-ready avoids bash 4+ syntax (mapfile, readarray, associative arrays)", () => {
  const postSh = read("scripts/ios-post-sync-tf-ready.sh");
  assert.doesNotMatch(postSh, /\bmapfile\b/);
  assert.doesNotMatch(postSh, /\breadarray\b/);
  assert.doesNotMatch(postSh, /declare -A/);
});

test("post-sync tf-ready fails fast when apps.json metadata is incomplete", () => {
  const dir = mkdtempSync(join(tmpdir(), "ios-bad-apps-"));
  const fleetDir = join(dir, "fleet");
  mkdirSync(fleetDir, { recursive: true });
  writeFileSync(join(fleetDir, "apps.json"), JSON.stringify({ apps: { botfleet: { bundleId: "" } } }));
  copyFileSync(join(ROOT, "scripts/ios-fleet/tf-ready-rc.sh"), join(fleetDir, "tf-ready-rc.sh"));
  try {
    const r = spawnSync("bash", ["scripts/ios-post-sync-tf-ready.sh", "202501011201"], {
      cwd: ROOT,
      encoding: "utf8",
      env: {
        ...process.env,
        IOS_FLEET_DIR: fleetDir,
        IOS_POST_SYNC_TEST_MODE: "1",
        GITHUB_ACTIONS: "",
      },
    });
    assert.notEqual(r.status, 0);
    const combined = `${r.stdout ?? ""}${r.stderr ?? ""}`;
    assert.match(combined, /post-sync tf-ready/);
    assert.match(combined, /failed to read BotFleet app metadata|missing bundleId/);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test("TestFlight approval is bound to a successful exact-build response and its linked beta detail", async () => {
  const { readExactBuildBetaDetail } = await import("./ios-fleet/asc-api.mjs");
  const detail = (id, externalBuildState) => ({ type: "buildBetaDetails", id, attributes: { externalBuildState } });
  const pending = detail("target-detail", "WAITING_FOR_BETA_REVIEW");
  const older = detail("older-detail", "IN_BETA_TESTING");
  const fixture = (included) => ({ ok: true, parsed: { data: {
    type: "builds", id: "target", attributes: { processingState: "VALID", expired: false },
    relationships: { buildBetaDetail: { data: { type: "buildBetaDetails", id: "target-detail" } } }
  }, included } });
  assert.match(readExactBuildBetaDetail({ ...fixture([pending]), ok: false }, "target").error, /read failed/);
  assert.match(readExactBuildBetaDetail(fixture([older]), "other-build").error, /identity/);
  assert.match(readExactBuildBetaDetail(fixture([older]), "target").error, /missing or ambiguous/);
  assert.match(readExactBuildBetaDetail(fixture([pending, detail("target-detail", "IN_BETA_TESTING")]), "target").error, /ambiguous/);
  const noLink = fixture([older, pending]);
  delete noLink.parsed.data.relationships;
  assert.match(readExactBuildBetaDetail(noLink, "target").error, /relationship/);
  assert.equal(readExactBuildBetaDetail(fixture([older, pending]), "target").detail.externalBuildState, "WAITING_FOR_BETA_REVIEW");
  assert.equal(readExactBuildBetaDetail(fixture([detail("target-detail", "IN_BETA_TESTING")]), "target").detail.externalBuildState, "IN_BETA_TESTING");
  noLink.parsed.data.attributes.processingState = "PROCESSING";
  assert.deepEqual(readExactBuildBetaDetail(noLink, "target"), { processing: true });
  noLink.parsed.data.attributes.expired = true;
  assert.equal(readExactBuildBetaDetail(noLink, "target").invalid, true);
});

test("exact TestFlight readiness requires approval, validity and reachability of the same build in the same group", async () => {
  const { exactExternalReadiness } = await import("./ios-fleet/asc-api.mjs");
  const group = (id, isInternalGroup, publicLinkEnabled) => ({ id, type: "betaGroups", attributes: { isInternalGroup, publicLinkEnabled } });
  const ok = (data, next) => ({ ok: true, status: 200, parsed: { data, links: { next } } });
  const deny = { ok: false, status: 403, parsed: { errors: [{ detail: "denied" }] } };
  const target = [{ id: "target", type: "builds", attributes: { version: "2126" } }], older = [{ id: "older", type: "builds", attributes: { version: "2126" } }];
  const run = async ({ groups = [group("g1", false, true)], routes = {}, attrs = {}, externalState = "IN_BETA_TESTING", noReads = false } = {}) => {
    const api = async (method, path) => {
      assert.equal(noReads, false);
      assert.equal(method, "GET");
      const key = path.split("?")[0];
      if (key === "/v1/apps/app/betaGroups") return ok(groups);
      assert.ok(key in routes, path);
      return routes[key];
    };
    return exactExternalReadiness({ api, appId: "app", buildId: "target",
      attrs: { processingState: "VALID", expired: false, ...attrs }, externalState });
  };
  for (const externalState of ["WAITING_FOR_BETA_REVIEW", "IN_BETA_REVIEW"]) {
    assert.equal((await run({ externalState, noReads: true })).rc, 7);
  }
  for (const externalState of ["READY_FOR_BETA_SUBMISSION", "BETA_REJECTED", "IN_EXPORT_COMPLIANCE"]) {
    assert.equal((await run({ externalState, noReads: true })).rc, 8);
  }
  assert.equal((await run({ externalState: "", noReads: true })).rc, 6);
  assert.equal((await run({ attrs: { expired: true }, noReads: true })).rc, 8);
  assert.equal((await run({ attrs: { processingState: "FAILED" }, noReads: true })).rc, 8);
  assert.equal((await run({ attrs: { expired: undefined }, noReads: true })).rc, 6);
  assert.equal((await run({ routes: { "/v1/betaGroups/g1/builds": ok(older) } })).rc, 5);
  assert.equal((await run({ routes: { "/v1/betaGroups/g1/builds": deny } })).rc, 6);
  assert.equal((await run({ groups: [group("g1", true, true), group("g2", undefined, true)], noReads: false })).rc, 6);
  const page2 = "/v1/betaGroups/g1/builds-page2";
  const exact = await run({ routes: { "/v1/betaGroups/g1/builds": ok(older, page2), [page2]: ok(target) } });
  assert.equal(exact.rc, 0);
  assert.equal(exact.groupId, "g1");
  const split = {
    groups: [group("g1", false, true), group("g2", false, false)],
    routes: { "/v1/betaGroups/g1/builds": ok(older), "/v1/betaGroups/g2/builds": ok(target), "/v1/betaGroups/g2/betaTesters": ok([]) }
  };
  assert.equal((await run(split)).rc, 5);
  split.routes["/v1/betaGroups/g2/betaTesters"] = ok([{ id: "tester", type: "betaTesters", attributes: {} }]);
  assert.equal((await run(split)).groupId, "g2");
  split.routes["/v1/betaGroups/g1/builds"] = deny;
  assert.equal((await run(split)).groupId, "g2");
  split.routes["/v1/betaGroups/g2/betaTesters"] = deny;
  assert.equal((await run(split)).rc, 6);
});

test("deleteInternalGroups deletes only internal groups, tolerates 404, and warns instead of throwing on failure", async () => {
  const { deleteInternalGroups } = await import("./ios-fleet/asc-api.mjs");
  const logs = [];
  const log = (m) => logs.push(m);
  const warn = (m) => logs.push("WARN " + m);
  const group = (id, name, internal) => ({ id, type: "betaGroups", attributes: { name, isInternalGroup: internal } });
  const listRes = (data) => ({ status: 200, ok: true, parsed: { data }, text: "" });

  const deleted = [];
  const api = async (method, path) => {
    if (method === "GET") return listRes([group("g-int", "Internal Testers", true), group("g-ext", "Public Beta", false)]);
    if (method === "DELETE") { deleted.push(path); return { status: 204, ok: true, parsed: {}, text: "" }; }
    throw new Error(`unexpected ${method} ${path}`);
  };
  assert.deepEqual(await deleteInternalGroups({ api, appId: "6820175685", log, warn }), { deleted: 1, failed: 0 });
  assert.deepEqual(deleted, ["/v1/betaGroups/g-int"], "the external group is untouched");

  // Exception apps keep their internal groups: an appId outside the owner's
  // external-only set must not even read the group list, let alone delete.
  const uncovered = await deleteInternalGroups({ api: async () => { throw new Error("must not be called"); }, appId: "6798076688", log, warn });
  assert.deepEqual(uncovered, { deleted: 0, failed: 0 });

  const gone = async (method) => method === "GET" ? listRes([group("g1", "Internal Testers", true)]) : { status: 404, ok: false, parsed: {}, text: "" };
  assert.deepEqual(await deleteInternalGroups({ api: gone, appId: "6820175685", log, warn }), { deleted: 1, failed: 0 }, "an already-gone group counts as deleted");

  const failing = async (method) => method === "GET" ? listRes([group("g1", "Internal Testers", true)]) : { status: 500, ok: false, parsed: { errors: [{ detail: "boom" }] }, text: "" };
  assert.deepEqual(await deleteInternalGroups({ api: failing, appId: "6820175685", log, warn }), { deleted: 0, failed: 1 }, "a failed delete warns, never throws");
});

test("a --platform with no value is refused instead of planning the legacy build", () => {
  // An empty --platform would pass the "is it ios or macos" check and fall
  // through to the legacy max + 1 plan, which splits the iOS and the Mac
  // build of one commit by one, silently.  The flag itself must fail.
  const empty = spawnSync(
    process.execPath,
    [join(ROOT, "scripts/ios-fleet/asc-api.mjs"), "plan-release-build", "app.botfleet.ios", "--merge-stamp", "202610291425", "--platform"],
    { encoding: "utf8", env: { PATH: process.env.PATH || "", HOME: tmpdir() } },
  );
  assert.equal(empty.status, 2);
  assert.match(empty.stderr, /--platform requires a value/);

  const emptyEquals = spawnSync(
    process.execPath,
    [join(ROOT, "scripts/ios-fleet/asc-api.mjs"), "plan-release-build", "app.botfleet.ios", "--merge-stamp", "202610291425", "--platform="],
    { encoding: "utf8", env: { PATH: process.env.PATH || "", HOME: tmpdir() } },
  );
  assert.equal(emptyEquals.status, 2);
  assert.match(emptyEquals.stderr, /--platform requires a value/);
});

test("an unknown --platform is still refused by name", () => {
  const bad = spawnSync(
    process.execPath,
    [join(ROOT, "scripts/ios-fleet/asc-api.mjs"), "plan-release-build", "app.botfleet.ios", "--merge-stamp", "202610291425", "--platform", "windows"],
    { encoding: "utf8", env: { PATH: process.env.PATH || "", HOME: tmpdir() } },
  );
  assert.equal(bad.status, 2);
  assert.match(bad.stderr, /--platform must be ios or macos/);
});
