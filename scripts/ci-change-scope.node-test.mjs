import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { mkdtempSync, readFileSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import test from "node:test";
import { fileURLToPath } from "node:url";
import { parse } from "yaml";

import { classifyCIPaths, isIosPath, isMacAppPath, isPackagingPath } from "./ci-change-scope.mjs";

const ROOT = join(dirname(fileURLToPath(import.meta.url)), "..");

test("only the explicit non-executable documentation paths take the fast path", () => {
  assert.deepEqual(classifyCIPaths(["docs/EFFORT-LOG.md", "docs/audits/findings.json"]), {
    changedCount: 2,
    docsOnly: true,
    iosChanged: false,
    macAppChanged: false,
    packagingChanged: false,
  });
  assert.equal(classifyCIPaths(["README.md", "SECURITY.md"]).docsOnly, true);
  assert.equal(
    classifyCIPaths(["marketing/README.md", "marketing/screenshots/README.md"]).docsOnly,
    true,
  );

  for (const path of [
    "src/App.tsx",
    "ios/project.yml",
    "package.json",
    "pnpm-lock.yaml",
    "LICENSE",
    "NOTICE",
    "docs/secrets.md",
    "docs/plugins/example-plugin/plugin.mjs",
    "docs/plugins/zulip-plugin/plugin.mjs",
    "docs/fleet-demo.html",
    "docs/tool.sh",
    "marketing/screenshots/macos/drafts/screen.png",
    "marketing/scripts/publish.mjs",
    ".github/workflows/ci.yml",
    "scripts/release.mjs",
  ]) {
    assert.equal(classifyCIPaths([path]).docsOnly, false, path);
  }

  assert.equal(classifyCIPaths(["docs/EFFORT-LOG.md", "server/index.ts"]).docsOnly, false);
  assert.equal(classifyCIPaths([]).docsOnly, false);
});

test("per-area outputs gate the expensive jobs on the paths that actually affect them", () => {
  assert.deepEqual(
    { ios: isIosPath("ios/App/BotFleetApp.swift"), pkg: isPackagingPath("ios/App/BotFleetApp.swift") },
    { ios: true, pkg: false },
  );
  assert.equal(isIosPath("scripts/ios-fleet/ship-testflight.sh"), true);
  assert.equal(isIosPath(".github/workflows/ci.yml"), true);
  assert.equal(isIosPath("scripts/ci-ios-gate.mjs"), true);
  assert.equal(isIosPath("scripts/ci-change-scope.mjs"), true);
  // The script that computes the changed-path list every workflow reads is
  // itself a proof path:  a pull request that edits only the script must not
  // be able to narrow its own scope and skip the build it should trigger.
  assert.equal(isIosPath("scripts/ci-scope-diff.sh"), true);
  assert.equal(isIosPath("server/index.ts"), false);

  for (const path of ["electron/main.mjs", "electron-builder.yml", "third_party/cloudflared/README.md",
    "native/helpers/speech-helper.swift", "scripts/prepare-cloudflared.mjs", "scripts/prepare-cua-linux.mjs", "package.json", "pnpm-lock.yaml"]) {
    assert.equal(isPackagingPath(path), true, path);
  }
  assert.equal(isPackagingPath(".github/workflows/ci.yml"), false);
  assert.equal(isPackagingPath("server/index.ts"), false);

  // A real diff picks exactly one area, and an unrelated change (like this
  // WP-K PR touching a shell script) leaves the other area untouched.
  assert.deepEqual(classifyCIPaths(["server/index.ts"]), {
    changedCount: 1,
    docsOnly: false,
    iosChanged: false,
    macAppChanged: false,
    packagingChanged: false,
  });
  assert.deepEqual(classifyCIPaths(["ios/App/BotFleetApp.swift", "server/index.ts"]), {
    changedCount: 2,
    docsOnly: false,
    iosChanged: true,
    macAppChanged: false,
    packagingChanged: false,
  });
  assert.deepEqual(classifyCIPaths(["ios/MacApp/BotFleetMacApp.swift", "server/index.ts"]), {
    changedCount: 2,
    docsOnly: false,
    iosChanged: true,
    macAppChanged: true,
    packagingChanged: false,
  });
  assert.equal(isMacAppPath("ios/MacUpdater/NativeMacUpdater.swift"), true);
  assert.equal(isMacAppPath("server/index.ts"), false);

  // No signal (an empty list, the same fallback the workflow's schedule,
  // dispatch, and missing-base-SHA branches use directly) runs every area,
  // matching how docsOnly already fails closed to "not docs only".
  assert.deepEqual(classifyCIPaths([]), {
    changedCount: 0,
    docsOnly: false,
    iosChanged: true,
    macAppChanged: true,
    packagingChanged: true,
  });
});

test("the CLI emits only GitHub outputs for a NUL-delimited path list", () => {
  const result = spawnSync(process.execPath, [join(ROOT, "scripts/ci-change-scope.mjs")], {
    cwd: ROOT,
    input: Buffer.from("docs/EFFORT-LOG.md\0README.md\0"),
    encoding: "utf8",
  });

  assert.equal(result.status, 0);
  assert.equal(result.stderr, "");
  assert.equal(
    result.stdout,
    "docs_only=true\nchanged_count=2\nios_changed=false\nmac_app_changed=false\npackaging_changed=false\n",
  );
});

test("every protected check stays present and takes the same fail-closed scope output", () => {
  const workflow = parse(readFileSync(join(ROOT, ".github/workflows/ci.yml"), "utf8"));
  const requiredJobs = ["test"];

  assert.equal(Object.hasOwn(workflow.on, "workflow_dispatch"), true);
  assert.equal(Object.hasOwn(workflow.on, "schedule"), true);
  assert.equal(workflow.jobs.changes.outputs.docs_only, "${{ steps.scope.outputs.docs_only }}");

  const classifier = workflow.jobs.changes.steps.find((step) => step.id === "scope");
  assert.match(classifier.run, /EVENT_NAME.*!= "push".*EVENT_NAME.*!= "pull_request"/s);
  assert.match(classifier.run, /echo "docs_only=false"/);
  // The scope comes from the shared script,  and the commit-shaped check
  // the workflow used to hold lives with it.
  assert.match(classifier.run, /scripts\/ci-scope-diff\.sh "\$BASE_SHA" "\$HEAD_SHA"/);
  assert.match(readFileSync(join(ROOT, "scripts/ci-scope-diff.sh"), "utf8"), /\^\[0-9a-f\]\{40\}\$/);

  for (const jobId of requiredJobs) {
    const job = workflow.jobs[jobId];
    assert.equal(job.needs, "changes", jobId);
    assert.equal(job.if, "${{ !cancelled() }}", jobId);

    const fastPath = job.steps.find((step) => step.name === "Documentation-only fast path");
    assert.equal(fastPath.if, "needs.changes.outputs.docs_only == 'true'", jobId);

    for (const step of job.steps.filter((candidate) => candidate !== fastPath)) {
      assert.match(step.if, /needs\.changes\.outputs\.docs_only != 'true'/, `${jobId}: ${step.name ?? step.run ?? step.uses}`);
    }
  }

  const source = readFileSync(join(ROOT, ".github/workflows/ci.yml"), "utf8");
  assert.doesNotMatch(source, /paths-ignore:/);
});

test("the application checkout keeps full history while filtering blobs within the job ceiling", () => {
  const workflow = parse(readFileSync(join(ROOT, ".github/workflows/ci.yml"), "utf8"));
  const job = workflow.jobs.test;
  const checkout = job.steps.find((step) => String(step.uses ?? "").startsWith("actions/checkout@"));

  assert.ok(checkout, "application checkout");
  assert.equal(checkout.with.filter, "blob:none");
  assert.equal(checkout.with["fetch-depth"], 0);
  assert.equal(Object.hasOwn(checkout.with, "persist-credentials"), false);
  assert.equal(job["timeout-minutes"], "${{ matrix.check == 'macos-latest' && 45 || 35 }}");
  assert.equal(job.steps.some((step) => step.run === "pnpm test"), true);
});

test("the scope is the pull request's own changes,  and both jobs use the one script", () => {
  const workflow = parse(readFileSync(join(ROOT, ".github/workflows/ci.yml"), "utf8"));
  const scopeScript = readFileSync(join(ROOT, "scripts/ci-scope-diff.sh"), "utf8");

  // The script computes the branch point to the head:  the pull request's own
  // two ends.  Diffing from the stored base SHA to the merge commit folded
  // main's newer commits into the pull request's scope.
  assert.match(scopeScript, /git merge-base "\$base_sha" "\$head_sha"/);
  assert.match(scopeScript, /git diff --no-renames --name-only -z "\$scope_base" "\$head_sha"/);

  const classifier = workflow.jobs.changes.steps.find((step) => step.id === "scope");
  const gate = workflow.jobs.ios.steps.find(
    (step) => step.name === "Prove the iOS build ran or that no iOS paths changed",
  );

  for (const [name, step] of [["changes", classifier], ["ios", gate]]) {
    assert.ok(step, name);
    // The head is the pull request's head,  not the merge commit.
    assert.equal(step.env.HEAD_SHA, "${{ github.event.pull_request.head.sha || github.sha }}", name);
    assert.equal(step.env.BASE_SHA, "${{ github.event.pull_request.base.sha || github.event.before }}", name);
    // One script,  one diff,  so the classifier and the required check's
    // replay can never drift apart.
    assert.match(step.run, /scripts\/ci-scope-diff\.sh "\$BASE_SHA" "\$HEAD_SHA"/, name);
    // The workflow never diffs a range itself.
    assert.doesNotMatch(step.run, /git diff/, name);
  }
});

test("every workflow that classifies a pull request reads the one shared scope", () => {
  // The same stale-base bug lived in three workflows.  The classifier in
  // ci.yml read the stored base SHA to the merge commit,  which folded
  // main's newer commits into the pull request's scope;  the E2E and Mac
  // packaging gates did the same.  One script,  one scope,  so a pull
  // request's cost is the pull request's own changes.
  const scopeScript = readFileSync(join(ROOT, "scripts/ci-scope-diff.sh"), "utf8");
  assert.match(scopeScript, /git merge-base "\$base_sha" "\$head_sha"/);

  for (const workflowFile of ["e2e.yml", "mac-package-gate.yml"]) {
    const source = readFileSync(join(ROOT, ".github/workflows", workflowFile), "utf8");
    const step = source;
    // The scope comes from the shared script.
    assert.match(step, /scripts\/ci-scope-diff\.sh "\$BASE_SHA" "\$HEAD_SHA"/, workflowFile);
    // The head is the pull request's head,  not the merge commit.
    assert.match(
      step,
      /HEAD_SHA: \$\{\{ github\.event\.pull_request\.head\.sha \|\| github\.sha \}\}/,
      workflowFile,
    );
    // The workflow never diffs a range itself.
    assert.doesNotMatch(step, /git diff --no-renames --name-only/, workflowFile);
  }
});

test("no Linux packaging job remains in ci.yml (BF-2500 clean break)", () => {
  const workflow = parse(readFileSync(join(ROOT, ".github/workflows/ci.yml"), "utf8"));

  // The Ubuntu desktop package job is gone with the Windows matrix leg; the
  // mac gate lives in mac-package-gate.yml and the VM image in
  // vm-image-build.yml, neither of which is a ci.yml job.
  assert.equal(workflow.jobs["package-linux"], undefined);
  for (const job of Object.values(workflow.jobs)) {
    assert.doesNotMatch(JSON.stringify(job), /package-linux|windows-latest/);
  }

  // Neither the docs_only-only "test" job nor the changes job itself gained
  // one of these area gates by accident.
  assert.equal(workflow.jobs.test.steps.some((step) => /_changed/.test(step.if ?? "")), false);

  const classifier = workflow.jobs.changes.steps.find((step) => step.id === "scope");
  for (const output of ["ios_changed", "mac_app_changed", "packaging_changed"]) {
    assert.equal(workflow.jobs.changes.outputs[output], `\${{ steps.scope.outputs.${output} }}`);
    // Scheduled/dispatched runs and an unresolvable base SHA both fall back
    // to the full gate -- every area reported changed, not skipped.
    const occurrences = classifier.run.match(new RegExp(`echo "${output}=true"`, "g")) ?? [];
    assert.equal(occurrences.length, 2, `${output} fallback branches`);
  }
});

function runIosGate(paths, env, summaryFile) {
  const childEnv = { ...process.env, ...env };
  if (summaryFile) childEnv.GITHUB_STEP_SUMMARY = summaryFile;
  return spawnSync(process.execPath, [join(ROOT, "scripts/ci-ios-gate.mjs")], {
    cwd: ROOT,
    input: Buffer.from(paths.join("\0")),
    encoding: "utf8",
    env: childEnv,
  });
}

test("the required iOS check is a diff replay, not an echo, and the build job has no skip step", () => {
  const workflow = parse(readFileSync(join(ROOT, ".github/workflows/ci.yml"), "utf8"));
  const source = readFileSync(join(ROOT, ".github/workflows/ci.yml"), "utf8");
  assert.doesNotMatch(source, /iOS-unrelated fast path/);

  const iosBuild = workflow.jobs["ios-build"];
  assert.ok(iosBuild, "ios-build job");
  assert.equal(iosBuild.needs, "changes");
  assert.match(
    iosBuild.if,
    /needs\.changes\.outputs\.docs_only != 'true' && needs\.changes\.outputs\.ios_changed == 'true'/,
  );
  assert.equal(iosBuild["runs-on"], "xcode-27");
  assert.equal(iosBuild.steps.some((step) => /echo /.test(step.run ?? "")), false);
  assert.equal(iosBuild.steps.some((step) => step.name === "Swift package tests"), true);
  assert.equal(iosBuild.steps.some((step) => step.name === "Build the iOS app (unsigned)"), true);

  const gate = workflow.jobs.ios;
  // Ruleset 21771270 requires this context string.  A rename here would
  // report a different check and leave the required one missing.
  assert.equal(gate.name, "Swift tests + iOS build");
  assert.deepEqual(gate.needs, ["changes", "ios-build"]);
  assert.match(gate.if, /always\(\)/);
  assert.match(gate.if, /needs\.changes\.result == 'success'/);
  assert.equal(gate["runs-on"], "ubuntu-latest");
  const checkout = gate.steps.find((step) => String(step.uses ?? "").startsWith("actions/checkout@"));
  assert.equal(checkout.with["fetch-depth"], 0);
  const verify = gate.steps.find((step) => step.name === "Prove the iOS build ran or that no iOS paths changed");
  assert.ok(verify);
  assert.match(verify.run, /ci-ios-gate\.mjs/);
  assert.match(verify.run, /scripts\/ci-scope-diff\.sh "\$BASE_SHA" "\$HEAD_SHA"/);
  assert.doesNotMatch(verify.run, /^echo /m);
});

test("the iOS required gate accepts a skip only when the replay proves no iOS work", () => {
  const skip = runIosGate(["server/index.ts"], {
    DOCS_ONLY: "false",
    IOS_CHANGED: "false",
    IOS_BUILD_RESULT: "skipped",
    EVENT_NAME: "pull_request",
  });
  assert.equal(skip.status, 0, skip.stderr);
  assert.match(skip.stdout, /gate_verdict: skipped_no_ios_relevant_paths/);
  assert.match(skip.stdout, /outcome: skipped_no_ios_relevant_paths/);
  assert.doesNotMatch(skip.stdout, /server\/index\.ts/);

  const docs = runIosGate(["docs/EFFORT-LOG.md"], {
    DOCS_ONLY: "true",
    IOS_CHANGED: "false",
    IOS_BUILD_RESULT: "skipped",
    EVENT_NAME: "pull_request",
  });
  assert.equal(docs.status, 0, docs.stderr);
  assert.match(docs.stdout, /gate_verdict: skipped_docs_only/);

  const built = runIosGate(["ios/project.yml"], {
    DOCS_ONLY: "false",
    IOS_CHANGED: "true",
    IOS_BUILD_RESULT: "success",
    EVENT_NAME: "pull_request",
  });
  assert.equal(built.status, 0, built.stderr);
  assert.match(built.stdout, /gate_verdict: build_required/);
  assert.match(built.stdout, /outcome: swift_tests_and_ios_build_ran/);

  const missingBuild = runIosGate(["ios/project.yml"], {
    DOCS_ONLY: "false",
    IOS_CHANGED: "true",
    IOS_BUILD_RESULT: "skipped",
    EVENT_NAME: "pull_request",
  });
  assert.notEqual(missingBuild.status, 0);
  assert.match(missingBuild.stderr, /require a successful ios-build/);

  const mismatch = runIosGate(["server/index.ts"], {
    DOCS_ONLY: "false",
    IOS_CHANGED: "true",
    IOS_BUILD_RESULT: "skipped",
    EVENT_NAME: "pull_request",
  });
  assert.notEqual(mismatch.status, 0);
  assert.match(mismatch.stderr, /do not match a fresh diff replay/);

  const echoBypass = runIosGate(["scripts/ci-ios-gate.mjs"], {
    DOCS_ONLY: "false",
    IOS_CHANGED: "false",
    IOS_BUILD_RESULT: "skipped",
    EVENT_NAME: "pull_request",
  });
  assert.notEqual(echoBypass.status, 0);
  assert.match(echoBypass.stderr, /do not match a fresh diff replay/);

  const scheduled = runIosGate([], {
    DOCS_ONLY: "false",
    IOS_CHANGED: "true",
    IOS_BUILD_RESULT: "success",
    EVENT_NAME: "schedule",
  });
  assert.equal(scheduled.status, 0, scheduled.stderr);
  assert.match(scheduled.stdout, /outcome: swift_tests_and_ios_build_ran/);

  const scheduledSkip = runIosGate([], {
    DOCS_ONLY: "false",
    IOS_CHANGED: "true",
    IOS_BUILD_RESULT: "skipped",
    EVENT_NAME: "workflow_dispatch",
  });
  assert.notEqual(scheduledSkip.status, 0);
  assert.match(scheduledSkip.stderr, /require a successful ios-build/);
});

test("the iOS gate keeps changed paths out of workflow-command stdout", () => {
  // The Windows runner has no /tmp, so a hardcoded path becomes D:\tmp and
  // the summary write throws ENOENT.  Use the process temp directory.
  const dir = mkdtempSync(join(tmpdir(), "ci-ios-gate-"));
  const summaryFile = join(dir, "summary.md");
  try {
    const hostile = runIosGate(["::error::pwned"], {
      DOCS_ONLY: "false",
      IOS_CHANGED: "false",
      IOS_BUILD_RESULT: "skipped",
      EVENT_NAME: "pull_request",
    }, summaryFile);
    assert.equal(hostile.status, 0, hostile.stderr);
    assert.doesNotMatch(hostile.stdout, /^::error::pwned/m);
    const summary = readFileSync(summaryFile, "utf8");
    assert.match(summary, /No iOS build ran/);
    assert.match(summary, /- ::error::pwned/);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test("the weekly full run is registered with the Sentry cron reporter", () => {
  const workflow = parse(readFileSync(join(ROOT, ".github/workflows/ci.yml"), "utf8"));
  const schedule = workflow.on.schedule[0].cron;
  const testJob = workflow.jobs.test;
  const testMatrix = testJob.strategy.matrix.include;
  // TEMP BF-2066/BF-2627: both required check names run on ubuntu-latest while
  // hosted macos runners stay unallocated.  The budget follows the check name,
  // so the macos-latest check keeps a macOS-grade budget while it runs on
  // ubuntu, and the ubuntu check gets headroom of its own.
  const testTimeoutExpression = "${{ matrix.check == 'macos-latest' && 45 || 35 }}";
  const matrixBudgets = testMatrix.map(({ check }) => [
    check,
    check === "macos-latest" ? 45 : 35,
  ]);
  assert.equal(testJob["timeout-minutes"], testTimeoutExpression);
  assert.deepEqual(matrixBudgets, [
    ["macos-latest", 45],
    ["ubuntu-latest", 35],
  ]);
  const otherJobTimeouts = Object.values(workflow.jobs)
    .filter((job) => job !== testJob)
    .map((job) => job["timeout-minutes"] ?? 0);
  assert.ok(otherJobTimeouts.every(Number.isFinite));
  const maxJobTimeout = Math.max(
    ...otherJobTimeouts,
    ...matrixBudgets.map(([, minutes]) => minutes),
  );
  const probe = spawnSync(
    "python3",
    [
      "-c",
      [
        "import importlib.util,json,pathlib",
        "p=pathlib.Path('scripts/sentry-ci-report.py')",
        "s=importlib.util.spec_from_file_location('sentry_ci_report', p)",
        "m=importlib.util.module_from_spec(s)",
        "s.loader.exec_module(m)",
        "print(json.dumps({'schedules':m.CRON_SCHEDULES,'margins':m.CRON_CHECKIN_MARGIN_OVERRIDES}))",
      ].join(";"),
    ],
    { cwd: ROOT, encoding: "utf8" },
  );

  assert.equal(probe.status, 0, probe.stderr);
  const reporter = JSON.parse(probe.stdout);
  assert.equal(reporter.schedules.CI, schedule);
  assert.ok(reporter.margins.CI >= maxJobTimeout + 20);
});

test("every host runs the canonical complete test chain without masking failures", () => {
  const workflow = parse(readFileSync(join(ROOT, ".github/workflows/ci.yml"), "utf8"));
  const job = workflow.jobs.test;
  // The required contexts stay "typecheck + test (macos-latest)" and
  // "typecheck + test (ubuntu-latest)".  Hosted macos-latest does not
  // allocate a runner (BF-2066) and macos-14 is retiring (BF-2587), so
  // the mac leg runs on macos-15.  Ubuntu keeps its own label.
  assert.equal(job.name, "typecheck + test (${{ matrix.check }})");
  // TEMP BF-2066/BF-2627: required "macos-latest" context runs on ubuntu until
  // hosted macos-15 runners allocate again.  Check names stay required by ruleset.
  assert.deepEqual(job.strategy.matrix.include, [
    { os: "ubuntu-latest", check: "macos-latest" },
    { os: "ubuntu-latest", check: "ubuntu-latest" },
  ]);
  assert.match(String(job["runs-on"]), /matrix\.os/);
  assert.doesNotMatch(String(job["runs-on"]), /macos-latest/);
  assert.notEqual(job["continue-on-error"], true);
  const gates = job.steps.filter((step) => step.run?.trim() === "pnpm test");
  assert.equal(gates.length, 1, "CI must call the package test chain, not a copied subset");
  assert.equal(gates[0].if, "needs.changes.outputs.docs_only != 'true'");
  assert.notEqual(gates[0]["continue-on-error"], true);
  const vite = job.steps.find((step) => step.run?.includes("vite build"));
  assert.equal(vite.if, "needs.changes.outputs.docs_only != 'true' && matrix.os == 'ubuntu-latest'");
});

test("the test job checks out full history so the effort ledger guard can find its merge base", () => {
  // A depth-1 checkout has no remote main branch.  The guard (scripts/effort-log-integrity.node-test.mjs)
  // then had no comparison point and skipped itself on every pull request.
  const workflow = parse(readFileSync(join(ROOT, ".github/workflows/ci.yml"), "utf8"));
  const checkout = workflow.jobs.test.steps.find((step) => String(step.uses ?? "").startsWith("actions/checkout@"));
  assert.ok(checkout, "the test job must check out the repository");
  assert.equal(checkout.with?.["fetch-depth"], 0);
  assert.equal(checkout.with?.filter, "blob:none");
});

test("CI full-history checkouts preserve the commit graph without downloading historic blobs", () => {
  const workflow = parse(readFileSync(join(ROOT, ".github/workflows/ci.yml"), "utf8"));
  const checkouts = Object.values(workflow.jobs).flatMap((job) =>
    (job.steps ?? []).filter((step) => String(step.uses ?? "").startsWith("actions/checkout@")),
  );
  const fullHistoryCheckouts = checkouts.filter((step) => step.with?.["fetch-depth"] === 0);

  assert.equal(fullHistoryCheckouts.length, 3);
  for (const checkout of fullHistoryCheckouts) {
    assert.equal(checkout.with.filter, "blob:none");
  }

  const ledgerGuard = workflow.jobs.changes.steps.find((step) =>
    /effort-log-integrity\.node-test\.mjs/.test(step.run ?? ""),
  );
  assert.ok(ledgerGuard, "the history guard must remain present");
  assert.match(
    readFileSync(join(ROOT, "scripts/effort-log-integrity.node-test.mjs"), "utf8"),
    /git", \["show"/,
  );
});

test("required full-history workflows use blobless checkouts", () => {
  const workflows = [
    { file: "e2e.yml", jobName: "changes", proof: /ci-scope-diff\.sh/ },
    { file: "mac-package-gate.yml", jobName: "scope", proof: /ci-scope-diff\.sh/ },
    { file: "node-ci.yml", jobName: "lint", proof: /check-lint-baseline\.mjs/ },
  ];
  for (const { file: workflowFile, jobName, proof } of workflows) {
    const workflow = parse(readFileSync(join(ROOT, ".github/workflows", workflowFile), "utf8"));
    const job = workflow.jobs[jobName];
    assert.ok(job, `${workflowFile} job`);
    const checkout = job.steps.find((step) => String(step.uses ?? "").startsWith("actions/checkout@"));
    assert.ok(checkout, `${workflowFile} checkout`);
    assert.equal(checkout.with?.["fetch-depth"], 0, `${workflowFile} must retain full history`);
    assert.equal(checkout.with?.filter, "blob:none", `${workflowFile} must avoid downloading historic blobs`);
    assert.match(job.steps.map((step) => step.run ?? "").join("\n"), proof);
  }
});

test("a later push cannot cancel an earlier main run before it dispatches jobs", () => {
  // GitHub cancels the older pending run in a shared group.  On
  // `ci-${{ github.ref }}` that cancellation happens with zero jobs, so
  // the commit has no required-check verdict.  Pushes, schedules and
  // dispatches therefore key off the event and the commit.  A pull
  // request still shares one ref group and cancels only its own
  // superseded head.
  const workflow = parse(readFileSync(join(ROOT, ".github/workflows/ci.yml"), "utf8"));
  assert.equal(
    workflow.concurrency.group,
    "${{ github.event_name == 'pull_request' && format('ci-pr-{0}', github.ref) || format('ci-{0}-{1}', github.event_name, github.sha) }}",
  );
  assert.equal(workflow.concurrency["cancel-in-progress"], "${{ github.event_name == 'pull_request' }}");
  assert.doesNotMatch(workflow.concurrency.group, /ci-\$\{\{\s*github\.ref\s*\}\}/);
});

test("a documentation-only change still runs the effort ledger guard", () => {
  // docs/EFFORT-LOG.md is documentation, so a ledger-only pull request skips the test job's
  // full chain.  The classify job already has full history, so it carries the guard.
  const workflow = parse(readFileSync(join(ROOT, ".github/workflows/ci.yml"), "utf8"));
  const steps = workflow.jobs.changes.steps;
  const checkout = steps.find((step) => String(step.uses ?? "").startsWith("actions/checkout@"));
  assert.equal(checkout.with["fetch-depth"], 0);
  assert.equal(checkout.with.filter, "blob:none");
  const guard = steps.find((step) => /effort-log-integrity\.node-test\.mjs/.test(step.run ?? ""));
  assert.ok(guard, "the changes job must run the effort ledger guard");
  assert.equal(guard.if, checkout.if, "the guard runs exactly when the checkout does");
  assert.notEqual(guard["continue-on-error"], true);
  assert.ok(
    steps.indexOf(guard) > steps.findIndex((step) => step.id === "scope"),
    "the guard runs after the scope outputs are written",
  );
  assert.equal(classifyCIPaths(["docs/EFFORT-LOG.md"]).docsOnly, true);
});


test("Mac composition inputs include its package, resources and CI proof without iOS-only app views", () => {
  for (const path of [
    "ios/MacApp/BotFleetMacApp.swift", "ios/MacUpdater/NativeMacUpdater.swift",
    "ios/Shared/AnimatedWebPAvatar.swift",
    "ios/Assets.xcassets/AppIcon.appiconset/Contents.json",
    "ios/Sources/CompanionCore/NativeHeadlessHostInstaller.swift",
    "ios/Package.swift", "ios/Package.resolved",
    "ios/BotFleet.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved",
    "ios/project.yml", ".github/workflows/ci.yml", "scripts/ci-change-scope.mjs",
    "scripts/ci-scope-diff.sh", "scripts/ios-assert-xcode.sh", "scripts/ios-install-xcodegen.sh",
    "scripts/ios-xcodegen-post.sh",
  ]) assert.equal(isMacAppPath(path), true, path);
  for (const path of ["ios/App/BotFleetApp.swift", "ios/Widgets/BotFleetWidgets.swift", "server/index.ts"])
    assert.equal(isMacAppPath(path), false, path);
  const project = parse(readFileSync(join(ROOT, "ios/project.yml"), "utf8"));
  for (const entry of project.targets.BotFleetMac.sources)
    assert.equal(isMacAppPath(`ios/${entry.path}/fixture.swift`), true, entry.path);
  assert.ok(project.targets.BotFleetMac.dependencies.some((entry) => entry.package === "CompanionCore"));
  assert.equal(isMacAppPath("ios/Sources/CompanionCore/fixture.swift"), true);
});
