import assert from "node:assert/strict";
import { mkdtempSync, readFileSync, writeFileSync, rmSync, chmodSync, existsSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import { spawnSync } from "node:child_process";
import test from "node:test";

const ROOT = join(dirname(fileURLToPath(import.meta.url)), "..", "..");
const SCRIPT = join(ROOT, "scripts/ios-fleet/publish-ios-versions.sh");

const FLEET = {
  schemaVersion: 1,
  updatedAt: "2026-08-24T07:44:52Z",
  apps: {
    "com.socratictrade.ios": {
      displayName: "Socratic-Trade",
      marketingVersion: "1.0.68",
      appleId: 1111111111,
    },
    "trade.congress.ios": {
      displayName: "Congress.Trade",
      marketingVersion: "1.0.80",
      appleId: 1111111112,
    },
    "net.dealdex": {
      marketingVersion: "1.0.2",
      build: "202608230250",
      appleId: 1111111113,
      displayName: "DealDex",
    },
  },
};

function run(args, env = {}, script = SCRIPT) {
  // Both fixture paths are children of a file, so the installed helpers cannot run.
  return spawnSync("bash", [script, ...args], {
    encoding: "utf8",
    env: {
      ...process.env,
      FLEET_ICON_AUDIT: "off",
      FLEET_INFISICAL_READER: join(SCRIPT, "fixture-reader"),
      FLEET_SHEET_SYNC: join(SCRIPT, "fixture-sheet-sync"),
      GH_TOKEN: "",
      GITHUB_TOKEN: "",
      ...env,
    },
  });
}

function fixture(name, doc) {
  const dir = mkdtempSync(join(tmpdir(), name));
  const base = join(dir, "remote.json");
  const out = join(dir, "out.json");
  writeFileSync(base, JSON.stringify(doc, null, 2) + "\n");
  return { dir, base, out };
}

test("merge onto a multi-app remote keeps every sibling", () => {
  const { dir, base, out } = fixture("afc-ios-versions-", FLEET);
  const res = run([
    "--bundle-id",
    "com.socratictrade.ios",
    "--version",
    "1.0.69",
    "--build",
    "202608250045",
    "--apple-id",
    "1111111111",
    "--display-name",
    "Socratic-Trade",
    "--base-json",
    base,
    "--out-json",
    out,
    "--skip-push",
    "--skip-local-write",
  ]);
  assert.equal(res.status, 0, res.stderr || res.stdout);
  const merged = JSON.parse(readFileSync(out, "utf8"));
  assert.deepEqual(Object.keys(merged.apps).sort(), Object.keys(FLEET.apps).sort());
  assert.equal(merged.apps["com.socratictrade.ios"].marketingVersion, "1.0.69");
  assert.equal(merged.apps["com.socratictrade.ios"].build, "202608250045");
  assert.equal(merged.apps["net.dealdex"].marketingVersion, "1.0.2");
  assert.equal(merged.apps["trade.congress.ios"].marketingVersion, "1.0.80");
  rmSync(dir, { recursive: true, force: true });
});

test("empty base is refused so a missing local file cannot wipe the fleet", () => {
  const { dir, base, out } = fixture("afc-ios-versions-empty-", { schemaVersion: 1, apps: {} });
  const res = run([
    "--bundle-id",
    "com.socratictrade.ios",
    "--version",
    "1.0.69",
    "--base-json",
    base,
    "--out-json",
    out,
    "--skip-push",
    "--skip-local-write",
  ]);
  assert.notEqual(res.status, 0);
  assert.match(res.stderr, /no apps|refusing/i);
  rmSync(dir, { recursive: true, force: true });
});

test("the merge keeps the manifest's own schemaVersion", () => {
  const { dir, base, out } = fixture("afc-ios-versions-schema-", { ...FLEET, schemaVersion: 2 });
  const res = run(["--bundle-id", "com.socratictrade.ios", "--version", "1.0.69", "--base-json", base, "--out-json", out, "--skip-push", "--skip-local-write"]);
  assert.equal(res.status, 0, res.stderr || res.stdout);
  assert.equal(JSON.parse(readFileSync(out, "utf8")).schemaVersion, 2);
  rmSync(dir, { recursive: true, force: true });
});

test("a single-app base stays a single-app document", () => {
  const { dir, base, out } = fixture("afc-ios-versions-one-app-", {
    schemaVersion: 1,
    apps: { "com.socratictrade.ios": { marketingVersion: "1.0.68" } },
  });
  const res = run([
    "--bundle-id",
    "com.socratictrade.ios",
    "--version",
    "1.0.69",
    "--base-json",
    base,
    "--out-json",
    out,
    "--skip-push",
    "--skip-local-write",
  ]);
  // A single-app base is a one-app remote, so one app stays one app:  the
  // refusal is about the merged document shrinking a multi-app remote.
  assert.equal(res.status, 0, res.stderr || res.stdout);
  const merged = JSON.parse(readFileSync(out, "utf8"));
  assert.deepEqual(Object.keys(merged.apps), ["com.socratictrade.ios"]);
  rmSync(dir, { recursive: true, force: true });
});

test("a version and build the remote already records is a no-op", () => {
  const doc = JSON.parse(JSON.stringify(FLEET));
  doc.apps["com.socratictrade.ios"].build = "202608250045";
  const { dir, base } = fixture("afc-ios-versions-noop-", doc);
  const res = run(
    [
      "--bundle-id",
      "com.socratictrade.ios",
      "--version",
      "1.0.68",
      "--build",
      "202608250045",
      "--base-json",
      base,
      "--skip-local-write",
    ],
    { GH_TOKEN: "", GITHUB_TOKEN: "" },
  );
  // The check runs before the credential is resolved, so a ship with nothing
  // to publish needs no token, reaches no network, and leaves no pull request.
  assert.equal(res.status, 0, res.stderr || res.stdout);
  assert.match(res.stdout, /already recorded/);
  assert.doesNotMatch(res.stdout, /pull/);
  rmSync(dir, { recursive: true, force: true });
});

test("the same version with a new build is NOT a no-op", () => {
  const doc = JSON.parse(JSON.stringify(FLEET));
  doc.apps["com.socratictrade.ios"].build = "202608250045";
  const { dir, base } = fixture("afc-ios-versions-newbuild-", doc);
  const res = run(
    [
      "--bundle-id",
      "com.socratictrade.ios",
      "--version",
      "1.0.68",
      "--build",
      "202608259999",
      "--base-json",
      base,
      "--skip-local-write",
    ],
    { GH_TOKEN: "", GITHUB_TOKEN: "ghs_notarealtoken" },
  );
  // It got past the no-op check and reached the credential, which is refused.
  assert.notEqual(res.status, 0);
  assert.match(res.stderr, /GITHUB_TOKEN cannot write to/);
  rmSync(dir, { recursive: true, force: true });
});

test("the publish never writes to the default branch", () => {
  const src = readFileSync(SCRIPT, "utf8");
  // Every contents write names the publish branch, so no write can land on
  // the default branch:  a ruleset with required status checks refuses that.
  const putCount = (src.match(/--method PUT/g) || []).length;
  const branchCount = (src.match(/-f branch="\$\{PR_BRANCH\}"/g) || []).length;
  assert.ok(putCount >= 1, "the script writes the document with a contents PUT");
  assert.equal(putCount, branchCount, "every contents write names the publish branch");
  assert.match(src, /git\/refs\/heads\//);
  assert.match(src, /--method POST\s+"repos\/\$\{REPO\}\/pulls"/);
  assert.match(src, /repos\/\$\{REPO\}\/pulls\?head=/);
});

test("the publish refuses the workflow's own read-only GITHUB_TOKEN", () => {
  const src = readFileSync(SCRIPT, "utf8");
  assert.match(src, /GITHUB_TOKEN cannot write to/);
  const { dir, base } = fixture("afc-ios-versions-token-", FLEET);
  const res = run(
    ["--bundle-id", "com.socratictrade.ios", "--version", "1.0.69", "--base-json", base, "--skip-local-write"],
    { GITHUB_TOKEN: "ghs_notarealtoken", GH_TOKEN: "" },
  );
  assert.notEqual(res.status, 0);
  assert.match(res.stderr, /GITHUB_TOKEN cannot write to/);
  rmSync(dir, { recursive: true, force: true });
});

test("the publish reads the live remote and refuses an empty apps map", () => {
  const src = readFileSync(SCRIPT, "utf8");
  assert.match(src, /fetch_remote_json/);
  assert.match(src, /refusing to seed from the local snapshot/);
  assert.match(src, /--skip-push/);
  assert.doesNotMatch(src, /data = \{"schemaVersion": 1, "apps": \{\}\}/);
});

test("the published document keeps exactly one trailing newline", () => {
  const { dir, base, out } = fixture("afc-ios-versions-newline-", FLEET);
  const res = run([
    "--bundle-id",
    "com.socratictrade.ios",
    "--version",
    "1.0.69",
    "--build",
    "202608250045",
    "--base-json",
    base,
    "--out-json",
    out,
    "--skip-push",
    "--skip-local-write",
  ]);
  assert.equal(res.status, 0, res.stderr || res.stdout);
  // The merge runs inside a command substitution, and a command substitution
  // strips trailing newlines.  The write has to put one back, or the file
  // lands in the repository without its final newline and every later commit
  // shows a spurious "no newline at end of file" line.
  const raw = readFileSync(out, "utf8");
  assert.ok(raw.endsWith("\n"), "the manifest must end with a newline");
  assert.ok(!raw.endsWith("\n\n"), "the manifest must end with exactly one newline");
  rmSync(dir, { recursive: true, force: true });
});

test("the manifest target is the org repository the apps read", () => {
  const src = readFileSync(SCRIPT, "utf8");
  assert.match(src, /Simple-With-Us\/AI-Fleet-Coordinator/);
  assert.match(src, /site\/ios-versions\.json/);
});

// ---- stubbed gh: a small fake GitHub, so the publish path runs without a network ----

const FAKE_GH = `#!/usr/bin/env python3
import base64, hashlib, json, os, sys
D = os.environ["FAKE_GH_DIR"]
S = json.load(open(D + "/state.json"))
args = sys.argv[1:]
line = " ".join(args)
open(D + "/calls.log", "a").write("gh " + line + "\\n")
def save():
    json.dump(S, open(D + "/state.json", "w"))
def blob(doc):
    return hashlib.md5(json.dumps(doc, sort_keys=True).encode()).hexdigest()
def tsv(doc):
    # The real contents API: base64 wrapped every 60 characters with newlines,
    # which is what broke the old --jq '@tsv' read.  A --jq filter on this
    # call is refused so the script has to parse the raw response.
    if "--jq" in args: sys.exit(1)
    b64 = base64.b64encode((json.dumps(doc, indent=2) + "\\n").encode()).decode()
    wrapped = "\\n".join(b64[i:i + 60] for i in range(0, len(b64), 60)) + "\\n"
    print(json.dumps({"sha": blob(doc), "encoding": "base64", "content": wrapped}))
def opt(name):
    return args[args.index(name) + 1] if name in args else None
def flag(name):
    return opt(name)
if args[0] == "pr":
    sys.exit(1 if S.get("mergeFail") else 0)
path = next((a for a in args if a.startswith("repos/")), "")
method = opt("--method") or "GET"
br = S["branch"]
if "/contents/" in path:
    ref = path.split("ref=")[-1] if "ref=" in path else None
    if method == "PUT":
        if S.get("race") and not S.get("raced"):
            S["raced"] = True
            br["doc"]["apps"]["raced.app"] = {"marketingVersion": "9.9.9"}
            br["ahead"] += 1
            br["sha"] += "-raced"
            save(); sys.exit(1)
        if opt("-f") is None: sys.exit(1)
        fields = {}
        i = 0
        while i < len(args):
            if args[i] == "-f":
                k, v = args[i + 1].split("=", 1); fields[k] = v; i += 2
            else: i += 1
        if fields.get("sha") != blob(br["doc"]): save(); sys.exit(1)
        br["doc"] = json.loads(base64.b64decode(fields["content"]))
        br["ahead"] += 1
        br["sha"] += "-published"
        save(); sys.exit(0)
    if ref in ("main", S["main"]["sha"]): tsv(S["main"]["doc"])
    elif ref == "mbsha": tsv(br["mbDoc"])
    elif br and ref in (S["branchName"], br["sha"]): tsv(br["doc"])
    else: sys.exit(1)
elif "/git/ref/heads/" in path:
    name = path.split("/git/ref/heads/")[-1]
    if name == "main":
        if S.get("liveAdvance") and S["main"]["sha"] == "m1":
            S["main"] = {"doc": S["liveAdvance"], "sha": "m2"}
            save()
        print(S["main"]["sha"])
    elif br and name == S["branchName"]: print(br["sha"])
    else: sys.exit(1)
elif "/compare/" in path:
    if "[.ahead_by, .behind_by, .merge_base_commit.sha]" in line:
        if path.split("/compare/")[-1] != S["main"]["sha"] + "..." + br["sha"]: sys.exit(1)
        print(str(br["ahead"]) + "\\t" + str(br["behind"]) + "\\tmbsha")
    elif "merge_base_commit" in line: print("mbsha")
    else: print(str(br["ahead"]) + "\\t" + str(br["behind"]))
elif "/git/refs/heads/" in path and method == "PATCH":
    destination = next((arg[4:] for arg in args if arg.startswith("sha=")), None)
    if br is None or not destination or destination not in (S["main"]["sha"], S.get("mergeSha")):
        sys.exit("invalid ref destination")
    if S.get("refRace") and not S.get("refRaced"):
        S["refRaced"] = True
        br["doc"]["apps"]["raced.app"] = {"marketingVersion": "9.9.9"}
        br["ahead"] += 1
        br["sha"] += "-raced"
        save()
    if destination == S["main"]["sha"]:
        if br["ahead"] and "force=true" not in line: sys.exit(1)
        br["doc"] = S["main"]["doc"]
        br["sha"] = destination
        br["ahead"] = 0
    else:
        if S.get("mergeParents") != [br["sha"], S["main"]["sha"]]: sys.exit(1)
        br["doc"] = S["treeDoc"]
        br["sha"] = destination
        S["merged"] = True
    br["behind"] = 0
    save()
elif "/git/refs" in path and method == "POST":
    S["branch"] = {"doc": S["main"]["doc"], "ahead": 0, "behind": 0, "mbDoc": S["main"]["doc"], "sha": S["main"]["sha"]}; save()
elif "/git/commits/" in path: print("tree1")
elif path.endswith("/git/trees"):
    body = json.loads(sys.stdin.read()); S["treeDoc"] = json.loads(body["tree"][0]["content"]); save(); print("tree2")
elif path.endswith("/git/commits") and method == "POST":
    commit_error = "invalid commit payload: expected a message, created tree, and exactly two non-empty parent SHAs"
    try:
        payload = json.load(sys.stdin)
    except json.JSONDecodeError:
        sys.exit(commit_error)
    if not isinstance(payload, dict) or set(payload) != {"message", "tree", "parents"}:
        sys.exit(commit_error)
    message, tree, parents = payload["message"], payload["tree"], payload["parents"]
    if (not isinstance(message, str) or not message.strip()
            or tree != "tree2" or "treeDoc" not in S
            or not isinstance(parents, list) or len(parents) != 2
            or not all(isinstance(parent, str) and parent.strip() for parent in parents)):
        sys.exit(commit_error)
    S["mergeParents"] = parents
    S["mergeSha"] = "commit2"
    save()
    print(S["mergeSha"])
elif "/pulls?head=" in path:
    if S.get("prListFail"): sys.exit(1)
    print(json.dumps([{"number": 1}] if S.get("prOpen") else []))
elif path.endswith("/pulls") and method == "POST":
    S["prOpen"] = True; save(); print("https://github.com/Simple-With-Us/AI-Fleet-Coordinator/pull/1")
sys.exit(0)
`;

function stubDir(opts = {}) {
  const dir = mkdtempSync(join(tmpdir(), "afc-ios-stub-"));
  const main = opts.live || FLEET;
  const state = {
    main: { doc: main, sha: "m1" },
    branchName: "ios-versions-publish/fleet",
    branch: opts.branch
      ? { ahead: 1, behind: 0, mbDoc: main, sha: "b1", ...opts.branch }
      : null,
    prOpen: opts.prOpen ?? Boolean(opts.branch),
    prListFail: Boolean(opts.prListFail),
    liveAdvance: opts.liveAdvance,
    mergeFail: Boolean(opts.mergeFail),
    race: Boolean(opts.race),
    refRace: Boolean(opts.refRace),
  };
  writeFileSync(join(dir, "state.json"), JSON.stringify(state));
  writeFileSync(join(dir, "gh"), FAKE_GH);
  chmodSync(join(dir, "gh"), 0o755);
  return dir;
}

const stateOf = (stub) => JSON.parse(readFileSync(join(stub, "state.json"), "utf8"));
const callsOf = (stub) => readFileSync(join(stub, "calls.log"), "utf8");

test("fake GitHub rejects malformed commit payloads and unknown ref destinations without saving", (t) => {
  const stub = stubDir({ branch: { doc: FLEET }, refRace: true });
  t.after(() => rmSync(stub, { recursive: true, force: true }));
  const repo = "repos/Simple-With-Us/AI-Fleet-Coordinator";
  const api = (method, path, args, input) => spawnSync(
    join(stub, "gh"),
    ["api", "--method", method, repo + path, ...args],
    { encoding: "utf8", input, env: { PATH: process.env.PATH, FAKE_GH_DIR: stub } },
  );
  const commit = { message: "Merge fixture manifests", tree: "tree2", parents: ["b1", "m1"] };
  const makeCommit = (payload) => api("POST", "/git/commits", ["--input", "-"], payload);
  const updateRef = (args) => api("PATCH", "/git/refs/heads/ios-versions-publish/fleet", args);

  const createdTree = api("POST", "/git/trees", ["--input", "-"],
    JSON.stringify({ tree: [{ content: JSON.stringify(FLEET) }] }));
  assert.equal(createdTree.status, 0, createdTree.stderr);
  const beforeCommit = stateOf(stub);
  for (const invalid of [null, [], { ...commit, message: "" }, { ...commit, tree: "unknown" },
    { ...commit, parents: ["b1"] }, { ...commit, parents: ["b1", ""] },
    { ...commit, parents: ["b1", 42] }]) {
    const result = makeCommit(JSON.stringify(invalid));
    assert.notEqual(result.status, 0);
    assert.match(result.stderr, /invalid commit payload/);
    assert.deepEqual(stateOf(stub), beforeCommit);
  }
  const uncreated = updateRef(["-f", "sha=commit2"]);
  assert.notEqual(uncreated.status, 0);
  assert.match(uncreated.stderr, /invalid ref destination/);
  assert.deepEqual(stateOf(stub), beforeCommit);

  const createdCommit = makeCommit(JSON.stringify(commit));
  assert.equal(createdCommit.status, 0, createdCommit.stderr);
  assert.equal(createdCommit.stdout.trim(), "commit2");
  const beforeRef = stateOf(stub);
  for (const args of [[], ["-f", "sha="], ["-f", "sha=unknown"]]) {
    const result = updateRef(args);
    assert.notEqual(result.status, 0);
    assert.match(result.stderr, /invalid ref destination/);
    assert.deepEqual(stateOf(stub), beforeRef);
  }
});

function publish(stub, extra = [], env = {}) {
  return run(
    ["--bundle-id", "com.socratictrade.ios", "--version", "1.0.69", "--skip-local-write", ...extra],
    { PATH: `${stub}:${process.env.PATH}`, FAKE_GH_DIR: stub, GH_TOKEN: "ghp_notarealtoken", GITHUB_TOKEN: "", ...env },
  );
}

test("a failed pull request lookup leaves the branch available for a later publish", (t) => {
  const stub = stubDir({ prListFail: true });
  t.after(() => rmSync(stub, { recursive: true, force: true }));

  const unavailable = publish(stub);
  assert.notEqual(unavailable.status, 0);
  assert.match(unavailable.stderr, /could not list open pull requests/);
  assert.doesNotMatch(callsOf(stub), /method POST .*\/pulls |gh pr merge/);
  const pending = stateOf(stub);
  assert.equal(pending.prOpen, false);
  assert.equal(pending.branch.doc.apps["com.socratictrade.ios"].marketingVersion, "1.0.69");

  writeFileSync(join(stub, "state.json"), JSON.stringify({ ...pending, prListFail: false }));
  const recovered = publish(stub);
  assert.equal(recovered.status, 0, recovered.stderr || recovered.stdout);
  assert.equal(stateOf(stub).prOpen, true);
  assert.equal(callsOf(stub).match(/method POST .*\/pulls /g)?.length, 1);
});

test("a failed auto-merge arm exits nonzero after the pull request exists", () => {
  const stub = stubDir({ mergeFail: true });
  const res = publish(stub);
  assert.notEqual(res.status, 0);
  assert.match(res.stdout, /version-manifest-pr https:\/\/github.com/);
  assert.match(res.stderr, /auto-merge could not be armed/);
  rmSync(stub, { recursive: true, force: true });
});

test("a first publish creates the shared branch and lands the bump on it", () => {
  const stub = stubDir();
  const res = publish(stub);
  assert.equal(res.status, 0, res.stderr || res.stdout);
  assert.match(res.stdout, /auto-merge armed/);
  const st = stateOf(stub);
  assert.equal(st.branch.doc.apps["com.socratictrade.ios"].marketingVersion, "1.0.69");
  assert.deepEqual(Object.keys(st.branch.doc.apps).sort(), Object.keys(FLEET.apps).sort());
  rmSync(stub, { recursive: true, force: true });
});

test("a second publish lands on the open shared branch and keeps the pending bump", () => {
  const pending = JSON.parse(JSON.stringify(FLEET));
  pending.apps["net.dealdex"].marketingVersion = "1.0.3";
  const stub = stubDir({ branch: { doc: pending } });
  const res = publish(stub);
  assert.equal(res.status, 0, res.stderr || res.stdout);
  const st = stateOf(stub);
  assert.equal(st.branch.doc.apps["net.dealdex"].marketingVersion, "1.0.3", "pending bump kept");
  assert.equal(st.branch.doc.apps["com.socratictrade.ios"].marketingVersion, "1.0.69", "new bump added");
  assert.doesNotMatch(callsOf(stub), /force=true/, "an ahead branch is never force-moved");
  assert.doesNotMatch(callsOf(stub), /method POST .*\/pulls /, "the open pull request is reused");
  rmSync(stub, { recursive: true, force: true });
});

test("a writer that loses the compare-and-swap re-reads and keeps the other writer's app", () => {
  const stub = stubDir({ branch: { doc: FLEET }, race: true });
  const res = publish(stub);
  assert.equal(res.status, 0, res.stderr || res.stdout);
  assert.match(res.stderr, /moved under this publish/);
  const st = stateOf(stub);
  assert.equal(st.branch.doc.apps["raced.app"].marketingVersion, "9.9.9", "the raced bump survives");
  assert.equal(st.branch.doc.apps["com.socratictrade.ios"].marketingVersion, "1.0.69");
  rmSync(stub, { recursive: true, force: true });
});

test("when the default branch moved, the branch is merged up without a force and keeps both sides", () => {
  const base = FLEET;
  const live = JSON.parse(JSON.stringify(FLEET));
  live.apps["trade.congress.ios"].marketingVersion = "1.0.81";
  live.updatedAt = "2026-08-25T00:00:00Z";
  const pending = JSON.parse(JSON.stringify(FLEET));
  pending.apps["net.dealdex"].marketingVersion = "1.0.3";
  pending.updatedAt = "2026-08-24T09:00:00Z";
  const stub = stubDir({ live, branch: { doc: pending, mbDoc: base, behind: 2 } });
  const res = publish(stub);
  assert.equal(res.status, 0, res.stderr || res.stdout);
  const st = stateOf(stub);
  assert.equal(st.merged, true);
  assert.equal(st.branch.doc.apps["trade.congress.ios"].marketingVersion, "1.0.81", "default branch change kept");
  assert.equal(st.branch.doc.apps["net.dealdex"].marketingVersion, "1.0.3", "pending bump kept");
  assert.equal(st.branch.doc.apps["com.socratictrade.ios"].marketingVersion, "1.0.69");
  assert.doesNotMatch(callsOf(stub), /force=true/);
  rmSync(stub, { recursive: true, force: true });
});

test("a writer racing an ancestor fast-forward keeps its pending update", (t) => {
  const live = structuredClone(FLEET);
  live.apps["trade.congress.ios"].marketingVersion = "1.0.81";
  const stub = stubDir({
    live,
    branch: { doc: FLEET, mbDoc: FLEET, ahead: 0, behind: 1 },
    refRace: true,
  });
  t.after(() => rmSync(stub, { recursive: true, force: true }));

  const res = publish(stub);
  assert.equal(res.status, 0, res.stderr || res.stdout);
  const st = stateOf(stub);
  assert.equal(st.refRaced, true);
  assert.equal(st.merged, true);
  assert.deepEqual(st.mergeParents, ["b1-raced", "m1"]);
  assert.deepEqual(st.branch.doc.apps["raced.app"], { marketingVersion: "9.9.9" });
  assert.deepEqual(st.branch.doc.apps["trade.congress.ios"], live.apps["trade.congress.ios"]);
  assert.doesNotMatch(callsOf(stub), /force=true/);
});

test("a branch that is only behind fast-forwards to the pinned base", (t) => {
  const live = structuredClone(FLEET);
  live.apps["trade.congress.ios"].marketingVersion = "1.0.81";
  const stub = stubDir({ live, branch: { doc: FLEET, ahead: 0, behind: 1 } });
  t.after(() => rmSync(stub, { recursive: true, force: true }));

  const res = publish(stub);
  assert.equal(res.status, 0, res.stderr || res.stdout);
  const st = stateOf(stub);
  assert.deepEqual(st.branch.doc.apps["trade.congress.ios"], live.apps["trade.congress.ios"]);
  assert.match(callsOf(stub), /--method PATCH .*\/git\/refs\/heads\/ios-versions-publish\/fleet -f sha=m1 -F force=false/);
  assert.doesNotMatch(callsOf(stub), /force=true/);
});

function dealDexBuild(build) {
  const doc = structuredClone(FLEET);
  doc.apps["net.dealdex"].build = build;
  return doc;
}

for (const [liveBuild, branchBuild] of [["10", "9"], ["9", "10"]]) {
  test(`live build ${liveBuild} and pending build ${branchBuild} preserve the higher compatible row`, (t) => {
    const live = dealDexBuild(liveBuild);
    live.apps["trade.congress.ios"].marketingVersion = "1.0.81";
    const pending = dealDexBuild(branchBuild);
    pending.apps["pending.app"] = { marketingVersion: "1.0.1" };
    const stub = stubDir({ live, branch: { doc: pending, mbDoc: dealDexBuild("8"), behind: 1 } });
    t.after(() => rmSync(stub, { recursive: true, force: true }));

    const res = publish(stub);
    assert.equal(res.status, 0, res.stderr || res.stdout);
    const { branch, mergeParents } = stateOf(stub);
    assert.deepEqual(branch.doc.apps["net.dealdex"], dealDexBuild("10").apps["net.dealdex"]);
    assert.deepEqual(branch.doc.apps["pending.app"], pending.apps["pending.app"]);
    assert.deepEqual(branch.doc.apps["trade.congress.ios"], live.apps["trade.congress.ios"]);
    assert.equal(branch.doc.apps["com.socratictrade.ios"].marketingVersion, "1.0.69");
    assert.deepEqual(mergeParents, ["b1", "m1"]);
    assert.match(callsOf(stub), /\/compare\/m1\.\.\.b1/);
    assert.match(callsOf(stub), /\/contents\/site\/ios-versions\.json\?ref=b1/);
    assert.doesNotMatch(callsOf(stub), /\/contents\/site\/ios-versions\.json\?ref=ios-versions-publish\/fleet/);
  });
}

test("a stale same-train publish leaves the newer main entry and metadata alone", (t) => {
  const stub = stubDir({ live: dealDexBuild("12") });
  t.after(() => rmSync(stub, { recursive: true, force: true }));

  const res = publish(stub, ["--bundle-id", "net.dealdex", "--version", "1.0.2", "--build", "10", "--display-name", "Old Name"]);
  assert.equal(res.status, 0, res.stderr || res.stdout);
  assert.match(res.stderr, /skipping older net\.dealdex build 10 \(recorded build 12\)/);
  assert.equal(stateOf(stub).branch, null);
  assert.doesNotMatch(callsOf(stub), /--method (PATCH|POST|PUT)/);
});

test("a main advance after initial seeding prevents a stale write", (t) => {
  const stub = stubDir({ live: dealDexBuild("9"), liveAdvance: dealDexBuild("12") });
  t.after(() => rmSync(stub, { recursive: true, force: true }));

  const res = publish(stub, ["--bundle-id", "net.dealdex", "--version", "1.0.2", "--build", "10"]);
  assert.equal(res.status, 0, res.stderr || res.stdout);
  assert.match(res.stderr, /skipping older net\.dealdex build 10 \(recorded build 12\)/);
  assert.match(callsOf(stub), /\/contents\/site\/ios-versions\.json\?ref=m2/);
  assert.equal(stateOf(stub).branch, null);
  assert.doesNotMatch(callsOf(stub), /--method (PATCH|POST|PUT)/);
});

for (const [description, behind] of [["divergent", 1], ["already based", 0]]) {
  test("an already recorded stale build reconciles the " + description + " branch and keeps unrelated pending updates", (t) => {
    const live = dealDexBuild("12");
    const pending = dealDexBuild("9");
    pending.apps["pending.app"] = { marketingVersion: "1.0.1" };
    const stub = stubDir({ live, branch: { doc: pending, mbDoc: dealDexBuild("8"), behind } });
    t.after(() => rmSync(stub, { recursive: true, force: true }));

    const res = publish(stub, ["--bundle-id", "net.dealdex", "--version", "1.0.2", "--build", "10"]);
    assert.equal(res.status, 0, res.stderr || res.stdout);
    const state = stateOf(stub);
    assert.deepEqual(state.main.doc, live);
    assert.deepEqual(state.branch.doc.apps["net.dealdex"], live.apps["net.dealdex"]);
    assert.deepEqual(state.branch.doc.apps["pending.app"], pending.apps["pending.app"]);
    assert.equal(state.prOpen, true);
    const calls = callsOf(stub);
    assert.doesNotMatch(calls, /force=true|--method (?:POST|PATCH) [^\n]*\/pulls(?:\/1)?(?: |$)/m);
    if (behind) {
      assert.deepEqual(state.mergeParents, ["b1", "m1"]);
      assert.match(calls, /--method PATCH [^\n]*\/git\/refs\/heads\/ios-versions-publish\/fleet [^\n]*force=false/);
      assert.doesNotMatch(calls, /--method PUT/);
    } else {
      assert.match(calls, /--method PUT [^\n]*\/contents\/site\/ios-versions\.json/);
    }
  });
}

test("an already recorded stale build creates no pull request after reconciliation clears the pending change", (t) => {
  const live = dealDexBuild("12");
  const stub = stubDir({ live, branch: { doc: dealDexBuild("9"), mbDoc: dealDexBuild("8"), behind: 1 }, prOpen: false });
  t.after(() => rmSync(stub, { recursive: true, force: true }));

  const res = publish(stub, ["--bundle-id", "net.dealdex", "--version", "1.0.2", "--build", "10"]);
  assert.equal(res.status, 0, res.stderr || res.stdout);
  const state = stateOf(stub);
  assert.deepEqual(state.branch.doc, live);
  assert.equal(state.prOpen, false);
  assert.doesNotMatch(callsOf(stub), /--method (?:POST|PATCH) [^\n]*\/pulls(?:\/1)?(?: |$)/m);
});

test("a stale request refuses incompatible pending metadata and preserves a higher pending build", async (t) => {
  for (const [build, conflict] of [["9", true], ["13", false]]) {
    await t.test("pending build " + build, (subtest) => {
      const pending = dealDexBuild(build);
      if (conflict) pending.apps["net.dealdex"].displayName = "Pending Name";
      const stub = stubDir({ live: dealDexBuild("12"), branch: { doc: pending } });
      subtest.after(() => rmSync(stub, { recursive: true, force: true }));

      const res = publish(stub, ["--bundle-id", "net.dealdex", "--version", "1.0.2", "--build", "10"]);
      if (conflict) {
        assert.notEqual(res.status, 0);
        assert.match(res.stderr, /pending .* metadata differs from main/i);
      } else {
        assert.equal(res.status, 0, res.stderr || res.stdout);
      }
      assert.deepEqual(stateOf(stub).branch.doc, pending);
      assert.doesNotMatch(callsOf(stub), /--method (?:PUT|POST|PATCH)/);
    });
  }
});

test("a stale input leaves the newer pending build available for a pull request", (t) => {
  const live = dealDexBuild("9");
  const pending = dealDexBuild("12");
  pending.apps["pending.app"] = { marketingVersion: "1.0.1" };
  const stub = stubDir({ live, branch: { doc: pending }, prOpen: false });
  t.after(() => rmSync(stub, { recursive: true, force: true }));

  const res = publish(stub, ["--bundle-id", "net.dealdex", "--version", "1.0.2", "--build", "10"]);
  assert.equal(res.status, 0, res.stderr || res.stdout);
  assert.match(res.stderr, /skipping older net\.dealdex build 10 \(recorded build 12\)/);
  const st = stateOf(stub);
  assert.deepEqual(st.branch.doc, pending);
  assert.equal(st.prOpen, true);
  assert.doesNotMatch(callsOf(stub), /--method PUT/);
});

test("an app both the branch and the default branch changed differently is refused, nothing written", () => {
  const live = JSON.parse(JSON.stringify(FLEET));
  live.apps["net.dealdex"].marketingVersion = "1.0.9";
  const pending = JSON.parse(JSON.stringify(FLEET));
  pending.apps["net.dealdex"].marketingVersion = "1.0.3";
  const stub = stubDir({ live, branch: { doc: pending, mbDoc: FLEET, behind: 1 } });
  const res = publish(stub);
  assert.notEqual(res.status, 0);
  assert.match(res.stderr, /both the branch and the default branch changed net.dealdex/);
  assert.doesNotMatch(callsOf(stub), /--method PUT/);
  assert.doesNotMatch(callsOf(stub), /force=true/);
  rmSync(stub, { recursive: true, force: true });
});

test("overlapping metadata changes, ambiguous builds, and removals require reconciliation", async (t) => {
  const cases = {
    "changed metadata": (live) => { live.apps["net.dealdex"].displayName = "Different Name"; },
    "legacy build": (live) => { live.apps["net.dealdex"].build = "2.9"; },
    "equal build with different formatting": (live) => { live.apps["net.dealdex"].build = "009"; },
    "default branch removal": (live) => { delete live.apps["net.dealdex"]; },
    "pending branch removal": (_, pending) => { delete pending.apps["net.dealdex"]; },
  };
  for (const [name, change] of Object.entries(cases)) {
    await t.test(name, (subtest) => {
      const live = dealDexBuild("10");
      const pending = dealDexBuild("9");
      change(live, pending);
      const stub = stubDir({ live, branch: { doc: pending, mbDoc: dealDexBuild("8"), behind: 1 } });
      subtest.after(() => rmSync(stub, { recursive: true, force: true }));

      const res = publish(stub);
      assert.notEqual(res.status, 0);
      assert.match(res.stderr, /changed net\.dealdex differently/);
      assert.equal((res.stderr.match(/Reconcile by hand/g) || []).length, 1);
      assert.doesNotMatch(callsOf(stub), /--method (PATCH|POST|PUT)/);
      assert.deepEqual(stateOf(stub).branch.doc, pending);
    });
  }
});

test("a document that drops an app the default branch has is refused before any write", () => {
  const thin = { schemaVersion: 1, apps: { "com.socratictrade.ios": { marketingVersion: "1.0.68" } } };
  const stub = stubDir({ branch: { doc: thin } });
  const res = publish(stub);
  assert.notEqual(res.status, 0);
  assert.match(res.stderr, /drop apps the live remote has/);
  assert.doesNotMatch(callsOf(stub), /--method PUT/);
  rmSync(stub, { recursive: true, force: true });
});

test("there is no local-snapshot fallback when the live manifest cannot be read", () => {
  const stub = mkdtempSync(join(tmpdir(), "afc-ios-stub-"));
  writeFileSync(join(stub, "gh"), "#!/usr/bin/env bash\nexit 1\n");
  chmodSync(join(stub, "gh"), 0o755);
  const res = publish(stub);
  assert.notEqual(res.status, 0);
  assert.match(res.stderr, /could not read the live manifest/);
  rmSync(stub, { recursive: true, force: true });
});

test("a change to the Apple ID or display name is not a no-op", () => {
  const { dir, base } = fixture("afc-ios-versions-meta-", FLEET);
  const res = run(
    ["--bundle-id", "com.socratictrade.ios", "--version", "1.0.68", "--apple-id", "1111111199", "--base-json", base, "--skip-local-write"],
    { GH_TOKEN: "", GITHUB_TOKEN: "ghs_notarealtoken" },
  );
  assert.notEqual(res.status, 0);
  assert.match(res.stderr, /GITHUB_TOKEN cannot write to/);
  rmSync(dir, { recursive: true, force: true });
});

test("the no-op check compares the base as read, even when --out-json is the same file", () => {
  const { dir, base } = fixture("afc-ios-versions-same-", FLEET);
  const res = run(
    ["--bundle-id", "com.socratictrade.ios", "--version", "1.0.69", "--base-json", base, "--out-json", base, "--skip-local-write"],
    { GH_TOKEN: "", GITHUB_TOKEN: "ghs_notarealtoken" },
  );
  assert.notEqual(res.status, 0);
  assert.doesNotMatch(res.stdout, /already recorded/);
  rmSync(dir, { recursive: true, force: true });
});

test("a bare gh login is not a credential; the scoped reader GH_PAT is, or the run fails", () => {
  const { dir, base } = fixture("afc-ios-versions-pat-", FLEET);
  const stub = mkdtempSync(join(tmpdir(), "afc-ios-stub-"));
  // The reader is a Python program:  the helper runs it with `python3 -I`.
  const reader = join(stub, "infisical-scoped.py");
  writeFileSync(reader, "import sys\nsys.exit(4)\n");
  writeFileSync(join(stub, "gh"), "#!/usr/bin/env bash\nexit 0\n");
  chmodSync(join(stub, "gh"), 0o755);
  const res = run(
    ["--bundle-id", "com.socratictrade.ios", "--version", "1.0.69", "--base-json", base, "--skip-local-write"],
    { PATH: `${stub}:${process.env.PATH}`, FLEET_INFISICAL_READER: reader, GH_TOKEN: "", GITHUB_TOKEN: "" },
  );
  assert.notEqual(res.status, 0);
  assert.match(res.stderr, /scoped reader could not return GH_PAT/);
  rmSync(dir, { recursive: true, force: true });
  rmSync(stub, { recursive: true, force: true });
});

test("an option with no value is a usage error, not an unbound variable", () => {
  const res = run(["--bundle-id", "com.socratictrade.ios", "--version"]);
  assert.equal(res.status, 2);
  assert.match(res.stderr, /--version needs a value/);
});

// ---- release gates: icon audit and sheet sync -----------------------------

function auditStub(code) {
  const dir = mkdtempSync(join(tmpdir(), "afc-ios-audit-"));
  const file = join(dir, "audit.mjs");
  writeFileSync(file, `process.exit(${code});\n`);
  return { dir, file };
}

test("the icon audit blocks the publish by default and on an audit error", () => {
  const stub = stubDir();
  const audit = auditStub(1);
  for (const env of [{ FLEET_ICON_AUDIT: "" }, { FLEET_ICON_AUDIT: "block" }]) {
    const res = publish(stub, [], { ...env, FLEET_ICON_AUDIT_SCRIPT: audit.file });
    assert.notEqual(res.status, 0);
    assert.match(res.stderr, /icon audit failed or could not run/);
  }
  rmSync(stub, { recursive: true, force: true });
  rmSync(audit.dir, { recursive: true, force: true });
});

test("a missing audit script blocks too, warn continues, off skips", () => {
  const stub = stubDir();
  const missing = join(tmpdir(), "afc-no-such-audit.mjs");
  const blocked = publish(stub, [], { FLEET_ICON_AUDIT: "block", FLEET_ICON_AUDIT_SCRIPT: missing });
  assert.notEqual(blocked.status, 0);
  const audit = auditStub(1);
  const warned = publish(stub, [], { FLEET_ICON_AUDIT: "warn", FLEET_ICON_AUDIT_SCRIPT: audit.file });
  assert.equal(warned.status, 0, warned.stderr);
  assert.match(warned.stderr, /publishing anyway/);
  const off = publish(stub, [], { FLEET_ICON_AUDIT: "off", FLEET_ICON_AUDIT_SCRIPT: missing });
  assert.equal(off.status, 0, off.stderr);
  assert.match(off.stderr, /icon-audit: skipped \(FLEET_ICON_AUDIT=off\)/);
  assert.doesNotMatch(off.stderr, /icon audit failed or could not run/);
  const bad = publish(stub, [], { FLEET_ICON_AUDIT: "maybe" });
  assert.equal(bad.status, 2);
  rmSync(stub, { recursive: true, force: true });
  rmSync(audit.dir, { recursive: true, force: true });
});

test("FLEET_ICON_AUDIT=off publishes when no audit script is present", () => {
  // The hosted ship has no fleet-icon-audit.mjs (a Mac-side tool, not
  // vendored), so off must publish rather than refuse on the audit.
  const stub = stubDir();
  const missing = join(stub, "no-such-audit.mjs");
  assert.ok(!existsSync(missing));
  const res = publish(stub, [], { FLEET_ICON_AUDIT: "off", FLEET_ICON_AUDIT_SCRIPT: missing });
  assert.equal(res.status, 0, res.stderr || res.stdout);
  assert.match(res.stderr, /icon-audit: skipped \(FLEET_ICON_AUDIT=off\)/);
  assert.doesNotMatch(res.stderr, /icon audit failed or could not run/);
  assert.equal(stateOf(stub).branch.doc.apps["com.socratictrade.ios"].marketingVersion, "1.0.69");
  rmSync(stub, { recursive: true, force: true });
});

test("the sheet sync runs after the publish, a failure fails the run, a missing shim is skipped", () => {
  const stub = stubDir();
  const ok = auditStub(0);
  const bad = auditStub(1);
  const done = publish(stub, [], { FLEET_SHEET_SYNC: ok.file });
  assert.equal(done.status, 0, done.stderr);
  assert.match(done.stdout, /sheet-sync: done/);
  const failed = publish(stub, [], { FLEET_SHEET_SYNC: bad.file });
  assert.notEqual(failed.status, 0);
  assert.match(failed.stderr, /sheet sync failed/);
  const skipped = publish(stub, [], { FLEET_SHEET_SYNC: join(tmpdir(), "afc-no-shim.mjs") });
  assert.equal(skipped.status, 0, skipped.stderr);
  assert.match(skipped.stdout, /not present, skipped/);
  rmSync(stub, { recursive: true, force: true });
  rmSync(ok.dir, { recursive: true, force: true });
  rmSync(bad.dir, { recursive: true, force: true });
});

test("publish skips the optional sheet sync when no home or shim is available", (t) => {
  const stub = stubDir();
  t.after(() => rmSync(stub, { recursive: true, force: true }));

  const published = publish(stub, [], { HOME: undefined, FLEET_SHEET_SYNC: "" });
  assert.equal(published.status, 0, published.stderr);
  assert.equal(stateOf(stub).prOpen, true);
  assert.match(published.stdout, /sheet-sync: shim unset not present, skipped/);
});

test("the local cache is written only after the publish, never before a failed one", () => {
  const copy = mkdtempSync(join(tmpdir(), "afc-ios-copy-"));
  const script = join(copy, "publish-ios-versions.sh");
  writeFileSync(script, readFileSync(SCRIPT));
  const cache = join(copy, "ios-app-versions.json");
  const args = ["--bundle-id", "com.socratictrade.ios", "--version", "1.0.69"];
  const thin = { schemaVersion: 1, apps: { "com.socratictrade.ios": { marketingVersion: "1.0.68" } } };
  const bad = stubDir({ branch: { doc: thin } });
  const failed = run(args, {
    PATH: `${bad}:${process.env.PATH}`, FAKE_GH_DIR: bad, GH_TOKEN: "ghp_notarealtoken",
  }, script);
  assert.notEqual(failed.status, 0);
  assert.ok(!existsSync(cache), "a failed publish must not write the local cache");
  const good = stubDir();
  const done = run(args, {
    PATH: `${good}:${process.env.PATH}`, FAKE_GH_DIR: good, GH_TOKEN: "ghp_notarealtoken",
  }, script);
  assert.equal(done.status, 0, done.stderr);
  assert.equal(JSON.parse(readFileSync(cache, "utf8")).apps["com.socratictrade.ios"].marketingVersion, "1.0.69");
  for (const d of [copy, bad, good]) rmSync(d, { recursive: true, force: true });
});
