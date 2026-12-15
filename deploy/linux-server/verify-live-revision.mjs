import { execFileSync } from "node:child_process";
import { realpathSync } from "node:fs";
import { basename, dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

// The deterministic live-revision check.  A BotFleet server pins its git
// identity at startup (server/runtime-identity.ts) and reports it on
// /api/health as `sourceCommit` and `sourceDirty`; a checkout moved
// afterwards cannot relabel the running process.  This script reads that
// answer and compares it with the commit a deploy was supposed to land, and
// it ends in exactly one verdict — no watcher, no agent judgment:
//
//   VERDICT PASS          the live revision is the expected commit (exact
//                         mode), or is that commit or one of its descendants
//                         (ancestor mode), and the tree it booted from was
//                         clean.  Exit 0.
//   VERDICT NOT DEPLOYED  the readback answered, and what it names is not
//                         the expected revision: a different commit, a
//                         commit that is not a descendant, or the right
//                         commit booted from a dirty tree, whose running
//                         code the commit alone does not describe.  Exit 1.
//   VERDICT BLOCKED       the readback could not answer: the server is
//                         unreachable, the answer is not a BotFleet health
//                         payload, it carries no usable revision (a server
//                         that predates the readback, or one that booted
//                         without a readable git identity), or ancestry
//                         could not be judged from the checkout.  Exit 2.

export const PASS_EXIT_CODE = 0;
export const NOT_DEPLOYED_EXIT_CODE = 1;
export const BLOCKED_EXIT_CODE = 2;

const COMMIT_PATTERN = /^[a-f0-9]{40}$/;
const UNKNOWN_COMMIT = "0".repeat(40);

/** A full 40-hex commit, or null when the value cannot name one. */
export function asCommit(value) {
  if (value === null || value === undefined) return null;
  const lowered = String(value).trim().toLowerCase();
  return COMMIT_PATTERN.test(lowered) ? lowered : null;
}

/** An expected value: a full commit only.  A shorter prefix can name
 *  more than one commit, and a check that can pass on the wrong commit
 *  proves nothing, so prefixes are refused as usage errors. */
export function asExpected(value) {
  if (value === null || value === undefined) return null;
  const lowered = String(value).trim().toLowerCase();
  return COMMIT_PATTERN.test(lowered) ? lowered : null;
}

// The gates every verdict shares: the answer must be a BotFleet health
// payload carrying a usable, honestly-clean-or-dirty revision.  Returns
// { live, dirty } or { blocked: reason }.
function readRevision(body) {
  if (body === null || body === undefined || Array.isArray(body) || body.app !== "botfleet") {
    return { blocked: "the answer is not a BotFleet health payload" };
  }
  const live = asCommit(body.sourceCommit);
  if (live === null) {
    return { blocked: "the health payload carries no sourceCommit; the server predates the revision readback" };
  }
  if (live === UNKNOWN_COMMIT) {
    return { blocked: "the server booted without a readable git identity (sourceCommit is all zeros)" };
  }
  if (body.sourceDirty !== true && body.sourceDirty !== false) {
    return { blocked: "the health payload carries no usable sourceDirty, so the readback cannot prove what the commit describes" };
  }
  return { live, dirty: body.sourceDirty };
}

function dirtyVerdict(live) {
  return {
    verdict: "NOT DEPLOYED",
    reason: `live revision ${live} booted from a dirty tree, so the running code is not exactly that commit`,
    live,
  };
}

/** Judge a health payload against an expected commit. */
export function judgeExact({ expected, body }) {
  const read = readRevision(body);
  if (read.blocked) return { verdict: "BLOCKED", reason: read.blocked, live: null };
  if (read.live !== expected) {
    return { verdict: "NOT DEPLOYED", reason: `live revision ${read.live} is not the expected ${expected}`, live: read.live };
  }
  if (read.dirty) return dirtyVerdict(read.live);
  return { verdict: "PASS", reason: null, live: read.live };
}

/** Judge ancestry in a checkout: "ancestor", "not-ancestor", or a BLOCKED
 *  reason when the checkout cannot answer (git missing, or a commit object
 *  the checkout does not hold). */
export function checkAncestry({ ancestor, live, checkout }) {
  const git = (...args) => execFileSync("git", ["-C", checkout, ...args], {
    encoding: "utf8", timeout: 20_000, stdio: ["ignore", "pipe", "pipe"],
  });
  for (const commit of [ancestor, live]) {
    try {
      git("cat-file", "-e", `${commit}^{commit}`);
    } catch {
      return { state: "unknown", reason: `commit ${commit} is not present in the checkout at ${checkout}; fetch it first` };
    }
  }
  try {
    git("merge-base", "--is-ancestor", ancestor, live);
    return { state: "ancestor", reason: null };
  } catch (error) {
    if (error && error.status === 1) return { state: "not-ancestor", reason: null };
    return { state: "unknown", reason: `git merge-base could not judge ancestry in the checkout at ${checkout}` };
  }
}

/** Judge a health payload in ancestor mode: the live revision must be the
 *  named commit or one of its descendants, from a clean tree. */
export function judgeAncestor({ ancestor, body, checkout }) {
  const read = readRevision(body);
  if (read.blocked) return { verdict: "BLOCKED", reason: read.blocked, live: null };
  if (read.live === ancestor) {
    if (read.dirty) return dirtyVerdict(read.live);
    return { verdict: "PASS", reason: null, live: read.live };
  }
  const ancestry = checkAncestry({ ancestor, live: read.live, checkout });
  if (ancestry.state === "unknown") return { verdict: "BLOCKED", reason: ancestry.reason, live: read.live };
  if (ancestry.state === "not-ancestor") {
    return { verdict: "NOT DEPLOYED", reason: `live revision ${read.live} is not the expected ${ancestor} or a descendant of it`, live: read.live };
  }
  if (read.dirty) return dirtyVerdict(read.live);
  return { verdict: "PASS", reason: null, live: read.live };
}

/** Read /api/health.  Throws an Error whose message is the BLOCKED reason. */
export async function fetchHealth({ baseUrl, timeoutMs }) {
  let response;
  try {
    response = await fetch(`${baseUrl}/api/health`, { signal: AbortSignal.timeout(timeoutMs) });
  } catch (error) {
    throw new Error(`the server at ${baseUrl} could not be reached (${error?.cause?.code ?? error?.name ?? "fetch failed"})`);
  }
  if (!response.ok) throw new Error(`the health route at ${baseUrl} answered HTTP ${response.status}`);
  try {
    return await response.json();
  } catch {
    throw new Error(`the health route at ${baseUrl} answered a body that is not JSON`);
  }
}

function parseArgs(argv) {
  const args = { baseUrl: "http://127.0.0.1:8799", timeoutMs: 10_000, checkout: null, expect: null, expectAncestor: null };
  for (let i = 0; i < argv.length; i += 1) {
    const flag = argv[i];
    const value = argv[i + 1];
    if (flag === "--expect" && value !== undefined) { args.expect = value; i += 1; }
    else if (flag === "--expect-ancestor" && value !== undefined) { args.expectAncestor = value; i += 1; }
    else if (flag === "--base-url" && value !== undefined) { args.baseUrl = value.replace(/\/$/, ""); i += 1; }
    else if (flag === "--checkout" && value !== undefined) { args.checkout = value; i += 1; }
    else if (flag === "--timeout-ms" && value !== undefined && /^[1-9][0-9]*$/.test(value)) { args.timeoutMs = Number(value); i += 1; }
    else return null;
  }
  if ((args.expect === null) === (args.expectAncestor === null)) return null;
  return args;
}

const USAGE = `usage: node deploy/linux-server/verify-live-revision.mjs --expect <commit> [--base-url <url>] [--timeout-ms <ms>]
       node deploy/linux-server/verify-live-revision.mjs --expect-ancestor <commit> [--base-url <url>] [--checkout <path>] [--timeout-ms <ms>]`;

async function main(argv) {
  const args = parseArgs(argv);
  if (args === null) {
    console.error(USAGE);
    return BLOCKED_EXIT_CODE;
  }
  const scriptDir = dirname(fileURLToPath(import.meta.url));
  const checkout = args.checkout ?? process.env.BF_CODE ?? join(scriptDir, "..", "..");
  let body;
  try {
    body = await fetchHealth({ baseUrl: args.baseUrl, timeoutMs: args.timeoutMs });
  } catch (error) {
    console.log("VERDICT BLOCKED");
    console.log(`reason: ${error.message}`);
    return BLOCKED_EXIT_CODE;
  }
  let result;
  let expectedLabel;
  if (args.expect !== null) {
    const expected = asExpected(args.expect);
    if (expected === null) {
      console.error(`--expect must be a full 40-character commit, got: ${args.expect}`);
      return BLOCKED_EXIT_CODE;
    }
    result = judgeExact({ expected, body });
    expectedLabel = `${expected} (exact)`;
  } else {
    const ancestor = asCommit(args.expectAncestor);
    if (ancestor === null) {
      console.error(`--expect-ancestor must be a full 40-character commit, got: ${args.expectAncestor}`);
      return BLOCKED_EXIT_CODE;
    }
    result = judgeAncestor({ ancestor, body, checkout });
    expectedLabel = `${ancestor} (ancestor)`;
  }
  console.log(`VERDICT ${result.verdict}`);
  console.log(`live revision: ${result.live ?? "unreadable"}`);
  console.log(`expected: ${expectedLabel}`);
  if (result.reason) console.log(`reason: ${result.reason}`);
  if (result.verdict === "PASS") return PASS_EXIT_CODE;
  if (result.verdict === "NOT DEPLOYED") return NOT_DEPLOYED_EXIT_CODE;
  return BLOCKED_EXIT_CODE;
}

let entry = false;
try {
  const modulePath = fileURLToPath(import.meta.url);
  entry = basename(modulePath) === "verify-live-revision.mjs" && realpathSync(process.argv[1]) === realpathSync(modulePath);
} catch { /* imported by the tests */ }
if (entry) {
  process.exitCode = await main(process.argv.slice(2));
}
