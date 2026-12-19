#!/usr/bin/env node
/**
 * Minimal App Store Connect API client. No dependencies beyond Node's
 * built-in crypto (ES256 JWT signing) and fetch (Node 18+).
 *
 * Auth: the App Store Connect credential comes from the store and from
 * nowhere else (never prints values):
 *   1. Infisical Fleet-OPS through the shared scoped reader, with this
 *      client's own read-only service token account:  /asc holds
 *      ASC_KEY_ID, ASC_ISSUER_ID and ASC_KEY_P8, and the APPLE_API_* names
 *      are the alternates the release tooling stores.  The value is kept in
 *      memory only (AFC-359: the retired secrets folder is never read).
 *
 * The environment is NOT a credential source (owner ruling, November 22,
 * 2026:  every secret resolves from the store, and the environment carries
 * no copy of a value).  APPLE_API_KEY_ID, APPLE_API_ISSUER_ID,
 * APPLE_API_KEY_P8_BASE64, ASC_KEY_ID, ASC_ISSUER_ID and ASC_KEY_P8 are
 * ignored here, and a hand-set value can never replace the reviewed grant.
 *
 * ASC_KEY_PATH IS NOT A CREDENTIAL SOURCE (AFC-459, Kody rule 42 on the
 * CodeCaps PR #271 review):  a path on disk is not an approved secret
 * source, so this client never reads one.  The shell layer that owns the
 * credential writes a short-lived mode-600 copy for the Apple tools that
 * need a key on disk.
 *
 * Usage:
 *   node asc-api.mjs GET /v1/apps
 *   node asc-api.mjs GET "/v1/apps?filter[bundleId]=trade.socratic.app"
 *   node asc-api.mjs PATCH /v1/betaAppReviewDetails/<id> '{"data":{...}}'
 *   node asc-api.mjs latest-build-seq <bundleId> <prefix> [platform] [appleId]
 *   node asc-api.mjs latest-marketing-patch <bundleId> <prefix> [platform] [appleId]
 *   node asc-api.mjs build-floor <bundleId> <version> [platform] [appleId]
 *   node asc-api.mjs plan-release-build <bundleId> [pairedBundleId] [floor...] --merge-stamp <S>
 *   node asc-api.mjs max-build <bundleId> [platform] [appleId]
 *
 * The version-numbering rules live in ./version-plan.mjs (pure, no I/O); this
 * client only fetches the App Store Connect state they need.
 *
 * Prints the raw JSON response to stdout. Caller is responsible for not
 * echoing anything secret-shaped from the response (ASC responses don't
 * carry credentials, only app metadata, so this is safe to print as-is).
 */
import { readFileSync, realpathSync } from "node:fs";
import { execFileSync } from "node:child_process";
import { createHash, createSign } from "node:crypto";
import { join } from "node:path";
import { pathToFileURL } from "node:url";

import { listSecretsRaw } from "../infisical-fetch.mjs";
import { readFleetSecret } from "../lib/fleet-infisical-read.mjs";
import { normalizePrivateKey, writePrivateKeyFile } from "./asc-key.mjs";
import { nextSharedBuild } from "./shared-build.mjs";
import {
  buildFloor,
  isDriftTrain,
  latestMarketingPatch,
  nextMarketingPatch,
  parsePatch
} from "./version-plan.mjs";

// The App Store Connect credential's own read-only service token, and the
// folder its names live in.  A grant covers exactly one folder, so both are
// named here rather than guessed at runtime.
const ASC_SECRET_FOLDER = "/asc";
const ASC_SECRET_ACCOUNT = process.env.FLEET_INFISICAL_ASC_ACCOUNT || "fleet-tools-mm-asc-ro";

// The shape of an App Store Connect key id.  It is the one label that
// becomes part of a file path, so a value that is not a key id is refused
// before it can name anything on disk.
export function isKeyId(value) {
  return /^[A-Za-z0-9]{1,64}$/.test(String(value || ""));
}

// The parts of the credential, and the names each part may live under.
// Every group is one value:  the first name that answers is the value.
const ASC_STORE_GROUPS = [
  ["ASC_KEY_ID", "APPLE_API_KEY_ID"],
  ["ASC_ISSUER_ID", "APPLE_API_ISSUER_ID"],
  ["ASC_KEY_P8", "APPLE_API_KEY_P8", "APPLE_API_KEY_P8_BASE64"],
];

// The two public labels on their own:  a diagnostic reads these and never
// the material.
const ASC_LABEL_GROUPS = [
  ["ASC_KEY_ID", "APPLE_API_KEY_ID"],
  ["ASC_ISSUER_ID", "APPLE_API_ISSUER_ID"],
];

// The consumer's own read-only service token, when the host binds one.
//
// This is the bootstrap binding, not a copy of a value:  the token reaches
// Infisical and the VALUE comes back from the store into this process.  The
// environment never holds the credential, so a hosted runner needs nothing
// but this binding to resolve it.
//
// A hosted runner has no scoped reader, so this is the only way it can reach
// the store at all.  There is no machine identity here and no shared
// account:  the token is this consumer's own read-only grant.
const ASC_STORE_TOKEN = (process.env.INFISICAL_TOKEN || "").trim();
const ASC_STORE_PROJECT_ID = (process.env.INFISICAL_PROJECT_ID || "").trim();
const ASC_STORE_ENVIRONMENT = (process.env.INFISICAL_ENVIRONMENT || "prod").trim();
const ASC_STORE_SITE_URL = (process.env.INFISICAL_SITE_URL || "https://app.infisical.com").trim();

// The folders this consumer's names may live in:  its own folder first, then
// the folder the hosted store reader is pointed at.  A grant covers one
// folder, so the read that a token is allowed to make is the one that
// answers.
const ASC_STORE_PATHS = [...new Set([
  ASC_SECRET_FOLDER,
  (process.env.INFISICAL_SECRET_PATH || "/").trim() || "/",
])];

// Reads one value from Infisical Fleet-OPS through the shared scoped reader.
// Returns "" when absent or unreadable;  never prints the value or the
// reader's stderr.  FLEET_INFISICAL_READER is the test seam.
//
// Every read spawns the reader, and a credential resolution asks for the same
// names more than once, so an answer is kept for the life of the process.  The
// cache holds what the reader said:  a name is read once, and a second ask
// gets that answer rather than a second trip to the vault.
//
// Only a read that answered is kept.  A read that did not answer is asked
// again on the next ask, because a refusal can be a hiccup or a grant that is
// provisioned after the first read, and a cached empty answer would leave the
// credential missing for the rest of the process.
const SCOPED_READ_CACHE = new Map();

function scopedRead(name, folder, account) {
  const key = `${folder}\u0000${account}\u0000${name}`;
  const cached = SCOPED_READ_CACHE.get(key);
  if (cached !== undefined) return cached;
  const got = readFleetSecret(name, folder, account);
  if (got.code !== 0) return "";
  const value = got.value === null ? "" : got.value;
  SCOPED_READ_CACHE.set(key, value);
  return value;
}

// The provenance of a resolved credential:  it names the folder that
// answered and the grant that read it.  It never names a value.
export function credentialSource(folder, kind) {
  return kind === "token"
    ? `Infisical ${folder} (service token binding)`
    : `Infisical ${folder} (scoped reader, account ${ASC_SECRET_ACCOUNT})`;
}

// The credential's parts, taken whole from one source.
//
// A value that is only whitespace is not a value.  The parts of one
// credential belong to one source:  the reader's triple when it answered
// with all three, and otherwise the token's complete set from one folder,
// which replaces the reader's partial one instead of filling it.
export function credentialParts(reader, stored) {
  const readerKeyId = String((reader && reader.keyId) || "").trim();
  const readerIssuerId = String((reader && reader.issuerId) || "").trim();
  const readerMaterial = String((reader && reader.material) || "").trim();
  if (readerKeyId && readerIssuerId && readerMaterial) {
    return { keyId: readerKeyId, issuerId: readerIssuerId, material: readerMaterial };
  }
  const values = (stored && stored.values) || new Map();
  return {
    keyId: String(values.get("ASC_KEY_ID") || values.get("APPLE_API_KEY_ID") || "").trim(),
    issuerId: String(values.get("ASC_ISSUER_ID") || values.get("APPLE_API_ISSUER_ID") || "").trim(),
    material: String(values.get("ASC_KEY_P8") || values.get("APPLE_API_KEY_P8") || values.get("APPLE_API_KEY_P8_BASE64") || "").trim(),
  };
}

// The two public labels, taken as one pair from one source.  A key id from
// one folder and an issuer id from another is a pair that was never issued.
export function labelPair(reader, stored) {
  const readerKeyId = String((reader && reader.keyId) || "").trim();
  const readerIssuerId = String((reader && reader.issuerId) || "").trim();
  if (readerKeyId && readerIssuerId) {
    return { keyId: readerKeyId, issuerId: readerIssuerId };
  }
  const values = (stored && stored.values) || new Map();
  return {
    keyId: String(values.get("ASC_KEY_ID") || values.get("APPLE_API_KEY_ID") || "").trim(),
    issuerId: String(values.get("ASC_ISSUER_ID") || values.get("APPLE_API_ISSUER_ID") || "").trim(),
  };
}

// The public labels the store holds for this consumer's key.
//
// The key id and the issuer id are labels that travel in every request
// header, and a diagnostic must never cause a secret read:  the material is
// not asked for here.
async function resolveCredentialLabels() {
  const folder = ASC_SECRET_FOLDER;
  const account = ASC_SECRET_ACCOUNT;
  const reader = {
    keyId: scopedRead("ASC_KEY_ID", folder, account) || scopedRead("APPLE_API_KEY_ID", folder, account),
    issuerId: scopedRead("ASC_ISSUER_ID", folder, account) || scopedRead("APPLE_API_ISSUER_ID", folder, account),
  };
  // THE TWO LABELS ARE ONE PAIR.  A key id from one folder and an issuer id
  // from another is a pair that was never issued, so the pair is taken whole
  // from one source:  the reader's pair when it answered with both, and
  // otherwise the token's complete pair, which replaces the reader's partial
  // one instead of filling it.  A label that is only whitespace is not a
  // label, and it does not keep the token's pair from being used.
  const readerIsWhole = Boolean(
    String(reader.keyId || "").trim() && String(reader.issuerId || "").trim()
  );
  const stored = readerIsWhole ? null : await storeRead(ASC_LABEL_GROUPS);
  return labelPair(reader, stored);
}

// The store read for a host that binds a service token.
//
// One call reads every name this consumer may need, and the values stay in
// this process:  the environment holds the token, which is a reader and
// never a copy of the credential.
//
// A folder this token may not read is not an error here:  the read moves on
// to the next folder, and the reason never names a value.  A folder that
// answers with none of the parts is not the folder that holds them, so the
// read moves on as well.
//
// THE PARTS OF ONE CREDENTIAL BELONG TOGETHER.  A key id from one folder and
// the material from another is a triple that fails authentication as the
// wrong key, so the answer is the FIRST folder that holds a complete set,
// and the folder that answered travels with the values so the caller can
// name the grant that read them.
//
// The fetch is injectable so a test can drive the folder walk without a
// network, and the defaults are the host's own binding.
export async function readStoreSecrets(groups, {
  fetchImpl = fetch,
  siteUrl = ASC_STORE_SITE_URL,
  token = ASC_STORE_TOKEN,
  projectId = ASC_STORE_PROJECT_ID,
  environment = ASC_STORE_ENVIRONMENT,
  paths = ASC_STORE_PATHS,
} = {}) {
  const empty = { values: new Map(), folder: null };
  if (!token || !projectId) return empty;
  const names = groups.flat();
  for (const secretPath of paths) {
    let values;
    try {
      values = await listSecretsRaw({
        siteUrl,
        token,
        projectId,
        environment,
        secretPath,
        names,
        fetchImpl,
      });
    } catch {
      // This folder is not one the token may read, or the store did not
      // answer.  The next folder is tried, and nothing is printed.
      continue;
    }
    const complete = groups.every((group) => group.some((name) => values.has(name)));
    if (!complete) continue;
    const chosen = new Map();
    for (const group of groups) {
      for (const name of group) {
        if (values.has(name)) {
          chosen.set(name, values.get(name));
          break;
        }
      }
    }
    return { values: chosen, folder: secretPath };
  }
  return empty;
}

async function storeRead(groups) {
  return readStoreSecrets(groups);
}

function base64url(input) {
  return Buffer.from(input).toString("base64").replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
}

// ---------------------------------------------------------------------------
// CREDENTIAL RESOLUTION
// ---------------------------------------------------------------------------
// WHY THERE ARE SEVERAL SOURCES (fixed 2026-10-02):
// .github/workflows/ios-ship.yml runs on a GitHub-hosted macos-latest runner,
// which has no Infisical machine identity or scoped reader.  The credential reaches that
// runner as THREE ENVIRONMENT VARIABLES -- APPLE_API_KEY_ID,
// APPLE_API_ISSUER_ID and APPLE_API_KEY_P8_BASE64 -- exported into $GITHUB_ENV
// by .github/actions/infisical-secrets.  Reading only the file meant the key
// material could be present and correct while the client still refused to
// authenticate, and because asc_latest_seq() in ship-testflight.sh discarded
// this script's stderr, the resulting rc=2 was undiagnosable from the run log.
//
// APPLE_API_KEY_P8_BASE64 is base64, so it is decoded into a 0600 file inside a
// 0700 temp directory and unlinked on exit.  Values are never printed; only the
// source and the key-id LENGTH are logged.
// Accepts either a raw PEM (some callers store the .p8 body verbatim) or the
// base64 encoding GitHub Actions + Infisical use. Returns null when the input
// cannot be turned into a PEM, so the caller can fail with a real reason.
function decodeP8(b64) {
  const cleaned = String(b64 || "").trim();
  if (!cleaned) return null;
  if (cleaned.includes("-----BEGIN ")) return cleaned.endsWith("\n") ? cleaned : `${cleaned}\n`;
  let pem;
  try {
    pem = Buffer.from(cleaned, "base64").toString("utf8");
  } catch {
    return null;
  }
  return pem.includes("-----BEGIN ") ? pem : null;
}

// Why a source could not be used.  A failed lookup is never swallowed:  it is
// recorded here with the reason, and the notes are printed on every path, so
// a broken secret read is diagnosable instead of reporting a bare "no
// credential found".
const RESOLUTION_NOTES = [];

// Returns { keyId, issuerId, privateKeyPem, source } or { error: null }.
//
// The store is the only source.  The account is this consumer's own
// read-only service token, and a grant covers exactly one folder, so the
// folder and the account are named here rather than guessed at runtime.
//
// The names the store may hold for the one key:  ASC_KEY_ID and
// ASC_KEY_P8, with the APPLE_API_* names as the alternates the release
// tooling stores.  The material is a PEM or the base64 of one;  both are
// parsed before they are accepted, because a truncated key, an armored
// block and a mangled export all carry the envelope and still fail to
// parse, and an unparsable key that reaches the signer comes back as a raw
// stack trace instead of a credential error.  normalizePrivateKey lives in
// asc-key.mjs, which the shell layer uses as well, so both sides accept
// exactly the same keys.
//
// Nothing else is a source:  not the environment (owner ruling, November
// 22, 2026), and not a path on disk (AFC-459, Kody rule 42 on the CodeCaps
// PR #271 review).
async function resolveCredential() {
  const folder = ASC_SECRET_FOLDER;
  const account = ASC_SECRET_ACCOUNT;
  const reader = {
    keyId: scopedRead("ASC_KEY_ID", folder, account) || scopedRead("APPLE_API_KEY_ID", folder, account),
    issuerId: scopedRead("ASC_ISSUER_ID", folder, account) || scopedRead("APPLE_API_ISSUER_ID", folder, account),
    material: scopedRead("ASC_KEY_P8", folder, account)
      || scopedRead("APPLE_API_KEY_P8", folder, account)
      || scopedRead("APPLE_API_KEY_P8_BASE64", folder, account),
  };
  // A host with no scoped reader reaches the store through its own service
  // token instead.  Both are the same store and the same names;  neither
  // puts a copy of the credential in the environment.
  //
  // THE CREDENTIAL IS WHOLE.  A reader that answered with only some of the
  // parts is not a credential, and the token's answer is a complete set from
  // one folder, so the token's answer REPLACES the reader's partial one
  // instead of filling it:  a key id from one folder and the material from
  // another is a triple that fails authentication as the wrong key.
  const readerIsWhole = Boolean(
    String(reader.keyId || "").trim()
    && String(reader.issuerId || "").trim()
    && String(reader.material || "").trim()
  );
  const stored = readerIsWhole ? null : await storeRead(ASC_STORE_GROUPS);
  const parts = credentialParts(reader, stored);
  const keyId = parts.keyId;
  const issuerId = parts.issuerId;
  const material = parts.material;
  const source = readerIsWhole
    ? credentialSource(folder, "reader")
    : (stored && stored.folder ? credentialSource(stored.folder, "token") : credentialSource(folder, "reader"));
  if (!keyId) RESOLUTION_NOTES.push(`no key id in ${folder} for account ${account}`);
  if (!issuerId) RESOLUTION_NOTES.push(`no issuer id in ${folder} for account ${account}`);
  if (!material) RESOLUTION_NOTES.push(`no key material in ${folder} for account ${account}`);
  if (!keyId || !issuerId || !material) return { reason: "missing" };
  const trimmedKeyId = keyId.trim();
  if (!isKeyId(trimmedKeyId)) {
    RESOLUTION_NOTES.push(`the key id in ${folder} is not a key id`);
    return { reason: "credential" };
  }
  const pem = normalizePrivateKey(decodeP8(material));
  if (!pem) {
    RESOLUTION_NOTES.push(`the key material in ${folder} is not a PEM private key`);
    return { reason: "credential" };
  }
  return {
    keyId: trimmedKeyId,
    issuerId: issuerId.trim(),
    privateKeyPem: pem,
    source
  };
}

function signJwt({ keyId, issuerId, privateKeyPem }) {
  const now = Math.floor(Date.now() / 1000);
  const header = { alg: "ES256", kid: keyId, typ: "JWT" };
  const payload = { iss: issuerId, iat: now, exp: now + 1190, aud: "appstoreconnect-v1" };
  const signingInput = `${base64url(JSON.stringify(header))}.${base64url(JSON.stringify(payload))}`;
  const signer = createSign("SHA256");
  signer.update(signingInput);
  signer.end();
  // ASC requires the JOSE (r||s) signature encoding, not DER.
  const signature = signer.sign({ key: privateKeyPem, dsaEncoding: "ieee-p1363" });
  const encodedSig = signature.toString("base64").replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
  return `${signingInput}.${encodedSig}`;
}

// ---------------------------------------------------------------------------
// TestFlight "What to Test" (betaBuildLocalizations.whatsNew)
// ---------------------------------------------------------------------------
// Every build of every fleet app shipped with this EMPTY (24 builds checked
// 2026-08-13; `GET /v1/builds/<id>/betaBuildLocalizations` returns `data: []`,
// i.e. the en-US row is ABSENT, not blank -- so this must CREATE, not only
// PATCH). /Users/jay/apps/FLEET-PROTOCOL.md "App Versioning & TestFlight Build
// Policy" defines a mandatory template that nothing implemented.
//
// PUBLISHING SAFETY. This is the only step in the ship pipeline that writes
// owner-facing copy every TestFlight tester reads, generated from commit
// subjects nobody reviewed. So it is OPT-IN:
//   IOS_TF_RELEASE_NOTES=1      upload the rendered notes to App Store Connect
//   IOS_TF_RELEASE_NOTES=0      disabled entirely (render nothing)
//   unset / anything else       DRY RENDER: print the exact body, write nothing
// The default is the dry render, so the owner can read the real output of real
// ships before a single character reaches a tester. Flipping it to 1 is the
// owner's call, not an agent's.
//
// A hard deny-list assertion runs on the FULLY RENDERED body: if any internal
// agent name survives, the upload is skipped entirely rather than publishing a
// violation (FLEET-PROTOCOL forbids agent names in release notes). Offending
// bullets are dropped whole -- never word-deleted in place, which yields
// mangled copy like "Fix:  lane".
const AGENT_NAMES = "grok|claude|monet|codex|antigravity|cursor|kimi|fable|gemini|deepseek|opus|sonnet|haiku";
// Bracketed agent markers, stripped ANYWHERE in the subject -- not only at
// position 0. The fleet's actual convention puts the tag at the END, e.g.
// "fix(ios): set App Category to Finance (#1030) [AG] (#1264)". Measured
// 2026-08-13: Congress.Trade has 48 subjects carrying a NON-leading [AG] and
// ZERO leading ones (Socratic.Trade: 2 and 2). An earlier version of this file
// stripped only /^\[[A-Za-z]+\]/ and left "AG" out of the deny-list below on
// the stated assumption that the strip covered it. It did not: every one of
// those 48 subjects would have published "[AG]" straight to TestFlight, which
// FLEET-PROTOCOL's STRICT no-agent-names rule names explicitly.
const AGENT_MARKER = new RegExp(`\\[\\s*(?:ag|${AGENT_NAMES})\\s*\\]`, "gi");
// Bare "AG" stays OUT of the word-boundary deny-list -- as a naked token it
// fires on ordinary English and on tickers. The bracketed form is unambiguous,
// so the final rendered-body assertion tests for that form specifically.
const AGENT_NAME_DENY = new RegExp(`(?:\\b(?:${AGENT_NAMES})\\b|\\[\\s*ag\\s*\\])`, "i");

export function centralTimestamp(now = new Date()) {
  // TestFlight "Released:" line: owner's clock in America/Chicago, 12-hour
  // spaced uppercase AM/PM, zone never named (current owner rule).
  const d = new Intl.DateTimeFormat("en-US", {
    timeZone: "America/Chicago",
    weekday: "short", month: "short", day: "numeric", year: "numeric"
  }).format(now);
  let t = new Intl.DateTimeFormat("en-US", {
    timeZone: "America/Chicago",
    hour: "numeric", minute: "2-digit", hour12: true
  }).format(now);
  t = t.replace(/[\t \u00A0\u202F]*(AM|PM)[\t \u00A0\u202F]*$/i, (_, ap) => ` ${ap.toUpperCase()}`);
  return `${d} at ${t}`;
}

function gitSubjects(repoRoot, prevSha) {
  // Returns { subjects, note }. Never throws: notes must not fail a ship.
  const run = (args) => execFileSync("git", ["-C", repoRoot, ...args], {
    encoding: "utf8", stdio: ["ignore", "pipe", "pipe"], timeout: 30000
  }).trim();
  try {
    if (prevSha) {
      let reachable = true;
      try { run(["merge-base", "--is-ancestor", prevSha, "HEAD"]); }
      catch { reachable = false; }
      if (!reachable) {
        // Shallow clone, force-push, or a squash-merge orphan. One deepen attempt.
        try { run(["fetch", "--deepen=200"]); } catch { /* offline is fine */ }
        try { run(["merge-base", "--is-ancestor", prevSha, "HEAD"]); reachable = true; }
        catch { reachable = false; }
      }
      if (reachable) {
        const out = run(["log", "--no-merges", "--format=%s", `${prevSha}..HEAD`]);
        return { subjects: out ? out.split("\n") : [], note: "" };
      }
      return {
        subjects: [run(["log", "-1", "--format=%s"])],
        note: `previous ship sha ${prevSha.slice(0, 10)} unreachable from HEAD; using HEAD subject only`
      };
    }
    return { subjects: [run(["log", "-1", "--format=%s"])], note: "no previous ship recorded; using HEAD subject only" };
  } catch (err) {
    return { subjects: [], note: `git unavailable (${err && err.message ? err.message.split("\n")[0] : err})` };
  }
}

function buildReleaseNotes({ marketing, displayName, title, subjects, iosPathPrefix, repoRoot, prevSha }) {
  // PR numbers are harvested only from bullets that SURVIVE filtering, so the
  // header line and the body describe the same set of changes.
  const prByBullet = new Map();
  const bullets = [];
  const seen = new Set();

  for (const raw of subjects) {
    let s = String(raw || "").trim();
    if (!s) continue;
    // 1. structured agent markers first, so a bracketed tag never survives as
    //    prose. AGENT_MARKER is global and unanchored because the fleet writes
    //    the tag at the END far more often than at the start.
    s = s.replace(AGENT_MARKER, " ")
         .replace(/^\[[A-Za-z]+\]\s*/, "")
         .replace(/\bAgent:\s*\S+\b/gi, "")
         .replace(/\bCo-Authored-By:.*$/gi, "");
    // 2. conventional-commit prefix
    s = s.replace(/^(feat|fix|chore|docs|refactor|perf|test|build|ci|style|revert)(\([^)]*\))?!?:\s*/i, "");
    // 3. harvest + strip the trailing PR ref; the numbers go in the header line
    const pr = s.match(/\s*\(#(\d+)\)\s*$/);
    let prNum = "";
    if (pr) {
      prNum = pr[1];
      s = s.replace(/\s*\(#\d+\)\s*$/, "");
    }
    s = s.replace(/\s+/g, " ").trim();
    if (!s) continue;
    // 4. noise
    if (/^(merge|bump|wip|revert)\b/i.test(s)) continue;
    if (s.length < 12) continue;
    // 5. agent names -> drop the whole bullet
    if (AGENT_NAME_DENY.test(s)) continue;
    s = s.charAt(0).toUpperCase() + s.slice(1);
    const key = s.toLowerCase();
    if (seen.has(key)) continue;
    seen.add(key);
    if (prNum) prByBullet.set(s, prNum);
    bullets.push(s);
  }

  let kept = bullets;
  if (bullets.length > 10) {
    // Over the cap: prefer commits that touched this app's iOS tree, then backfill.
    let iosFirst = [];
    if (iosPathPrefix && repoRoot && prevSha) {
      try {
        const touched = execFileSync("git", [
          "-C", repoRoot, "log", "--no-merges", "--format=%s", `${prevSha}..HEAD`, "--", iosPathPrefix
        ], { encoding: "utf8", stdio: ["ignore", "pipe", "pipe"], timeout: 30000 })
          .trim().toLowerCase();
        iosFirst = bullets.filter((b) => touched.includes(b.slice(0, 20).toLowerCase()));
      } catch { /* tie-break only */ }
    }
    kept = [...iosFirst, ...bullets.filter((b) => !iosFirst.includes(b))].slice(0, 10);
  }
  if (kept.length === 0) kept = ["Maintenance and reliability updates"];

  const LIMIT = 4000;
  const heading = `[${marketing || "unversioned"}] ${title || `${displayName || "App"} Update`}`;

  const render = (keptBullets) => {
    const prNumbers = [];
    for (const b of keptBullets) {
      const n = prByBullet.get(b);
      if (n && !prNumbers.includes(n)) prNumbers.push(n);
    }
    let released = `Released: ${centralTimestamp()}`;
    if (prNumbers.length === 1) released += ` · PR #${prNumbers[0]}`;
    else if (prNumbers.length > 1 && prNumbers.length <= 5) {
      released += ` · PRs ${prNumbers.map((n) => `#${n}`).join(", ")}`;
    } else if (prNumbers.length > 5) {
      released += ` · PRs ${prNumbers.slice(0, 5).map((n) => `#${n}`).join(", ")} +${prNumbers.length - 5} more`;
    }
    return `${heading}\n${released}\n\nWhat's New:\n`;
  };

  const header = render(kept);
  const lines = [];
  let used = header.length;
  for (const b of kept) {
    const line = `- ${b}`;
    if (used + line.length + 1 > LIMIT) break;   // truncate at a bullet boundary
    lines.push(line);
    used += line.length + 1;
  }
  if (lines.length === 0) lines.push("- Maintenance and reliability updates");
  return `${header}${lines.join("\n")}`;
}

// ---------------------------------------------------------------------------
// TestFlight tester groups (shared by ensure-standing-testers and ensure-tf-ready)
// ---------------------------------------------------------------------------
// WHY THIS EXISTS (found 2026-10-09, GH #1018): moving a fleet iOS app to a new
// bundle ID means a NEW App Store Connect app record, and a new record starts
// with no TestFlight groups at all.  The ship uploaded 14 VALID builds to
// app.botfleet.ios and every run was green, while the owner saw nothing: the
// legacy record had an internal group ("BotFleet Testers", all builds) and the
// new one had none, so no internal tester existed, and the external group's
// testers were never invited because no build had cleared Beta App Review.
// Internal testers are App Store Connect users; they need no review and get
// every build the moment it finishes processing, so the internal group is the
// path that must always exist.
//
// These helpers take the caller's `api(method, path, jsonBody)` so a test can
// drive them with a fake and so main() keeps one authenticated client.
export const INTERNAL_GROUP_NAME = "Internal Testers";

// A resource row is { id: <string>, attributes: <object>, ... }.  This client is
// dependency-free on purpose (the hosted ios-ship workflow runs it with plain
// `node` before any `pnpm install`, so `import "zod"` fails with
// ERR_MODULE_NOT_FOUND and breaks every ship; a test pins that), so the shape is
// checked by hand.  `String(x) === x` is true only for a string primitive, and the
// toString tag is "[object Object]" only for a plain object, so a malformed row is
// dropped here instead of crashing a caller that reads row.id or row.attributes.
const isAscRow = (row) =>
  Boolean(row) && String(row.id) === row.id && Object.prototype.toString.call(row.attributes) === "[object Object]";

const ascRows = (res) => (res && res.ok && Array.isArray(res.parsed?.data) ? res.parsed.data.filter(isAscRow) : []);

const ASC_ORIGIN = "https://api.appstoreconnect.apple.com/";
const ASC_MAX_PAGES = 50;

// Every row of a collection, following links.next.  Never returns a partial list
// as if it were whole: a failed page, a next link that leaves App Store Connect
// (the bearer token must not follow it), or more than ASC_MAX_PAGES pages all
// answer { ok: false }, and callers treat that as "unreadable".
export async function ascAllRows({ api, url, strict = false }) {
  const rows = [];
  let next = url;
  for (let page = 0; page < ASC_MAX_PAGES && next; page++) {
    const res = await api("GET", next);
    if (!res.ok) return { ok: false, error: ascErrorText(res), rows: [] };
    if (strict && (!Array.isArray(res.parsed?.data) || !res.parsed.data.every(isAscRow))) {
      return { ok: false, error: "unreadable App Store Connect list", rows: [] };
    }
    rows.push(...ascRows(res));
    next = res.parsed?.links?.next || "";
    if (next && !next.startsWith(ASC_ORIGIN) && !next.startsWith("/")) {
      return { ok: false, error: "next link leaves App Store Connect", rows: [] };
    }
  }
  if (next) return { ok: false, error: `more than ${ASC_MAX_PAGES} pages`, rows: [] };
  return { ok: true, rows };
}

export function ascErrorText(res) {
  const e = (res?.parsed?.errors || [])[0] || {};
  return `HTTP ${res?.status} ${e.code || ""} ${e.detail || e.title || ""}`.trim();
}

// One authenticated client for importers (fleet-tf-audit.mjs).  It resolves the
// credential and signs the JWT exactly as main() does, then hands back the
// same api(method, path, jsonBody) shape the helpers above take.  Nothing here
// changes the CLI:  main() keeps its own client.  Key material and the token
// stay inside the closure and are never returned or printed.
export async function createAscApi({ fetchImpl = fetch } = {}) {
  const cred = await resolveCredential();
  if (!cred.privateKeyPem) {
    const notes = RESOLUTION_NOTES.length ? ` Skipped: ${RESOLUTION_NOTES.join("; ")}.` : "";
    return { ok: false, error: `no App Store Connect credential found.${notes}` };
  }
  let token;
  try {
    token = signJwt({ keyId: cred.keyId, issuerId: cred.issuerId, privateKeyPem: cred.privateKeyPem });
  } catch {
    return { ok: false, error: "could not sign the App Store Connect token with the resolved credential" };
  }
  async function api(methodName, apiPath, jsonBody) {
    const url = apiPath.startsWith("http") ? apiPath : `https://api.appstoreconnect.apple.com${apiPath}`;
    const res = await fetchImpl(url, {
      method: methodName,
      headers: {
        Authorization: `Bearer ${token}`,
        "Content-Type": "application/json"
      },
      body: jsonBody ? jsonBody : undefined
    });
    const text = await res.text();
    let parsed;
    try { parsed = JSON.parse(text); } catch { parsed = { raw: text }; }
    return { status: res.status, ok: res.ok, parsed, text };
  }
  return { ok: true, api, source: cred.source };
}

export function maskEmail(email) {
  const [user, domain] = String(email).split("@");
  return `${String(user).slice(0, 1)}***@${domain}`;
}

// Put one email into one beta group.  Returns { ok, existing, res }.
//
// Tester records are PER APP on Apple's side: filter[email] on its own returns
// every record that email has across the team's apps, and adding another app's
// record to this app's group answers 409 STATE_ERROR "Tester(s) cannot be
// assigned" (seen live on 2026-10-09 for the owner's own address).  So:
//   - createFirst (standing-tester paths, internal and external): POST /v1/betaTesters with the group
//     relationship.  For an existing address on THIS app Apple answers with that
//     app's own record, and for an App Store Connect user it makes an internal
//     tester.  Falls back to the lookup below if the create is refused.
//   - lookup: prefer a record already tied to this app (filter[apps]), then any
//     record with the address, then create.  filter[email] is an exact match, so
//     a tester stored with different letter case is missed and the create
//     answers 409; the case-insensitive search over the app's testers recovers it.
export async function addTesterToGroup({ api, appId, groupId, email, createFirst = false }) {
  const wanted = String(email).toLowerCase();
  const create = () => api("POST", "/v1/betaTesters", JSON.stringify({
    data: {
      type: "betaTesters",
      attributes: { email },
      relationships: { betaGroups: { data: [{ type: "betaGroups", id: groupId }] } }
    }
  }));
  if (createFirst) {
    const made = await create();
    if (made.ok) return { ok: true, existing: false, res: made };
  }
  const sameEmail = (t) => String(t.attributes?.email || "").toLowerCase() === wanted;
  let existing = ascRows(await api("GET", `/v1/betaTesters?filter[email]=${encodeURIComponent(email)}&filter[apps]=${appId}&limit=5`)).find(sameEmail);
  if (!existing) {
    existing = ascRows(await api("GET", `/v1/betaTesters?filter[email]=${encodeURIComponent(email)}&limit=5`)).find(sameEmail);
  }
  const addExisting = (tester) => api("POST", `/v1/betaGroups/${groupId}/relationships/betaTesters`,
    JSON.stringify({ data: [{ type: "betaTesters", id: tester.id }] }));
  const recoverFromCrossApp = async () => {
    const appTesters = await ascAllRows({ api, url: `/v1/betaTesters?filter[apps]=${appId}&limit=200&fields[betaTesters]=email` });
    const appScoped = appTesters.rows.find(sameEmail);
    if (!appScoped) return null;
    existing = appScoped;
    return addExisting(appScoped);
  };
  let res;
  if (existing) {
    res = await addExisting(existing);
    if (res.status === 409) {
      // The record we found is for another app; Apple refused to assign it.
      // Try the app-scoped lookup before giving up.
      const recovered = await recoverFromCrossApp();
      if (recovered) res = recovered;
    }
  } else {
    res = await create();
    if (res.status === 409) {
      const recovered = await recoverFromCrossApp();
      if (recovered) res = recovered;
    }
  }
  return { ok: Boolean(res.ok || res.status === 204), existing: Boolean(existing), res };
}

// How many testers can install every build of the app without Beta App Review:
// the members of internal groups that have access to all builds.  Never throws;
// { ok:false } means the count could not be read, which is not the same as zero.
export async function countInternalTesters({ api, appId }) {
  const groupsRes = await api("GET", `/v1/apps/${appId}/betaGroups?limit=200&fields[betaGroups]=name,isInternalGroup,hasAccessToAllBuilds`);
  if (!groupsRes.ok) return { ok: false, error: ascErrorText(groupsRes), groups: 0, testers: 0 };
  const groups = ascRows(groupsRes).filter(
    (g) => g.attributes?.isInternalGroup === true && g.attributes?.hasAccessToAllBuilds === true
  );
  // One Set across ALL groups: a tester in two all-builds groups is one person.
  const seen = new Set();
  for (const g of groups) {
    const members = await ascAllRows({ api, url: `/v1/betaGroups/${g.id}/betaTesters?limit=200&fields[betaTesters]=email` });
    if (!members.ok) return { ok: false, error: members.error, groups: groups.length, testers: seen.size };
    for (const t of members.rows) seen.add(String(t.attributes?.email || "").toLowerCase());
  }
  return { ok: true, groups: groups.length, testers: seen.size };
}

// Delete the app's internal beta groups.  Owner directive 2026-10-18 ("delete
// internal group if that isn't problem to do"), made automatic 2026-10-19:
// covered apps carry no internal testing groups.  Deleting a beta group only
// ends its access to the builds; it never deletes the testers from TestFlight.
// Returns { deleted, failed }; a failed delete is a warning, never a throw.
export async function deleteInternalGroups({ api, appId, log, warn }) {
  if (!DELETE_INTERNAL_GROUPS_APP_IDS.has(String(appId))) {
    log(`internal-group cleanup skipped: app ${appId} is not in the owner's external-only set`);
    return { deleted: 0, failed: 0 };
  }
  const groupsRes = await ascAllRows({ api, url: `/v1/apps/${appId}/betaGroups?limit=200&fields[betaGroups]=name,isInternalGroup` });
  if (!groupsRes.ok) {
    warn(`could not list groups for internal-group cleanup (${groupsRes.error})`);
    return { deleted: 0, failed: 1 };
  }
  const internal = groupsRes.rows.filter((g) => g.attributes?.isInternalGroup === true);
  let deleted = 0;
  let failed = 0;
  for (const g of internal) {
    const del = await api("DELETE", `/v1/betaGroups/${g.id}`);
    if (del.ok || del.status === 204 || del.status === 404) {
      deleted += 1;
      log(`deleted internal group "${g.attributes?.name}" id=${g.id} (owner directive 2026-10-18/19: external testing only)`);
    } else {
      failed += 1;
      warn(`could not delete internal group "${g.attributes?.name}" id=${g.id} (${ascErrorText(del)})`);
    }
  }
  return { deleted, failed };
}

// Internal groups are deleted only for the apps the owner moved to public
// external testing (2026-10-18/19 directive).  Exception apps keep theirs:
// Congress.Trade is watch-only, Socratic Trade stays internal-only, and
// CodeCaps Mac's internal groups are untouched.  Any other appId is left
// completely alone - deleting a group ends its build access irreversibly.
const DELETE_INTERNAL_GROUPS_APP_IDS = new Set([
  "6817951255", // Clutch.Codes
  "6820175685", // BotFleet
  "6816633156", // Hog Hunter
  "6814623846", // CodeCaps
  "6804249232", // DealDex
  "6804247582", // ContactLogo
  "6804248235", // ContactLogo Mac
  "6818901017", // FleetLink
  "6820885210", // UM Local
  "6820881005", // UM Client
]);

// Prove reachability for the exact build, not merely the app. Read the
// group's builds because ASC can deny the reverse build->groups relation.
export async function externalInstallability({ api, appId, buildId }) {
  const unreadable = (error) => ({ ok: false, installable: false, error });
  try {
    const groups = await ascAllRows({ api, strict: true, url: `/v1/apps/${appId}/betaGroups?limit=200&fields[betaGroups]=name,isInternalGroup,publicLinkEnabled` });
    if (!groups.ok) return unreadable(groups.error);
    let firstError;
    for (const group of groups.rows) {
      if (group.attributes?.isInternalGroup === true) continue;
      if (group.attributes?.isInternalGroup !== false || group.type !== "betaGroups" || !group.id) {
        firstError ||= "external group identity or classification unreadable";
        continue;
      }
      try {
        const builds = await ascAllRows({ api, strict: true, url: `/v1/betaGroups/${group.id}/builds?limit=200&fields[builds]=version` });
        if (!builds.ok) {
          firstError ||= builds.error;
          continue;
        }
        if (!builds.rows.some((build) => build.type === "builds" && build.id === buildId)) continue;
        if (group.attributes?.publicLinkEnabled === true) {
          return { ok: true, installable: true, groupId: group.id, detail: "exact build assigned to external group with enabled public link" };
        }
        const testers = await api("GET", `/v1/betaGroups/${group.id}/betaTesters?limit=1`);
        if (!testers.ok || !Array.isArray(testers.parsed?.data) || !testers.parsed.data.every(isAscRow)) {
          firstError ||= testers.ok ? "tester roster unreadable" : ascErrorText(testers);
          continue;
        }
        if (ascRows(testers).some((row) => row.type === "betaTesters")) {
          return { ok: true, installable: true, groupId: group.id, detail: "exact build assigned to external group with testers" };
        }
      } catch (error) {
        firstError ||= String(error?.message || error);
      }
    }
    return firstError ? unreadable(firstError) : {
      ok: true, installable: false, detail: "no reachable external group contains this build"
    };
  } catch (error) {
    return unreadable(String(error?.message || error));
  }
}

// Validate that the included approval belongs to the same primary build.
export function readExactBuildBetaDetail(response, buildId) {
  if (!response?.ok) return { error: "exact build read failed" };
  const primary = response.parsed?.data;
  if (primary?.type !== "builds" || primary.id !== buildId || !isAscRow(primary)) {
    return { error: "exact build identity could not be verified" };
  }
  const attrs = primary.attributes;
  if (attrs.expired === true || ["FAILED", "INVALID"].includes(attrs.processingState)) {
    return { attrs, detail: {}, invalid: true };
  }
  if (attrs.processingState === "PROCESSING") return { processing: true };
  const link = primary.relationships?.buildBetaDetail?.data;
  const included = response.parsed?.included;
  if (link?.type !== "buildBetaDetails" || String(link.id) !== link.id || !link.id || !Array.isArray(included)) {
    return { error: "exact build beta detail relationship was not verified" };
  }
  const matches = included.filter((row) => row?.type === link.type && row.id === link.id);
  if (matches.length !== 1 || !isAscRow(matches[0])) {
    return { error: "exact build beta detail was missing or ambiguous" };
  }
  return { attrs, detail: matches[0].attributes };
}

export async function exactExternalReadiness({ api, appId, buildId, attrs, externalState }) {
  if (attrs?.expired === true || ["FAILED", "INVALID"].includes(attrs?.processingState)) {
    return { rc: 8, reason: "exact build is expired or not valid" };
  }
  if (!externalState || !attrs?.processingState || (attrs.expired !== false && attrs.expired !== true)) {
    return { rc: 6, reason: "build validity or external approval unreadable" };
  }
  if (attrs.processingState !== "VALID" || attrs.expired) {
    return { rc: 8, reason: "exact build is expired or not valid" };
  }
  if (["WAITING_FOR_BETA_REVIEW", "IN_BETA_REVIEW"].includes(externalState)) {
    return { rc: 7, reason: "external Beta App Review pending" };
  }
  if (externalState !== "IN_BETA_TESTING") {
    return { rc: 8, reason: "exact build is not approved for external testing" };
  }
  const reach = await externalInstallability({ api, appId, buildId });
  if (!reach.ok) return { rc: 6, reason: reach.error };
  return { rc: reach.installable ? 0 : 5, reason: reach.detail, groupId: reach.groupId };
}

// Make sure the app has an internal group with access to all builds, and that
// every standing email that is an App Store Connect user is in it.  Idempotent,
// ADD-ONLY (never removes a tester or a group), prints emails masked.  An
// existing all-builds internal group is reused whatever its name.  Emails that
// are not ASC users stay external-only: Apple refuses them in an internal group.
// Returns { groupId, created, added, alreadyIn, external, testers, warnings }.
export async function ensureInternalTesterGroup({ api, appId, emails, log, warn }) {
  const out = { groupId: null, created: false, added: 0, alreadyIn: 0, external: 0, testers: 0, warnings: 0 };
  const fail = (msg) => { out.warnings += 1; warn(msg); return out; };

  const groupsRes = await api("GET", `/v1/apps/${appId}/betaGroups?limit=200&fields[betaGroups]=name,isInternalGroup,hasAccessToAllBuilds`);
  if (!groupsRes.ok) return fail(`internal group list failed (${ascErrorText(groupsRes)})`);
  let group = ascRows(groupsRes).find(
    (g) => g.attributes?.isInternalGroup === true && g.attributes?.hasAccessToAllBuilds === true
  );
  if (group) {
    log(`reusing internal group "${group.attributes?.name}" id=${group.id}`);
  } else {
    const created = await api("POST", "/v1/betaGroups", JSON.stringify({
      data: {
        type: "betaGroups",
        attributes: { name: INTERNAL_GROUP_NAME, isInternalGroup: true, hasAccessToAllBuilds: true, feedbackEnabled: true },
        relationships: { app: { data: { type: "apps", id: appId } } }
      }
    }));
    if (!created.ok) {
      return fail(`could not create internal group "${INTERNAL_GROUP_NAME}" (${ascErrorText(created)}); create it by hand in App Store Connect > TestFlight > Internal Testing`);
    }
    group = created.parsed.data;
    out.created = true;
    log(`created internal group "${INTERNAL_GROUP_NAME}" id=${group.id} (all builds)`);
  }
  out.groupId = group.id;

  // Internal testers must be App Store Connect users.  Read the team's users to
  // know which standing emails qualify; when the list is unreadable, try them
  // all and let Apple answer.  Paginate so teams with >200 users are not silently
  // truncated (GH #1018: the internal group must hold every ASC standing email).
  // A failure on ANY page (or an oversized list) makes the list incomplete, so it
  // reads as unreadable (try every standing email), never as "everyone else is
  // not a user".
  const users = await ascAllRows({ api, url: "/v1/users?limit=200&fields[users]=username" });
  const usersReadable = users.ok;
  const ascUsers = new Set(users.rows.map((u) => String(u.attributes?.username || "").toLowerCase()));
  if (!usersReadable) log(`could not read App Store Connect users; trying every standing email`);

  const members = await ascAllRows({ api, url: `/v1/betaGroups/${group.id}/betaTesters?limit=200&fields[betaTesters]=email` });
  if (!members.ok) return fail(`could not list testers in internal group (${members.error}); not re-adding anyone`);
  const inGroup = new Set(members.rows.map((t) => String(t.attributes?.email || "").toLowerCase()));

  for (const email of emails) {
    const key = email.toLowerCase();
    if (inGroup.has(key)) {
      out.alreadyIn += 1;
      log(`${maskEmail(email)} already in internal group`);
      continue;
    }
    if (usersReadable && !ascUsers.has(key)) {
      out.external += 1;
      log(`${maskEmail(email)} is not an App Store Connect user; external group only`);
      continue;
    }
    const added = await addTesterToGroup({ api, appId, groupId: group.id, email, createFirst: true });
    if (added.ok) {
      out.added += 1;
      inGroup.add(key);
      log(`added ${maskEmail(email)} to internal group`);
    } else {
      fail(`could not add ${maskEmail(email)} to internal group (${ascErrorText(added.res)})`);
    }
  }
  out.testers = inGroup.size;
  if (out.testers === 0) {
    fail("the internal group has no tester: none of the standing emails is an App Store Connect user, so nobody can install builds without Beta App Review.  Add an App Store Connect user to ASC_STANDING_TESTERS or to TestFlight > Internal Testing by hand");
  }
  return out;
}

async function setWhatToTest({ api, buildId, appId, marketing }) {
  const mode = process.env.IOS_TF_RELEASE_NOTES;
  if (mode === "0") {
    console.error("release-notes: disabled (IOS_TF_RELEASE_NOTES=0)");
    return;
  }
  const repoRoot = process.env.IOS_TF_NOTES_REPO || "";
  const prevSha = process.env.IOS_TF_NOTES_PREV_SHA || "";
  const displayName = process.env.IOS_TF_NOTES_APP || "";
  const title = process.env.IOS_TF_RELEASE_TITLE || "";
  const iosPathPrefix = process.env.IOS_TF_NOTES_IOS_PREFIX || "";
  if (!repoRoot) {
    console.error("release-notes: IOS_TF_NOTES_REPO not set; skipping");
    return;
  }

  const { subjects, note } = gitSubjects(repoRoot, prevSha);
  if (note) console.error(`release-notes: ${note}`);
  const bodyText = buildReleaseNotes({
    marketing, displayName, title, subjects, iosPathPrefix, repoRoot, prevSha
  });

  console.error("release-notes: rendered body follows");
  for (const line of bodyText.split("\n")) console.error(`release-notes:   ${line}`);

  // Final assertion on the FULLY RENDERED body. Skip the upload rather than
  // publish a violation; never fail the ship over it.
  if (AGENT_NAME_DENY.test(bodyText)) {
    console.error("release-notes: ERROR - an internal agent name survived into the rendered body; NOT uploading");
    return;
  }

  if (mode !== "1") {
    console.error("release-notes: DRY RENDER only (set IOS_TF_RELEASE_NOTES=1 to publish this to TestFlight)");
    return;
  }

  const existing = await api("GET", `/v1/builds/${buildId}/betaBuildLocalizations`);
  if (!existing.ok) {
    console.error(`release-notes: could not read localizations (HTTP ${existing.status}); skipping`);
    return;
  }
  const enUs = (existing.parsed.data || []).find((x) => x.attributes?.locale === "en-US");
  if (enUs) {
    const res = await api("PATCH", `/v1/betaBuildLocalizations/${enUs.id}`, JSON.stringify({
      data: { type: "betaBuildLocalizations", id: enUs.id, attributes: { whatsNew: bodyText } }
    }));
    console.error(res.ok
      ? `release-notes: updated en-US What to Test (${bodyText.length} chars)`
      : `release-notes: PATCH failed HTTP ${res.status}`);
    return;
  }
  // No row exists yet -- CREATE it. This POST shape was NOT verified against a
  // live write (no ASC write was performed while implementing this); treat the
  // first real run as the verification, and read the printed HTTP status.
  let res = await api("POST", "/v1/betaBuildLocalizations", JSON.stringify({
    data: {
      type: "betaBuildLocalizations",
      attributes: { locale: "en-US", whatsNew: bodyText },
      relationships: { build: { data: { type: "builds", id: buildId } } }
    }
  }));
  if (!res.ok && appId) {
    // Some apps are not localized to en-US; fall back to a locale the app has.
    const locales = await api("GET", `/v1/apps/${appId}/betaAppLocalizations`);
    const alt = (locales.parsed?.data || [])[0]?.attributes?.locale;
    if (alt && alt !== "en-US") {
      console.error(`release-notes: en-US rejected (HTTP ${res.status}); retrying with ${alt}`);
      res = await api("POST", "/v1/betaBuildLocalizations", JSON.stringify({
        data: {
          type: "betaBuildLocalizations",
          attributes: { locale: alt, whatsNew: bodyText },
          relationships: { build: { data: { type: "builds", id: buildId } } }
        }
      }));
    }
  }
  console.error(res.ok
    ? `release-notes: created What to Test (${bodyText.length} chars)`
    : `release-notes: POST failed HTTP ${res.status}`);
}

/**
 * The arguments of a shared release build plan.
 *
 * Parsed and validated on its own, before any credential is resolved, so a
 * usage mistake is answered as a usage mistake.  A caller that misspells
 * --platform must not be told it has no App Store Connect credential: that
 * sends the operator to the wrong place, and the plan is a release step.
 *
 * Throws with the message to print; the caller turns that into exit 2.
 */
export function parseSharedPlanArgs(command, restArgs) {
  const usage = `Usage: node asc-api.mjs ${command} <bundleId> [pairedBundleId] [floor...] --merge-stamp <S> [--platform ios|macos]`;
  const bundleId = restArgs[0] || "";
  if (!bundleId || bundleId.startsWith("--")) {
    throw new Error(usage);
  }
  // A pure-integer arg is a floor, not a bundle id (bundle ids are never
  // bare integers), so a caller with no paired app passes only floors.
  // --merge-stamp S (or --merge-stamp=S) carries the merge stamp.
  let macBundleId = "";
  let platform = "";
  let platformFlagSeen = false;
  const floorArgs = [];
  let mergeStamp = "";
  const rest = restArgs.slice(1);
  for (let i = 0; i < rest.length; i++) {
    const arg = rest[i];
    if (arg === "--platform") {
      platformFlagSeen = true;
      platform = rest[i + 1] || "";
      i++;
    } else if (arg.startsWith("--platform=")) {
      platformFlagSeen = true;
      platform = arg.slice("--platform=".length);
    } else if (arg === "--merge-stamp") {
      mergeStamp = rest[i + 1] || "";
      i++;
    } else if (arg.startsWith("--merge-stamp=")) {
      mergeStamp = arg.slice("--merge-stamp=".length);
    } else if (arg.startsWith("--")) {
      throw new Error(usage);
    } else if (/^[0-9]+$/.test(arg)) {
      floorArgs.push(arg);
    } else if (!macBundleId) {
      macBundleId = arg;
    } else {
      throw new Error(usage);
    }
  }
  if (!/^[1-9][0-9]{11}$/.test(mergeStamp)) {
    throw new Error(`${command}: --merge-stamp must be a 12-digit YYYYMMDDHHMM string`);
  }
  if (platform && platform !== "ios" && platform !== "macos") {
    throw new Error(`${command}: --platform must be ios or macos (got "${platform}")`);
  }
  // A --platform with no value is a caller mistake, not a request for the
  // legacy plan.  Falling through would plan the legacy max + 1 build and
  // split the iOS and Mac builds of one commit by one, silently.
  if (platformFlagSeen && !platform) {
    throw new Error(`${command}: --platform requires a value (ios or macos)`);
  }
  // Floors stay strings: an 18-digit Sparkle floor is past Number's safe
  // range, and the planner compares them as BigInt.
  const extraFloors = [];
  for (const f of floorArgs) {
    if (!/^[0-9]+$/.test(f)) {
      throw new Error(`${command}: floor ${JSON.stringify(f)} is not a non-negative integer`);
    }
    extraFloors.push(f);
  }
  return { bundleId, macBundleId, platform, extraFloors, mergeStamp };
}

async function main() {
  const [method, path, body, arg4, arg5] = process.argv.slice(2);
  // The plan commands validate their arguments BEFORE any credential is
  // resolved.  A usage mistake must be answered as a usage mistake: telling
  // the operator that they have no credential when they misspelled a flag
  // sends them to the wrong place, and the plan is a release step.
  if (method === "plan-release-build" || method === "next-shared-build") {
    try {
      parseSharedPlanArgs(method, process.argv.slice(3));
    } catch (error) {
      console.error(error.message);
      process.exit(2);
    }
  }
  //  The public labels the store holds for this consumer's key:  the key id
  //  and the issuer id.  The material is not read for a diagnostic, so this
  //  command is answered BEFORE the credential is resolved:  a diagnostic
  //  never causes a secret read.
  if (method === "credential-labels") {
    const labels = await resolveCredentialLabels();
    if (!labels.keyId || !labels.issuerId) {
      console.error("asc-auth: the store holds no key id and issuer id for this consumer");
      process.exit(1);
    }
    console.log([labels.keyId, labels.issuerId].join("\t"));
    return;
  }
  const cred = await resolveCredential();
  if (method === "stage-key") {
    //  The Apple tools need a key on disk.  The credential comes from the
    //  store and is written straight to the staging file, so the material
    //  never enters the environment and never travels through a shell
    //  variable.  Only the public labels are printed:  the key id, the
    //  issuer id and the path that was written.
    if (!cred.privateKeyPem) {
      console.error(
        cred.reason === "credential"
          ? "asc-auth: the store holds a key that is not a PEM private key; nothing was staged"
          : "asc-auth: no App Store Connect credential found in the store; nothing was staged",
      );
      process.exit(cred.reason === "credential" ? 3 : 1);
    }
    const dir = String(path || "").trim();
    if (!dir) {
      console.error("asc-auth: stage-key needs the staging directory");
      process.exit(2);
    }
    const target = join(dir, `AuthKey_${cred.keyId}.p8`);
    const written = writePrivateKeyFile(target, cred.privateKeyPem);
    if (written.error) {
      console.error(`asc-auth: ${written.error}`);
      process.exit(written.reason === "staging" ? 2 : 3);
    }
    console.log([cred.keyId, cred.issuerId, target].join("\t"));
    return;
  }
  if (!cred.privateKeyPem) {
    console.error(
      `asc-auth: no App Store Connect credential found. The store is the only source:\n` +
      `  Infisical ${ASC_SECRET_FOLDER} for account ${ASC_SECRET_ACCOUNT}\n` +
      (ASC_STORE_TOKEN
        ? `  Infisical project ${ASC_STORE_PROJECT_ID} environment ${ASC_STORE_ENVIRONMENT} with the bound service token\n`
        : "") +
      "  names: ASC_KEY_ID or APPLE_API_KEY_ID, ASC_ISSUER_ID or APPLE_API_ISSUER_ID,\n" +
      "         ASC_KEY_P8 or APPLE_API_KEY_P8 (or APPLE_API_KEY_P8_BASE64)\n" +
      "  The environment carries no copy of the credential, and a path in ASC_KEY_PATH is not\n" +
      "  a credential source either:  the shell layer that owns the credential stages a\n" +
      "  short-lived copy for the Apple tools that need a key on disk." +
      (RESOLUTION_NOTES.length
        ? `\n  Skipped, with the reason:\n${RESOLUTION_NOTES.map((note) => `    - ${note}`).join("\n")}`
        : "")
    );
    process.exit(1);
  }
  console.error(`asc-auth: using ${cred.source} (key id length ${cred.keyId.length})`);
  const token = signJwt({ keyId: cred.keyId, issuerId: cred.issuerId, privateKeyPem: cred.privateKeyPem });

  if (!method || !path) {
    console.error("Usage: node asc-api.mjs <METHOD> <PATH> [JSON_BODY]");
    console.error("       node asc-api.mjs ensure-tf-ready <bundleId> <buildVersion> [marketingVersion] [appleId]");
    console.error("       node asc-api.mjs ensure-appstore-profiles <path-to-appstore-profiles.json>");
    console.error("       node asc-api.mjs ensure-standing-testers <appleId> [buildVersion]   (emails from ASC_STANDING_TESTERS)");
    console.error("       node asc-api.mjs latest-build-seq <bundleId> <prefix> [platform] [appleId]");
    console.error("       node asc-api.mjs latest-marketing-patch <bundleId> <prefix> [platform] [appleId]");
    console.error("       node asc-api.mjs build-floor <bundleId> <version> [platform] [appleId]");
    console.error("       node asc-api.mjs plan-release-build <bundleId> [pairedBundleId] [floor...] --merge-stamp <S>");
    console.error("       node asc-api.mjs max-build <bundleId> [platform] [appleId]");
    process.exit(1);
  }

  async function api(methodName, apiPath, jsonBody) {
    const url = apiPath.startsWith("http") ? apiPath : `https://api.appstoreconnect.apple.com${apiPath}`;
    const res = await fetch(url, {
      method: methodName,
      headers: {
        Authorization: `Bearer ${token}`,
        "Content-Type": "application/json"
      },
      body: jsonBody ? jsonBody : undefined
    });
    const text = await res.text();
    let parsed;
    try { parsed = JSON.parse(text); } catch { parsed = { raw: text }; }
    return { status: res.status, ok: res.ok, parsed, text };
  }

  // filter[bundleId] is a PREFIX match on Apple's side (app.botfleet also
  // returns app.botfleet.macos), so always exact-match attributes.bundleId.
  // When the registry bundle is not registered yet but appleId is known, fall
  // back to GET /v1/apps/<appleId>.
  async function resolveAscAppId(bundleId, appleIdHint, logPrefix) {
    const hint = String(appleIdHint || process.env.ASC_APPLE_ID || "").trim();
    let appId = null;

    const apps = await ascGet(`/v1/apps?filter[bundleId]=${encodeURIComponent(bundleId)}&limit=50`);

    // A rejected key is not "app not found":  exit 4 so the ship refuses it.

    if (apps.status === 401 || apps.status === 403) {

      console.error(`${logPrefix || method}: App Store Connect rejected the API key (HTTP ${apps.status})`);

      process.exit(4);

    }
    if (apps.ok) {
      const exact = (apps.parsed.data || []).find(
        (a) => a?.attributes?.bundleId === bundleId
      );
      if (exact) {
        appId = exact.id;
      } else if ((apps.parsed.data || []).length) {
        console.error(
          `${logPrefix}: filter[bundleId]=${bundleId} returned ${apps.parsed.data.length} row(s) but no exact match` +
          ` (${apps.parsed.data.map((a) => a.attributes?.bundleId).join(", ")})`
        );
      }
    } else {
      console.error(`${logPrefix}: apps query failed (HTTP ${apps.status})`);
      return { appId: null, appsStatus: apps.status };
    }

    if (!appId && hint) {
      const byId = await ascGet(`/v1/apps/${encodeURIComponent(hint)}`);
      if (byId.ok && byId.parsed.data?.id) {
        appId = byId.parsed.data.id;
        const resolvedBundle = byId.parsed.data.attributes?.bundleId || "(unknown)";
        console.error(
          `${logPrefix}: bundle ${bundleId} not in ASC; using appleId ${hint} (${resolvedBundle})`
        );
      } else {
        console.error(
          `${logPrefix}: appleId fallback ${hint} failed (HTTP ${byId.status})`
        );
      }
    }

    return { appId, appsStatus: apps.status };
  }

  // Highest N already used by the "<prefix>.N" MARKETING version train
  // (e.g. 1.0.7). This is what makes App Store Connect -- not a single unbacked
  // local file -- the source of truth for "what has already shipped", so a
  // lost/reset counter cannot silently reuse a version that ASC rejects as a
  // duplicate.
  //
  // WHICH ASC FIELD IS WHICH (verified against live data 2026-08-12):
  //   preReleaseVersions[].attributes.version = CFBundleShortVersionString
  //                                             (the MARKETING version, "1.0.7")
  //   builds[].attributes.version             = CFBundleVersion
  //                                             (the BUILD number, "202608120521")
  // ship-testflight.sh sequences the MARKETING version, so this must read
  // preReleaseVersions. Reading builds[].version only ever worked by accident,
  // during the window when the ship script wrote the same dotted string into
  // both fields. It was already silently wrong for socratic, whose newest
  // marketing version is 1.0.1 but whose build numbers are "2" / "1" /
  // "202608120212" -- none of which match "1.0.N", so ASC contributed 0 and
  // "verification" verified nothing.
  //
  // Build numbers are still scanned afterwards, purely so this can never report
  // a LOWER floor than the old behaviour did for an app whose build numbers do
  // happen to be dotted (congress 1.0.7/1.0.1, usage 1.0.1).
  //
  // stdout: the integer N (0 when the train has no versions yet). stderr: notes.
  // exit 0 = authoritative answer; exit 2 = could not determine (caller must
  // treat that as "unverified", NOT as zero).
  if (method === "latest-build-seq") {
    const bundleId = path;
    const prefix = body;
    if (!bundleId || !prefix) {
      console.error("Usage: node asc-api.mjs latest-build-seq <bundleId> <prefix> [platform] [appleId]");
      process.exit(2);
    }

    const appleIdHint = String(arg5 || process.env.ASC_APPLE_ID || "").trim();
    const { appId, appsStatus } = await resolveAscAppId(bundleId, appleIdHint, "latest-build-seq");
    if (!appId) {
      console.error(`latest-build-seq: app not found for bundle (HTTP ${appsStatus})`);
      process.exit(2);
    }

    // Escape the prefix so "1.0" cannot match "120" via the regex dot.
    const escaped = prefix.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
    const re = new RegExp(`^${escaped}\\.(\\d+)$`);

    let best = 0;
    const consider = (value) => {
      const m = re.exec(value || "");
      if (!m) return;
      const n = parseInt(m[1], 10);
      if (Number.isFinite(n) && n > best) best = n;
    };

    const platformArg = (arg4 || "").toUpperCase();
    const wantPlatform = (platformArg === "MACOS" || platformArg === "MAC_OS") ? "MAC_OS" : (platformArg === "IOS" ? "IOS" : null);

    // 1) Marketing version trains -- the authoritative record.
    let url = `/v1/preReleaseVersions?filter[app]=${appId}&limit=200`;
    let seenVersions = 0;
    for (let page = 0; page < 10 && url; page++) {
      const res = await api("GET", url);
      if (!res.ok) {
        console.error(`latest-build-seq: preReleaseVersions query failed (HTTP ${res.status})`);
        process.exit(2);
      }
      for (const v of res.parsed.data || []) {
        // If a specific platform is requested, filter by it. Default to IOS if unspecified.
        const plat = v.attributes?.platform || "IOS";
        if (wantPlatform ? plat !== wantPlatform : plat !== "IOS") continue;
        seenVersions++;
        consider(v.attributes?.version);
      }
      url = res.parsed.links?.next || "";
    }

    // 2) Build numbers, so the floor can never regress below what the previous
    //    implementation reported.
    url = `/v1/builds?filter[app]=${appId}&sort=-uploadedDate&limit=200`;
    let seenBuilds = 0;
    for (let page = 0; page < 10 && url; page++) {
      const res = await api("GET", url);
      if (!res.ok) {
        console.error(`latest-build-seq: builds query failed (HTTP ${res.status})`);
        process.exit(2);
      }
      for (const b of res.parsed.data || []) {
        seenBuilds++;
        consider(b.attributes?.version);
      }
      url = res.parsed.links?.next || "";
    }

    console.error(
      `latest-build-seq: ${seenVersions} marketing version(s) + ${seenBuilds} build(s) inspected; highest ${prefix}.N is N=${best}`
    );
    console.log(String(best));
    process.exit(0);
  }

  // -------------------------------------------------------------------------
  // VERSION NUMBERING (owner directive 2026-10-24, AFC-517)
  // -------------------------------------------------------------------------
  // These commands feed scripts/ios-fleet/ship-testflight.sh.  The RULES live
  // in ./version-plan.mjs (pure, no I/O); this client only reads the App Store
  // Connect state they need.
  //
  //   latest-marketing-patch  one less than the next FREE patch on a train (P, so P + 1 is free);
  //                          drift trains (a <prefix>.N train holding build
  //                          "N") ignored
  //   build-floor             the build number the next ship has to exceed
  //
  // Both take the same optional appleId hint latest-build-seq takes:  the
  // bundle in apps.json is the ASC record, and the hint is the fallback for a
  // bundle the filter does not resolve.

  // The trains of an app: the TestFlight version strings and the builds each
  // one holds.  `include=builds` puts the build records in `included`.

  // Every App Store Connect read below goes through ascGet:  a throttled (429),
  // 5xx or network-failed answer is retried with backoff, because these
  // queries gate every ship and one rate-limit blip must not fail it.
  async function ascGet(url) {
    // Every url is resolved against the App Store Connect origin, and any
    // other origin is refused before a request is made:  api() sends the
    // bearer token, so a `links.next` naming another host must never be
    // followed.  This is the one gate for every paginated read below.
    let target;
    try {
      target = new URL(String(url), ASC_ORIGIN);
    } catch {
      return { ok: false, status: "invalid App Store Connect url", parsed: {} };
    }
    if (target.origin !== new URL(ASC_ORIGIN).origin) {
      console.error(`asc: refused a link to ${target.origin}; only ${new URL(ASC_ORIGIN).origin} is followed`);
      return { ok: false, status: "off-host link refused", parsed: {} };
    }
    // A dropped connection or DNS failure makes fetch throw rather than
    // return a status, so a throw counts as a retryable failure too.  The
    // last one comes back as the same failure shape, never as a throw, so
    // every caller reports it on its own error path.
    let networkError = null;
    const once = async () => {
      try {
        return await api("GET", target.href);
      } catch (err) {
        networkError = err;
        return { ok: false, status: 0, networkError: true, parsed: {} };
      }
    };
    let res = await once();
    for (let attempt = 1; attempt <= 3 && !res.ok && (!res.status || res.status === 429 || res.status >= 500); attempt++) {
      await new Promise((resolve) => setTimeout(resolve, 500 * 2 ** attempt));
      res = await once();
    }
    if (res.networkError) {
      const code = networkError?.cause?.code || networkError?.code || networkError?.name || "error";
      console.error(`asc: App Store Connect is unreachable after 4 attempts (${code})`);
    }
    return res;
  }

  // A rejected credential (401/403) exits 4, not 2, so the ship script can
  // refuse it even under --allow-unverified-seq.
  const failExit = (status) => process.exit(status === 401 || status === 403 ? 4 : 2);

  // App Store Connect data is checked before it is used:  a version string
  // that is not dotted integers would misclassify drift trains, so a
  // malformed record fails the query instead of being guessed at.
  const ASC_VERSION_RE = /^\d+(\.\d+)*$/;
  // v === String(v) admits only a primitive string (a number or null fails).
  const validVersion = (v) => v === String(v) && ASC_VERSION_RE.test(v);

  // Every build version of one app on one platform, across all trains, fully
  // paged.  Fails closed (exits) on an unavailable, malformed or truncated
  // inventory, never a partial list presented as whole.  Shared by the
  // release-build planner and max-build below.
  async function allBuilds(forAppId, platform, logPrefix) {
    // A non-null non-array object, in the same hand-written idiom as isAscRow
    // (this client is dependency-free, so no zod; no typeof either, which the
    // lint baseline refuses).
    const isRecord = (v) => Object.prototype.toString.call(v) === "[object Object]";
    const out = [];
    let url = `/v1/builds?filter[app]=${forAppId}&filter[preReleaseVersion.platform]=${platform}&limit=200`;
    for (let page = 0; page < 100 && url; page++) {
      const res = await ascGet(url);
      if (!res.ok) {
        console.error(`${logPrefix}: inventory unavailable`);
        failExit(res.status);
      }
      if (!isRecord(res.parsed)) {
        console.error(`${logPrefix}: malformed pagination`);
        process.exit(2);
      }
      if (!Array.isArray(res.parsed.data)) {
        console.error(`${logPrefix}: inventory unavailable`);
        failExit(res.status);
      }
      for (const b of res.parsed.data) out.push(b?.attributes?.version);
      const links = res.parsed.links;
      if (links !== undefined) {
        if (!isRecord(links)) {
          console.error(`${logPrefix}: malformed pagination`);
          process.exit(2);
        }
        const nextUrl = links.next;
        // String(x) === x is true only for a string primitive (see isAscRow).
        if (nextUrl !== undefined && nextUrl !== null && String(nextUrl) !== nextUrl) {
          console.error(`${logPrefix}: malformed pagination`);
          process.exit(2);
        }
      }
      url = res.parsed.links?.next || "";
    }
    if (url) {
      console.error(`${logPrefix}: incomplete pagination`);
      process.exit(2);
    }
    return out;
  }

  // Every build of one train, page by page.  Used when the train's inline
  // build list is truncated, so a drift train is never mistaken for an
  // empty one.
  // `stopAt` (optional) is the build string that settles the question being
  // asked:  once a build equal to it is seen the train is known to be a
  // drift train, so the remaining pages are not read.
  async function trainBuildVersions(trainId, stopAt) {
    const out = [];
    let url = `/v1/preReleaseVersions/${encodeURIComponent(trainId)}/builds?limit=200`;
    for (let page = 0; page < 50 && url; page++) {
      const res = await ascGet(url);
      if (!res.ok) return { ok: false, status: res.status, builds: out };
      for (const b of res.parsed.data || []) {
        const bv = b?.attributes?.version;
        if (!validVersion(bv)) return { ok: false, status: `malformed build ${b?.id || "?"}`, builds: out };
        out.push(bv);
      }
      if (stopAt !== undefined && out.includes(stopAt)) return { ok: true, status: 200, builds: out };
      url = res.parsed.links?.next || "";
    }
    if (url) return { ok: false, status: "build list longer than 50 pages", builds: out };
    return { ok: true, status: 200, builds: out };
  }
  // `prefix` and `appStoreVersions` let fetchTrains skip work that cannot
  // change the answer:  a train's full build list is read only when its
  // drift status can still move latestMarketingPatch (see resolveIncomplete
  // below).  The "taken" set in nextMarketingPatch needs only the version
  // string, so a train that cannot raise the maximum never costs a request.
  async function fetchTrains(appId, platform, prefix, appStoreVersions) {
    const trains = [];
    const incomplete = [];
    const buildVersionById = new Map();
    let url =
      `/v1/preReleaseVersions?filter[app]=${appId}` +
      `&filter[platform]=${encodeURIComponent(platform)}` +
      `&include=builds&limit=200&limit[builds]=50`;
    for (let page = 0; page < 10 && url; page++) {
      const res = await ascGet(url);
      if (!res.ok) return { ok: false, status: res.status, trains };
      for (const inc of res.parsed.included || []) {
        if (inc && inc.type === "builds") {
          if (!validVersion(inc.attributes?.version)) {
            return { ok: false, status: `malformed build ${inc.id || "?"}`, trains };
          }
          buildVersionById.set(inc.id, inc.attributes.version);
        }
      }
      for (const v of res.parsed.data || []) {
        if (!validVersion(v?.attributes?.version)) {
          return { ok: false, status: `malformed preReleaseVersion ${v?.id || "?"}`, trains };
        }
        const rel = v.relationships?.builds;
        const ids = (rel?.data || []).map((b) => b && b.id).filter(Boolean);
        let builds = ids.map((id) => buildVersionById.get(id)).filter((x) => x !== undefined);
        // The inline list stops at limit[builds]; when it is cut short (or a
        // build record is missing from `included`), the train is noted and
        // settled after every page is read.
        const total = rel?.meta?.paging?.total;
        const train = { version: v.attributes.version, builds };
        if (builds.length < ids.length || (Number.isInteger(total) && total > ids.length)) {
          incomplete.push({ id: v.id, train });
        }
        trains.push(train);
      }
      url = res.parsed.links?.next || "";
    }
    if (url) return { ok: false, status: "more than 10 pages of trains", trains };

    // Settle the incomplete trains, highest patch first.  A train's drift
    // status only matters when its patch is above the maximum the complete
    // data already gives:  at or below it, drift or not, the maximum is the
    // same.  A partial list that already holds build "N" is conclusively a
    // drift train.  The first incomplete train confirmed NOT drift becomes
    // the maximum, so every lower one is settled too and the loop stops.
    // The result is the same latestMarketingPatch / nextMarketingPatch the
    // full read would give, at one request per train that can still raise it.
    const pending = incomplete
      .map((entry) => ({ ...entry, patch: parsePatch(entry.train.version, prefix) }))
      .filter((entry) => entry.patch !== null && !isDriftTrain(entry.train.version, entry.train.builds, prefix))
      .sort((a, b) => b.patch - a.patch);
    const pendingSet = new Set(pending.map((entry) => entry.train));
    let best = latestMarketingPatch({
      prefix,
      appStoreVersions,
      trains: trains.filter((t) => !pendingSet.has(t))
    });
    for (const entry of pending) {
      if (entry.patch <= best) break;
      const full = await trainBuildVersions(entry.id, String(entry.patch));
      if (!full.ok) return { ok: false, status: full.status, trains };
      entry.train.builds = full.builds;
      if (!isDriftTrain(entry.train.version, entry.train.builds, prefix)) best = entry.patch;
    }
    return { ok: true, status: 200, trains };
  }

  // Highest patch already used on the <prefix> train, drift trains ignored.
  if (method === "latest-marketing-patch") {
    const bundleId = path;
    const prefix = body;
    const platformArg = (arg4 || "").toUpperCase();
    const platform = platformArg === "MACOS" || platformArg === "MAC_OS" ? "MAC_OS" : "IOS";
    if (!bundleId || !prefix) {
      console.error("Usage: node asc-api.mjs latest-marketing-patch <bundleId> <prefix> [platform=IOS] [appleId]");
      process.exit(2);
    }

    const appleIdHint = String(arg5 || process.env.ASC_APPLE_ID || "").trim();
    const { appId, appsStatus } = await resolveAscAppId(bundleId, appleIdHint, "latest-marketing-patch");
    if (!appId) {
      console.error(`latest-marketing-patch: app not found for bundle (HTTP ${appsStatus})`);
      failExit(appsStatus);
    }

    // 1) The App Store versions.  They are never ignored:  a version that is
    //    on sale counts even when no TestFlight train carries it.
    const storeRes = await ascGet(`/v1/apps/${appId}/appStoreVersions?filter[platform]=${encodeURIComponent(platform)}&limit=200`
    );
    if (!storeRes.ok) {
      console.error(`latest-marketing-patch: appStoreVersions query failed (HTTP ${storeRes.status})`);
      failExit(storeRes.status);
    }
    // Every page of App Store versions, so the highest patch is never cut off.
    const storeRows = [...(storeRes.parsed.data || [])];
    let storeNext = storeRes.parsed.links?.next || "";
    for (let page = 1; page < 10 && storeNext; page++) {
      const more = await ascGet(storeNext);
      if (!more.ok) {
        console.error(`latest-marketing-patch: appStoreVersions page ${page + 1} failed (HTTP ${more.status})`);
        failExit(more.status);
      }
      storeRows.push(...(more.parsed.data || []));
      storeNext = more.parsed.links?.next || "";
    }
    if (storeNext) {
      console.error("latest-marketing-patch: more than 10 pages of App Store versions");
      process.exit(2);
    }
    // A version record with no version number set yet (null or empty) has
    // no patch to count, so it is skipped.  A version string that is present
    // but not dotted integers still fails the query below.
    const appStoreVersions = storeRows
      .map((v) => v?.attributes?.versionString)
      .filter((v) => v !== null && v !== undefined && v !== "");
    const badStore = appStoreVersions.findIndex((v) => !validVersion(v));
    if (badStore !== -1) {
      console.error(`latest-marketing-patch: malformed App Store version ${JSON.stringify(appStoreVersions[badStore] ?? null)}`);
      process.exit(2);
    }

    // 2) The TestFlight trains and their builds.
    const trainRes = await fetchTrains(appId, platform, prefix, appStoreVersions);
    if (!trainRes.ok) {
      console.error(`latest-marketing-patch: preReleaseVersions query failed (HTTP ${trainRes.status})`);
      failExit(trainRes.status);
    }
    const trains = trainRes.trains;

    // Print one less than the next FREE patch, so the caller's P + 1 never
    // lands on a patch a drift train already holds (see nextMarketingPatch).
    const patch = nextMarketingPatch({ prefix, appStoreVersions, trains }) - 1;
    const drift = trains.filter((t) => isDriftTrain(t.version, t.builds, prefix)).map((t) => t.version);

    console.error(
      `latest-marketing-patch: ${appStoreVersions.length} App Store version(s) + ${trains.length} train(s) ` +
      `inspected on ${platform}; next free ${prefix}.N is N=${patch + 1} (printed as ${patch}, so the caller's P + 1 lands on it)`
    );
    if (drift.length) {
      const shown = drift.slice(0, 5).join(", ");
      console.error(
        `latest-marketing-patch: ignored ${drift.length} drift train(s) (a ${prefix}.N train holding build "N"): ${shown}` +
        (drift.length > 5 ? ", ..." : "")
      );
    }
    console.log(String(patch));
    process.exit(0);
  }

  // Highest App Store version that has been (or is being) released, i.e. whose
  // train is closed to a lower or equal version.  Prints the version string,
  // or nothing when the app has none.  READ ONLY.
  if (method === "released-store-version") {
    const bundleId = path;
    const platform = String(body || "IOS").toUpperCase();
    if (!bundleId) {
      console.error("Usage: node asc-api.mjs released-store-version <bundleId> [platform=IOS]");
      process.exit(2);
    }
    const appleIdHint = String(arg4 || process.env.ASC_APPLE_ID || "").trim();
    const { appId } = await resolveAscAppId(bundleId, appleIdHint, "released-store-version");
    if (!appId) {
      console.error(`released-store-version: app not found for bundle ${bundleId}`);
      process.exit(2);
    }
    const storeData = [];
    let storeUrl = `/v1/apps/${appId}/appStoreVersions?filter[platform]=${encodeURIComponent(platform)}&limit=200`;
    for (let page = 0; page < 10 && storeUrl; page += 1) {
      const storeRes = await ascGet(storeUrl);
      if (!storeRes.ok) {
        console.error(`released-store-version: appStoreVersions query failed (HTTP ${storeRes.status})`);
        failExit(storeRes.status);
      }
      storeData.push(...(storeRes.parsed.data || []));
      storeUrl = storeRes.parsed.links?.next || "";
    }
    if (storeUrl) {
      console.error("released-store-version: more than 10 pages of App Store versions; refusing to guess");
      process.exit(2);
    }
    const RELEASED = new Set([
      "READY_FOR_SALE", "READY_FOR_DISTRIBUTION", "REPLACED_WITH_NEW_VERSION",
      "REMOVED_FROM_SALE", "DEVELOPER_REMOVED_FROM_SALE", "PREORDER_READY_FOR_SALE",
      "PENDING_DEVELOPER_RELEASE", "PENDING_APPLE_RELEASE", "ACCEPTED",
      // post-review, waiting on contract or export compliance: the version is approved
      // and holds its train, so it counts as released (fail closed)
      "PENDING_CONTRACT", "WAITING_FOR_EXPORT_COMPLIANCE",
      "PROCESSING_FOR_DISTRIBUTION", "PROCESSING_FOR_APP_STORE"
    ]);
    const NOT_RELEASED = new Set([
      "PREPARE_FOR_SUBMISSION", "READY_FOR_REVIEW", "WAITING_FOR_REVIEW", "IN_REVIEW",
      "UNRESOLVED_ISSUES", "REJECTED", "METADATA_REJECTED", "DEVELOPER_REJECTED", "INVALID_BINARY"
    ]);
    const parse = (v) => String(v).split(".").map((n) => parseInt(n, 10) || 0);
    const cmp = (a, b) => {
      const x = parse(a), y = parse(b);
      for (let i = 0; i < Math.max(x.length, y.length); i += 1) {
        const d = (x[i] || 0) - (y[i] || 0);
        if (d) return d;
      }
      return 0;
    };
    let best = "";
    for (const v of storeData) {
      const a = v?.attributes || {};
      if (!a.versionString) continue;
      const st = [a.appVersionState, a.appStoreState].filter(Boolean);
      if (!st.some((x) => RELEASED.has(x))) {
        if (st.length === 0 || !st.every((x) => NOT_RELEASED.has(x))) {
          console.error(`released-store-version: version ${a.versionString} has state ${JSON.stringify(st)}, which is not a known released or not-released state; not guessing`);
          process.exit(3);
        }
        continue;
      }
      if (!best || cmp(a.versionString, best) > 0) best = a.versionString;
    }
    console.error(`released-store-version: ${storeData.length} App Store version(s) inspected on ${platform}; highest released = ${best || "none"}`);
    console.log(best);
    process.exit(0);
  }

  // Read-only, fully paged shared merge-timestamp build (owner, Oct 29 2026):
  // build = max(S, M + 1), where S is the merge stamp (--merge-stamp, the
  // committer date of HEAD in America/Chicago as YYYYMMDDHHMM) and M is the
  // highest first numeric component among every iOS build and every macOS
  // build on ALL trains (expired included, timestamp-style builds included)
  // plus every extra floor.  A paired bundle id joins BOTH platforms of the
  // second app to the same max.  READ ONLY.
  //
  // plan-release-build is the name the release workflow's plan-build job and
  // the ship script call; next-shared-build is the same command under its
  // original name.  Both run this one function, so a local plan and the CI
  // plan can never disagree.
  //
  // Two ships at once would read the same inventory and pick the same build.
  // The CI ship is serialised (ios-ship.yml concurrency group,
  // cancel-in-progress false), and a duplicate CFBundleVersion is refused by
  // App Store Connect at upload, so the loser fails loudly and nothing is
  // promoted.  Do not run a local ship while the workflow is running.
  async function planSharedReleaseBuild(command, restArgs) {
    let parsed;
    try {
      parsed = parseSharedPlanArgs(command, restArgs);
    } catch (error) {
      console.error(error.message);
      process.exit(2);
    }
    const { bundleId, macBundleId, platform, extraFloors, mergeStamp } = parsed;
    // No positional appleId slot: the floors are variadic.  A hint set in the
    // environment still applies through resolveAscAppId.
    const { appId } = await resolveAscAppId(bundleId, "", command);
    if (!appId) {
      console.error(`${command}: app not found`);
      process.exit(2);
    }
    let macAppId = "";
    if (macBundleId && macBundleId !== bundleId) {
      const macResolved = await resolveAscAppId(macBundleId, "", command);
      if (!macResolved.appId) {
        console.error(`${command}: paired app not found`);
        process.exit(2);
      }
      macAppId = macResolved.appId;
    }
    // The paired app contributes BOTH platforms, like the app itself: the two
    // records are one product, so an iOS build on either one joins the max.
    // The inventories are independent, so they are read concurrently.  Each
    // read still pages to the same cap and fails closed when the list runs
    // past it (see allBuilds), never truncated.
    let iosBuilds;
    let macBuilds;
    if (macAppId) {
      const [iosA, macA, iosB, macB] = await Promise.all([
        allBuilds(appId, "IOS", command),
        allBuilds(appId, "MAC_OS", command),
        allBuilds(macAppId, "IOS", command),
        allBuilds(macAppId, "MAC_OS", command)
      ]);
      iosBuilds = iosA.concat(iosB);
      macBuilds = macA.concat(macB);
    } else {
      const [iosA, macA] = await Promise.all([
        allBuilds(appId, "IOS", command),
        allBuilds(appId, "MAC_OS", command)
      ]);
      iosBuilds = iosA;
      macBuilds = macA;
    }
    try {
      const planned = nextSharedBuild({ iosBuilds, macBuilds, extraFloors, complete: true, mergeStamp, platform: platform || undefined });
      console.error(`${command}: ${iosBuilds.length} iOS build(s) + ${macBuilds.length} macOS build(s) inspected; merge stamp ${mergeStamp}; next is ${planned.build}`);
      console.log(planned.build);
    } catch (error) {
      console.error(`${command}: ${error.message}`);
      process.exit(3);
    }
  }
  if (method === "plan-release-build" || method === "next-shared-build") {
    await planSharedReleaseBuild(method, process.argv.slice(3));
    process.exit(0);
  }

  // The highest first numeric component among every build of one app on one
  // platform, across all trains.  The ship script uses it to check an
  // operator --build in fixed mode against THIS platform only, so the paired
  // platform may reuse the same value.  Prints nothing when the app has no
  // builds yet.  READ ONLY.
  if (method === "max-build") {
    const bundleId = path;
    const platformArg = String(body || "IOS").toUpperCase();
    const platform = platformArg === "MACOS" || platformArg === "MAC_OS" ? "MAC_OS" : "IOS";
    if (!bundleId) {
      console.error("Usage: node asc-api.mjs max-build <bundleId> [platform] [appleId]");
      process.exit(2);
    }
    const appleIdHint = String(arg4 || process.env.ASC_APPLE_ID || "").trim();
    const { appId, appsStatus } = await resolveAscAppId(bundleId, appleIdHint, "max-build");
    if (!appId) {
      console.error(`max-build: app not found for bundle (HTTP ${appsStatus})`);
      failExit(appsStatus);
    }
    const builds = await allBuilds(appId, platform, "max-build");
    let best = null;
    for (const version of builds) {
      if (!validVersion(version)) {
        console.error("max-build: malformed build version in inventory");
        process.exit(2);
      }
      const first = BigInt(String(version).split(".")[0]);
      if (best === null || first > best) best = first;
    }
    console.error(`max-build: ${builds.length} ${platform} build(s) inspected; max is ${best === null ? "none" : String(best)}`);
    console.log(best === null ? "" : String(best));
    process.exit(0);
  }

  // The build number the next ship has to exceed:  every build already in the
  // target train, plus the app's plain-integer builds below 1000000000 (every
  // build on macOS, where build numbers grow across all trains).
  if (method === "build-floor") {
    const bundleId = path;
    const version = body;
    const platformArg = (arg4 || "").toUpperCase();
    const platform = platformArg === "MACOS" || platformArg === "MAC_OS" ? "MAC_OS" : "IOS";
    if (!bundleId || !version) {
      console.error("Usage: node asc-api.mjs build-floor <bundleId> <version> [platform=IOS] [appleId]");
      process.exit(2);
    }

    const appleIdHint = String(arg5 || process.env.ASC_APPLE_ID || "").trim();
    const { appId, appsStatus } = await resolveAscAppId(bundleId, appleIdHint, "build-floor");
    if (!appId) {
      console.error(`build-floor: app not found for bundle (HTTP ${appsStatus})`);
      failExit(appsStatus);
    }

    const trainBuilds = [];
    let url =
      `/v1/builds?filter[app]=${appId}` +
      `&filter[preReleaseVersion.version]=${encodeURIComponent(version)}` +
      `&filter[preReleaseVersion.platform]=${encodeURIComponent(platform)}&limit=200`;
    for (let page = 0; page < 10 && url; page++) {
      const res = await ascGet(url);
      if (!res.ok) {
        console.error(`build-floor: train builds query failed (HTTP ${res.status})`);
        failExit(res.status);
      }
      for (const b of res.parsed.data || []) {
        if (!validVersion(b?.attributes?.version)) {
          console.error(`build-floor: malformed build ${b?.id || "?"}`);
          process.exit(2);
        }
        trainBuilds.push(b.attributes.version);
      }
      url = res.parsed.links?.next || "";
    }
    // The train list is not sorted, so a cut-off list can drop its newest
    // builds and understate the floor.  A list that is still going after the
    // last page fails the query, the same as fetchTrains.
    if (url) {
      console.error("build-floor: more than 10 pages of train builds");
      process.exit(2);
    }

    const appBuilds = [];
    url =
      `/v1/builds?filter[app]=${appId}` +
      `&filter[preReleaseVersion.platform]=${encodeURIComponent(platform)}` +
      `&sort=-uploadedDate&limit=200`;
    for (let page = 0; page < 10 && url; page++) {
      const res = await ascGet(url);
      if (!res.ok) {
        console.error(`build-floor: app builds query failed (HTTP ${res.status})`);
        failExit(res.status);
      }
      for (const b of res.parsed.data || []) {
        if (!validVersion(b?.attributes?.version)) {
          console.error(`build-floor: malformed build ${b?.id || "?"}`);
          process.exit(2);
        }
        appBuilds.push(b.attributes.version);
      }
      url = res.parsed.links?.next || "";
    }

    const floor = buildFloor({ trainBuilds, appBuilds, platform });
    const trainFloor = buildFloor({ trainBuilds, appBuilds: [], platform });
    const appFloor = buildFloor({ trainBuilds: [], appBuilds, platform });
    // The note is machine-readable:  the shell layer splits it into the two
    // floors it prints in the version-plan log line.
    console.error(`build-floor: train=${trainFloor} app=${appFloor} -> floor=${floor}`);
    console.log(String(floor));
    process.exit(0);
  }

  // After upload: find THE BUILD THIS RUN JUST UPLOADED, declare export
  // compliance on it, set its TestFlight "What to Test" notes, and wait until
  // internal testers can actually install it.
  //
  // WHY THE BUILD VERSION IS A REQUIRED ARGUMENT (defect found 2026-08-13):
  // this used to do
  //     GET /v1/builds?filter[app]=<id>&sort=-uploadedDate&limit=1
  // and assume "newest" was the build the run had just uploaded. It never is.
  // ASC ingestion is asynchronous, so for the first minutes after an upload the
  // new build has NO record at all -- the newest build is the PREVIOUS ship,
  // which is already VALID and already IN_BETA_TESTING. So the compliance PATCH
  // was a no-op on an old build and the readiness poll returned success on poll
  // 1, printing "TestFlight internal testers can install this build" about a
  // build it had never inspected.
  //
  // Reproduced from two ships on 2026-08-13:
  //   usage       archive CURRENT_PROJECT_VERSION=202608131759
  //               ensure-tf-ready.json version=202608130439  (13h older)
  //   usage-local archive CURRENT_PROJECT_VERSION=202608131801
  //               ensure-tf-ready.json version=202608130441  (previous ship)
  //
  // CFBundleVersion is known exactly at archive time (ship-testflight.sh passes
  // it to xcodebuild as CURRENT_PROJECT_VERSION) and ASC ingests it verbatim as
  // builds[].attributes.version, so it is an exact key. There is deliberately NO
  // "newest build" fallback: that fallback IS the defect.
  //
  // Exit codes: 0 ready | 2 usage/API error | 3 readiness timeout (build found,
  // still processing) | 4 the uploaded build never appeared within the discovery
  // budget, so compliance was NOT declared on it | 5 the build is ready but no
  // external group with testers or a public link can install it (see
  // externalInstallability) | 6 the build is ready but the external
  // installability could not be read | 7 external review pending | 8 target
  // invalid, expired, or not in external beta testing.
  if (method === "ensure-appstore-profiles") {
    const mapPath = path;
    if (!mapPath) {
      console.error("Usage: node asc-api.mjs ensure-appstore-profiles <path-to-appstore-profiles.json>");
      process.exit(2);
    }
    // Hand-written boundary checks rather than zod, on purpose: this client is
    // dependency-free (see header) and hosted ios-ship runs it with plain
    // `node` before any `pnpm install`, so `import "zod"` would fail with
    // ERR_MODULE_NOT_FOUND and break every ship.  Same reasoning as
    // scripts/ci-build-resolver.mjs and scripts/update-botfleet-mac.mjs.
    /* oxlint-disable anti-slop/no-runtime-typeof -- hand-written boundary parse; zod is not installed on the ios-ship runner (see comment above). */
    const BUNDLE_ID_RE = /^[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+$/;
    const isPlainObject = (v) => Object.prototype.toString.call(v) === "[object Object]";
    const isNonEmptyString = (v) => typeof v === "string" && v.trim().length > 0;
    const apiRows = (res, key) => {
      const rows = isPlainObject(res.parsed) ? res.parsed[key] : undefined;
      if (rows === undefined) return [];
      if (!Array.isArray(rows)) {
        console.error(`ensure-appstore-profiles: unexpected App Store Connect response shape (${key} is not an array)`);
        process.exit(2);
      }
      return rows.filter(isPlainObject);
    };
    let want;
    try {
      want = JSON.parse(readFileSync(mapPath, "utf8"));
    } catch (err) {
      console.error(`ensure-appstore-profiles: cannot read map: ${err && err.message ? err.message : err}`);
      process.exit(2);
    }
    if (!isPlainObject(want) || !Object.keys(want).length) {
      console.error("ensure-appstore-profiles: map must be a non-empty {bundleId: profileName} object");
      process.exit(2);
    }
    for (const [bundleId, profileName] of Object.entries(want)) {
      if (!BUNDLE_ID_RE.test(bundleId) || !isNonEmptyString(profileName)) {
        console.error(
          `ensure-appstore-profiles: invalid map entry ${JSON.stringify(bundleId)}: keys must be bundle ids and values non-empty profile names`
        );
        process.exit(2);
      }
    }
    /* oxlint-enable anti-slop/no-runtime-typeof */

    function installedCodesigningSha1s() {
      try {
        const out = execFileSync("security", ["find-identity", "-v", "-p", "codesigning"], {
          encoding: "utf8",
          stdio: ["ignore", "pipe", "pipe"],
          timeout: 30000
        });
        const shas = [];
        for (const line of out.split("\n")) {
          const m = line.match(/^\s*\d+\)\s+([0-9A-F]{40})\s+"/i);
          if (m) shas.push(m[1].toUpperCase());
        }
        return shas;
      } catch {
        return [];
      }
    }

    function certSha1FromContent(b64) {
      if (!b64) return null;
      try {
        const der = Buffer.from(b64, "base64");
        return createHash("sha1").update(der).digest("hex").toUpperCase();
      } catch {
        return null;
      }
    }

    const installed = new Set(installedCodesigningSha1s());
    if (installed.size === 0) {
      console.error("ensure-appstore-profiles: no codesigning identities in keychain (import IOS_CERT_* first)");
      process.exit(2);
    }

    const certRes = await api("GET", "/v1/certificates?filter[certificateType]=DISTRIBUTION&limit=200");
    if (!certRes.ok) {
      console.error(`ensure-appstore-profiles: certificate list failed (HTTP ${certRes.status})`);
      process.exit(2);
    }
    let distCertId = null;
    for (const row of apiRows(certRes, "data")) {
      const sha = certSha1FromContent(row.attributes?.certificateContent);
      if (sha && installed.has(sha)) {
        distCertId = row.id;
        console.error(`ensure-appstore-profiles: using distribution certificate id=${distCertId} (sha1=${sha})`);
        break;
      }
    }
    if (!distCertId) {
      console.error("ensure-appstore-profiles: no App Store Connect DISTRIBUTION certificate matches an installed identity");
      process.exit(2);
    }

    const profRes = await api("GET", "/v1/profiles?filter[profileType]=IOS_APP_STORE&limit=200&include=bundleId");
    if (!profRes.ok) {
      console.error(`ensure-appstore-profiles: profile list failed (HTTP ${profRes.status})`);
      process.exit(2);
    }
    const bundleIdByResource = new Map();
    for (const inc of apiRows(profRes, "included")) {
      if (inc.type === "bundleIds") {
        bundleIdByResource.set(inc.id, inc.attributes?.identifier);
      }
    }
    const activeByBundleAndName = new Map();
    for (const row of apiRows(profRes, "data")) {
      const rel = row.relationships?.bundleId?.data?.id;
      const identifier = bundleIdByResource.get(rel);
      const attrs = row.attributes || {};
      if (!identifier || attrs.profileState !== "ACTIVE") continue;
      activeByBundleAndName.set(`${identifier}\0${attrs.name}`, row);
    }

    for (const [bundleId, profileName] of Object.entries(want)) {
      const key = `${bundleId}\0${profileName}`;
      if (activeByBundleAndName.has(key)) {
        console.error(`ensure-appstore-profiles: reusing ACTIVE profile name=${profileName} bundle=${bundleId}`);
        continue;
      }

      const bidRes = await api("GET", `/v1/bundleIds?filter[identifier]=${encodeURIComponent(bundleId)}&limit=5`);
      if (!bidRes.ok) {
        console.error(`ensure-appstore-profiles: bundleId lookup failed for ${bundleId} (HTTP ${bidRes.status})`);
        process.exit(2);
      }
      const bundleRow = apiRows(bidRes, "data").find((r) => r.attributes?.identifier === bundleId);
      if (!bundleRow) {
        console.error(`ensure-appstore-profiles: bundle id ${bundleId} not registered in App Store Connect`);
        process.exit(2);
      }

      const body = JSON.stringify({
        data: {
          type: "profiles",
          attributes: {
            name: profileName,
            profileType: "IOS_APP_STORE"
          },
          relationships: {
            bundleId: { data: { type: "bundleIds", id: bundleRow.id } },
            certificates: { data: [{ type: "certificates", id: distCertId }] }
          }
        }
      });
      const created = await api("POST", "/v1/profiles", body);
      if (!created.ok) {
        const err = (created.parsed.errors || [])[0] || {};
        console.error(
          `ensure-appstore-profiles: create failed for ${bundleId} name=${profileName} (HTTP ${created.status} ${err.code || err.title || ""})`
        );
        process.exit(2);
      }
      console.error(`ensure-appstore-profiles: created profile name=${profileName} bundle=${bundleId}`);
    }
    process.exit(0);
  }

  // ensure-standing-testers <appleId> [buildVersion]
  //
  // The fleet's standing TestFlight testers (asc-standing-testers skill) must
  // sit in an EXTERNAL beta group of every fleet iOS app and get each new
  // build.  The emails come from ASC_STANDING_TESTERS (comma/space separated,
  // a GitHub secret), never from a file in this public repo, and are printed
  // masked only.  Idempotent: reuses the external group, existing tester
  // records and existing group/build links.  Only ever ADDS the listed
  // emails; never removes or invites anyone else.  When the build needs Beta
  // App Review for external testing it submits it (real submission, nothing
  // faked) and reports Apple's error verbatim if the app record is missing
  // review data.
  //
  // Exit codes: 0 everything in place | 3 partial (warnings printed) |
  // 2 usage / config error.  The ship workflow treats non-zero as a loud
  // warning and never fails the TestFlight ship on it.
  if (method === "ensure-standing-testers") {
    const appId = String(path || "").trim();
    const wantBuild = String(body || "").trim();
    const prefix = "standing-testers";
    // Hand-written parse, not zod: see ensure-appstore-profiles above.
    const EMAIL_RE = /^[^\s@,]+@[^\s@,]+\.[^\s@,]+$/;
    const raw = String(process.env.ASC_STANDING_TESTERS || "");
    const emails = [...new Set(raw.split(/[\s,;]+/).map((e) => e.trim().toLowerCase()).filter(Boolean))];
    const mask = maskEmail;
    if (!/^\d+$/.test(appId)) {
      console.error(`${prefix}: usage: node asc-api.mjs ensure-standing-testers <appleId> [buildVersion]`);
      process.exit(2);
    }
    // An empty list must not stop the build from reaching the external group:
    // there are just no testers to add.  Warn loudly (exit 3 at the end) and
    // carry on with the group, the build assignment and the review submission.
    const emptyList = !emails.length;
    const bad = emails.filter((e) => !EMAIL_RE.test(e));
    if (bad.length) {
      console.error(`${prefix}: ASC_STANDING_TESTERS has ${bad.length} malformed entr${bad.length === 1 ? "y" : "ies"}; nothing changed`);
      process.exit(2);
    }
    if (emails.length > 5) {
      console.error(`${prefix}: ASC_STANDING_TESTERS lists ${emails.length} emails; the standing list is three.  Refusing to invite`);
      process.exit(2);
    }
    const rows = ascRows;
    const errText = ascErrorText;
    let warnings = 0;
    const warn = (msg) => { warnings += 1; console.error(`${prefix}: WARNING ${msg}`); };
    if (emptyList) {
      warn("ASC_STANDING_TESTERS is empty; no testers will be added. Set the repo secret to the standing tester emails. Still assigning the build to the external group");
    }

    // 1) External beta group: reuse "Public Beta" or the first external group;
    //    create a private "Public Beta" (public link off) only when none exists.
    const groupsRes = await api("GET", `/v1/apps/${appId}/betaGroups?limit=200&fields[betaGroups]=name,isInternalGroup,publicLinkEnabled`);
    if (!groupsRes.ok) {
      console.error(`${prefix}: beta group list failed (${errText(groupsRes)})`);
      process.exit(3);
    }
    const external = rows(groupsRes).filter((g) => g.attributes?.isInternalGroup === false);
    let group = external.find((g) => g.attributes?.name === "Public Beta") || external[0];
    if (group) {
      console.error(`${prefix}: reusing external group "${group.attributes?.name}" id=${group.id} publicLink=${group.attributes?.publicLinkEnabled ? "on" : "off"}`);
    } else {
      const created = await api("POST", "/v1/betaGroups", JSON.stringify({
        data: {
          type: "betaGroups",
          attributes: { name: "Public Beta" },
          relationships: { app: { data: { type: "apps", id: appId } } }
        }
      }));
      if (!created.ok) {
        console.error(`${prefix}: could not create external group "Public Beta" (${errText(created)})`);
        process.exit(3);
      }
      group = created.parsed.data;
      console.error(`${prefix}: created external group "Public Beta" id=${group.id} (public link off)`);
    }

    // 2) Testers: add each standing email to the group, reusing tester records.
    const inGroupRes = await ascAllRows({ api, url: `/v1/betaGroups/${group.id}/betaTesters?limit=200&fields[betaTesters]=email` });
    if (!inGroupRes.ok) {
      warn(`could not list testers in group "${group.attributes?.name}" (${inGroupRes.error}); not re-adding anyone`);
      process.exit(3);
    }
    const inGroup = new Set(inGroupRes.rows.map((t) => String(t.attributes?.email || "").toLowerCase()));
    for (const email of emails) {
      if (inGroup.has(email)) {
        console.error(`${prefix}: ${mask(email)} already in group`);
        continue;
      }
      const added = await addTesterToGroup({ api, appId, groupId: group.id, email, createFirst: true });
      const res = added.res;
      const existing = added.existing;
      if (res.ok || res.status === 204) {
        console.error(`${prefix}: added ${mask(email)} to group (${existing ? "existing tester" : "new tester"})`);
      } else {
        warn(`could not add ${mask(email)} to group (${errText(res)})`);
      }
    }

    // 2b) Internal group: NOT created here.  Owner directive 2026-10-18/19:
    //     public external testing only, so a ship must not re-create the
    //     internal "Internal Testers" group.  ensureInternalTesterGroup
    //     stays available for flows that need an internal group on purpose.

    // 2c) Internal groups that DO exist: delete them.  Owner directive
    //     2026-10-18 ("delete internal group if that isn't problem to do")
    //     made automatic 2026-10-19 ("do the same for all other apps too and
    //     make that automatic").  A group deleted here only ends its access to
    //     the builds; it never deletes the testers from TestFlight.  Failure
    //     to delete warns instead of failing the sync.
    await deleteInternalGroups({
      api,
      appId,
      log: (m) => console.error(`${prefix}: ${m}`),
      warn
    });

    // 3) Build: the given CFBundleVersion, else the newest upload.
    const buildQuery = wantBuild
      ? `/v1/builds?filter[app]=${appId}&filter[version]=${encodeURIComponent(wantBuild)}&limit=5`
      : `/v1/builds?filter[app]=${appId}&sort=-uploadedDate&limit=1`;
    const buildRes = await api("GET", buildQuery);
    const build = rows(buildRes)[0];
    if (!build) {
      warn(`no build found for app ${appId}${wantBuild ? ` version ${wantBuild}` : ""} (${buildRes.ok ? "empty" : errText(buildRes)})`);
      process.exit(3);
    }
    const buildLabel = `build ${build.attributes?.version} id=${build.id}`;
    if (build.attributes?.processingState !== "VALID") {
      warn(`${buildLabel} processingState=${build.attributes?.processingState}; not distributing yet`);
      process.exit(3);
    }
    const link = await api("POST", `/v1/betaGroups/${group.id}/relationships/builds`,
      JSON.stringify({ data: [{ type: "builds", id: build.id }] }));
    if (link.ok || link.status === 204) {
      console.error(`${prefix}: ${buildLabel} assigned to group "${group.attributes?.name}"`);
      // Independently verify the assignment took: Apple forbids reading a
      // build's betaGroups (403 FORBIDDEN_ERROR, observed 2026-10-26), so read
      // the group's builds (documented GET /v1/betaGroups/{id}/builds).
      const inGroup = await ascAllRows({ api, url: `/v1/betaGroups/${group.id}/builds?limit=200&fields[builds]=version` });
      if (!inGroup.ok) {
        warn(`could not verify ${buildLabel} in group "${group.attributes?.name}" (${inGroup.error}); the assignment POST already succeeded`);
      } else if (inGroup.rows.some((b) => b.id === build.id)) {
        console.error(`${prefix}: verified ${buildLabel} is in group "${group.attributes?.name}"`);
      } else {
        warn(`${buildLabel} is not in group "${group.attributes?.name}" after a successful assignment POST; external testers cannot see it`);
      }
    } else {
      warn(`could not assign ${buildLabel} to group (${errText(link)})`);
    }

    // 4) Beta App Review: external testers only get a build Apple approved.
    const detail = await api("GET", `/v1/builds/${build.id}/buildBetaDetail`);
    if (!detail.ok) {
      warn(`could not read buildBetaDetail for ${buildLabel} (${errText(detail)}); Beta App Review submission skipped`);
      process.exit(3);
    }
    const ext = detail.parsed?.data?.attributes?.externalBuildState || "unknown";
    console.error(`${prefix}: ${buildLabel} externalBuildState=${ext}`);
    if (ext === "READY_FOR_BETA_SUBMISSION") {
      const sub = await api("POST", "/v1/betaAppReviewSubmissions", JSON.stringify({
        data: { type: "betaAppReviewSubmissions", relationships: { build: { data: { type: "builds", id: build.id } } } }
      }));
      if (sub.ok) {
        console.error(`${prefix}: submitted ${buildLabel} for Beta App Review; testers are notified when Apple approves`);
      } else {
        const errs = (sub.parsed?.errors || []).map((e) => `${e.code || ""}: ${e.detail || e.title || ""}`).join(" | ");
        warn(`Beta App Review submission failed (HTTP ${sub.status}) ${errs}.  Fill the TestFlight Test Information (beta app description, feedback email, review contact) in App Store Connect for app ${appId}`);
      }
    } else if (["BETA_REJECTED", "MISSING_EXPORT_COMPLIANCE", "PROCESSING_EXCEPTION", "EXPIRED"].includes(ext)) {
      warn(`${buildLabel} cannot reach external testers (externalBuildState=${ext})`);
    }

    console.error(`${prefix}: done (${emails.length} standing tester(s), ${warnings} warning(s))`);
    process.exit(warnings ? 3 : 0);
  }

  if (method === "ensure-tf-ready") {
    const bundleId = path;
    const wantBuildVersion = body;
    const wantMarketing = arg4;
    const appleIdHint = String(arg5 || process.env.ASC_APPLE_ID || "").trim();
    if (!bundleId || !wantBuildVersion) {
      console.error("Usage: node asc-api.mjs ensure-tf-ready <bundleId> <buildVersion> [marketingVersion] [appleId]");
      console.error("  <buildVersion> is CFBundleVersion (CURRENT_PROJECT_VERSION) of the build");
      console.error("  this run uploaded. It is required: without it there is no way to tell the");
      console.error("  new build from the previous ship, and ASC has no record of the new build");
      console.error("  for the first minutes after upload.");
      process.exit(2);
    }

    const totalTimeoutSec = (() => {
      const raw = process.env.IOS_TF_READY_TIMEOUT_SEC;
      const n = raw ? parseInt(raw, 10) : NaN;
      return Number.isFinite(n) && n > 0 ? n : 900;
    })();
    const deadline = Date.now() + totalTimeoutSec * 1000;
    const POLL_MS = 15000;
    const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

    const { appId, appsStatus } = await resolveAscAppId(bundleId, appleIdHint, "ensure-tf-ready");
    if (!appId) {
      console.error(`ensure-tf-ready: app not found for bundle (HTTP ${appsStatus})`);
      process.exit(2);
    }

    // ---- Phase A: discovery. Poll until the uploaded build has an ASC record.
    let query = `/v1/builds?filter[app]=${appId}&filter[version]=${encodeURIComponent(wantBuildVersion)}`;
    if (wantMarketing) {
      query += `&filter[preReleaseVersion.version]=${encodeURIComponent(wantMarketing)}`;
    }
    query += "&limit=2&include=buildBetaDetail,preReleaseVersion";

    let build = null;
    let attempt = 0;
    let transientErrors = 0;
    while (Date.now() < deadline) {
      attempt++;
      const res = await api("GET", query);
      if (!res.ok) {
        // A rate-limit or a 5xx is exactly what a ~60-poll loop against a
        // third-party API should expect, and the whole export-compliance fix
        // hangs off this loop -- so one transient blip must not abandon it.
        // Genuine client errors (400/401/403/404) still fail fast.
        if (res.status === 429 || res.status >= 500) {
          transientErrors++;
          console.error(`ensure-tf-ready: discovery query transient HTTP ${res.status} (attempt ${attempt}); retrying`);
          await sleep(POLL_MS);
          continue;
        }
        console.error(`ensure-tf-ready: discovery query failed (HTTP ${res.status})`);
        process.exit(2);
      }
      const rows = res.parsed.data || [];
      if (rows.length > 1) {
        console.error(`ensure-tf-ready: ${rows.length} builds match version ${wantBuildVersion} -- ambiguous, refusing to guess`);
        process.exit(2);
      }
      if (rows.length === 1) {
        build = rows[0];
        build.__included = res.parsed.included || [];
        console.error(`ensure-tf-ready: discovered build ${wantBuildVersion} after ${attempt} attempt(s)`);
        break;
      }
      console.error(`ensure-tf-ready: build ${wantBuildVersion} not visible yet (attempt ${attempt}); waiting`);
      await sleep(POLL_MS);
    }

    if (!build) {
      // Name what IS present, so the log answers "then what did ASC have?".
      let newest = "unknown";
      try {
        const probe = await api("GET", `/v1/builds?filter[app]=${appId}&sort=-uploadedDate&limit=1`);
        newest = probe.parsed?.data?.[0]?.attributes?.version || "none";
      } catch { /* diagnostic only */ }
      console.error(
        `ensure-tf-ready: build version ${wantBuildVersion} never appeared for ${bundleId} within ${totalTimeoutSec}s; ` +
        `newest present is ${newest}. Export compliance was NOT declared on the build this run uploaded.` +
        (transientErrors ? ` (${transientErrors} transient API error(s) during discovery)` : "")
      );
      console.log(JSON.stringify({
        ok: false, wanted: wantBuildVersion, newestPresent: newest,
        discoveryTimedOut: true, transientErrors
      }));
      process.exit(4);
    }

    const buildId = build.id;
    const version = build.attributes?.version;
    const enc = build.attributes?.usesNonExemptEncryption;
    const beta = (build.__included || []).find((x) => x.type === "buildBetaDetails")?.attributes || {};
    console.error(`ensure-tf-ready: build=${version} id=${buildId} enc=${enc} internal=${beta.internalBuildState || "unknown"}`);

    // ---- Phase B: export compliance, on the DISCOVERED build.
    if (enc !== false) {
      const patch = await api("PATCH", `/v1/builds/${buildId}`, JSON.stringify({
        data: { type: "builds", id: buildId, attributes: { usesNonExemptEncryption: false } }
      }));
      if (!patch.ok) {
        console.error(`ensure-tf-ready: compliance patch failed HTTP ${patch.status}`);
        process.exit(2);
      }
      console.error("ensure-tf-ready: declared usesNonExemptEncryption=false");
    }

    // ---- Phase B2: TestFlight "What to Test". Before the readiness wait, so a
    // Phase C timeout cannot lose the notes. Never fails the caller.
    try {
      await setWhatToTest({ api, buildId, appId, marketing: wantMarketing });
    } catch (err) {
      console.error(`ensure-tf-ready: release-notes step failed (non-fatal): ${err && err.message ? err.message : err}`);
    }

    // ---- Phase C: readiness, drawing from the same overall deadline. Always
    // polls at least once: if discovery consumed nearly the whole budget, a
    // zero-poll "timed out" line would be misleading, and by this point the
    // compliance PATCH (the part that actually matters) has already landed.
    let pollNo = 0;
    while (pollNo === 0 || Date.now() < deadline) {
      pollNo++;
      const again = await api("GET", `/v1/builds/${buildId}?include=buildBetaDetail`);
      const evidence = readExactBuildBetaDetail(again, buildId);
      if (evidence.error) {
        console.error(`ensure-tf-ready: ${evidence.error}`);
        console.log(JSON.stringify({ ok: false, buildId, version, externalInstallPath: null }));
        process.exit(6);
      }
      if (evidence.processing) {
        await sleep(POLL_MS);
        continue;
      }
      const { attrs, detail } = evidence;
      const state = detail.internalBuildState || "";
      const externalState = detail.externalBuildState || "";
      console.error(`ensure-tf-ready: poll ${pollNo} enc=${attrs.usesNonExemptEncryption} internal=${state} external=${externalState || "unknown"}`);
      const readiness = await exactExternalReadiness({ api, appId, buildId, attrs, externalState });
      console.error(`ensure-tf-ready: ${readiness.reason}`);
      console.log(JSON.stringify({
        ok: readiness.rc === 0,
        buildId,
        version,
        internalBuildState: state,
        externalBuildState: externalState || null,
        externalGroupId: readiness.groupId || null,
        usesNonExemptEncryption: attrs.usesNonExemptEncryption,
        externalInstallPath: readiness.rc === 6 ? null : readiness.rc === 0
      }));
      process.exit(readiness.rc);
    }
    console.error("ensure-tf-ready: timed out waiting for IN_BETA_TESTING (upload may still be processing)");
    console.log(JSON.stringify({ ok: false, buildId, version, timedOut: true }));
    process.exit(3);
  }

  const url = path.startsWith("http") ? path : `https://api.appstoreconnect.apple.com${path}`;
  const res = await fetch(url, {
    method,
    headers: {
      Authorization: `Bearer ${token}`,
      "Content-Type": "application/json"
    },
    body: body ? body : undefined
  });
  const text = await res.text();
  console.error(`HTTP ${res.status}`);
  console.log(text);
  if (!res.ok) process.exit(2);
}

// Run only when invoked as a script, so a test can import the helpers above.
if (process.argv[1] && import.meta.url === pathToFileURL(realpathSync(process.argv[1])).href) {
  main().catch((err) => {
    console.error(String(err && err.stack ? err.stack : err));
    process.exit(1);
  });
}
