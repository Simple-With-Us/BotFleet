import assert from "node:assert/strict";
import { readFileSync, readdirSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import test from "node:test";
import { parse } from "yaml";
import { spawnSync } from "node:child_process";
import { mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";

const ROOT = join(dirname(fileURLToPath(import.meta.url)), "..");
const read = (path) => readFileSync(join(ROOT, path), "utf8");

test("every managed action caller supplies a scoped token and no machine identity input", () => {
  const paths = readdirSync(join(ROOT, ".github/workflows")).filter((name) => /\.ya?ml$/.test(name));
  const expectedCallers = new Map([
    ["ios-ship.yml:plan-build", 1],
    ["ios-ship.yml:ship", 1],
    ["native-mac-release.yml:prepare", 1],
    ["native-mac-release.yml:mac-native", 4],
    ["sentry-ci-report.yml:report", 1],
    ["sentry-deploy.yml:record-production-deploy", 1],
    ["sentry-testflight.yml:record-testflight-availability", 1],
  ]);
  const callersByJob = new Map();
  for (const path of paths) {
    const workflow = parse(read(`.github/workflows/${path}`));
    for (const [jobId, job] of Object.entries(workflow.jobs ?? {})) {
      for (const step of job.steps ?? []) {
        if (step.uses !== "./.github/actions/infisical-secrets") continue;
        const key = `${path}:${jobId}`;
        callersByJob.set(key, (callersByJob.get(key) ?? 0) + 1);
        assert.ok(step.with?.token, `${path}: ${step.name} is missing a service token binding`);
        assert.equal(step.with?.["client-id"], undefined, path);
        assert.equal(step.with?.["client-secret"], undefined, path);
        assert.ok(step.with?.["project-id"], `${path}: project locator is missing`);
      }
    }
    assert.doesNotMatch(read(`.github/workflows/${path}`), /secrets\.INFISICAL_(?:AUTOMATION_|UNIVERSAL_AUTH_|CLIENT_)/);
  }
  // Require coverage of the supported jobs while auditing any newly added callers above.
  for (const [job, minimum] of expectedCallers) {
    assert.ok((callersByJob.get(job) ?? 0) >= minimum, `${job}: expected at least ${minimum} managed action caller(s)`);
  }
});

test("native release and Vercel catch-up use their dedicated pending bindings", () => {
  const native = parse(read(".github/workflows/native-mac-release.yml"));
  for (const job of Object.values(native.jobs)) {
    for (const step of job.steps ?? []) {
      if (step.uses === "./.github/actions/infisical-secrets") assert.equal(step.with.token, "${{ secrets.INFISICAL_NATIVE_RELEASE_READ_TOKEN }}");
    }
  }
  const vercel = parse(read(".github/workflows/vercel-catch-up.yml"));
  const bindingStep = vercel.jobs.deploy.steps.find((step) => step.id === "credentials");
  const fetchStep = vercel.jobs.deploy.steps.find((step) => step.run === "node scripts/infisical-fetch.mjs");
  assert.equal(bindingStep.env.INFISICAL_TOKEN, "${{ secrets.BOTFLEET_VERCEL_CATCHUP_READ_TOKEN }}");
  assert.equal(fetchStep.env.INFISICAL_TOKEN, "${{ secrets.BOTFLEET_VERCEL_CATCHUP_READ_TOKEN }}");
  assert.equal(fetchStep.env.INFISICAL_ENVIRONMENT, "prod");
  assert.equal(fetchStep.env.INFISICAL_SECRET_PATH, "${{ vars.INFISICAL_VERCEL_CATCH_UP_SECRET_PATH }}");
  assert.equal(fetchStep.env.INFISICAL_NAMES, "VERCEL_TOKEN");
  assert.equal(fetchStep.env.INFISICAL_REQUIRED, "VERCEL_TOKEN");
});

test("Vercel catch-up pauses without its binding and admits only the token path when bound", () => {
  const steps = parse(read(".github/workflows/vercel-catch-up.yml")).jobs.deploy.steps;
  const gate = steps.find((step) => step.id === "credentials");
  const fetchStep = steps.find((step) => step.run === "node scripts/infisical-fetch.mjs");
  assert.equal(fetchStep.if, "steps.credentials.outputs.available == 'true'");
  assert.equal(steps.find((step) => step.id === "gate").if, fetchStep.if);
  const cases = [
    { token: "", secretPath: "", available: false },
    { token: "fixture-token", secretPath: "", available: false },
    { token: "fixture-token", secretPath: "/", available: false },
    ...["//", "///", "/./", "/../", "/fleet/../", "/fleet/./vercel", "/fleet//vercel", "/fleet/vercel//",
      "/fleet/.", "/fleet/..", "fleet/vercel", "/fleet/*", "/fleet/?", "/fleet/[", "/fleet/]", "/fleet/{", "/fleet/}"]
      .map((secretPath) => ({ token: "fixture-token", secretPath, available: false })),
    { token: "", secretPath: "/fleet/vercel", available: false },
    { token: "fixture-token", secretPath: "/fleet/vercel", available: true },
    { token: "fixture-token", secretPath: "/fleet/vercel/", available: true },
    { token: "fixture-token", secretPath: "/fleet/.vercel/v1..2", available: true },
    { token: "fixture-token", secretPath: "/fleet/%2e%2e", available: true },
  ];
  for (const { token, secretPath, available } of cases) {
    const dir = mkdtempSync(join(tmpdir(), "vercel-binding-fixture-"));
    try {
      const output = join(dir, "output");
      const summary = join(dir, "summary");
      writeFileSync(output, "");
      writeFileSync(summary, "");
      const result = spawnSync("bash", ["-e", "-c", gate.run], {
        encoding: "utf8", cwd: dir,
        env: { PATH: process.env.PATH, INFISICAL_TOKEN: token, INFISICAL_SECRET_PATH: secretPath, GITHUB_OUTPUT: output, GITHUB_STEP_SUMMARY: summary },
      });
      assert.equal(result.status, 0, result.stderr);
      assert.equal(readFileSync(output, "utf8").trim(), `available=${available}`);
      if (!available) assert.match(readFileSync(summary, "utf8"), /paused until its dedicated token and non-root Infisical folder are bound/);
      else assert.equal(readFileSync(summary, "utf8"), "");
      assert.doesNotMatch(result.stdout + result.stderr + readFileSync(output, "utf8") + readFileSync(summary, "utf8"), /fixture-token/);
    } finally { rmSync(dir, { recursive: true, force: true }); }
  }
});

test("managed helpers have no universal-auth implementation or Automation lookup", () => {
  const action = parse(read(".github/actions/infisical-secrets/action.yml"));
  assert.equal(action.inputs["client-id"], undefined);
  assert.equal(action.inputs["client-secret"], undefined);
  assert.equal(action.runs.steps[0].env.INFISICAL_CLIENT_ID, undefined);
  assert.equal(action.runs.steps[0].env.INFISICAL_CLIENT_SECRET, undefined);
  assert.doesNotMatch(read("scripts/infisical-fetch.mjs"), /loginUniversalAuth|universal-auth\/login|env\.INFISICAL_CLIENT_/);
  assert.doesNotMatch(read("scripts/infisical-migrate.mjs"), /loginImpl|login\(/);
  const launcher = read("scripts/botfleet-server-start.sh");
  assert.doesNotMatch(launcher, /INFISICAL_AUTOMATION_CLIENT_|first_fleet_secret INFISICAL_CLIENT_/);
  assert.match(launcher, /first_fleet_secret BOTFLEET_HARNESS_INFISICAL_READ_TOKEN/);
  assert.match(launcher, /first_fleet_secret BOTFLEET_HARNESS_INFISICAL_WRITE_TOKEN/);
});
