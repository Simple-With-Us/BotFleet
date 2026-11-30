import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { mkdtempSync, readFileSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import test from "node:test";

const root = dirname(dirname(fileURLToPath(import.meta.url)));
const helper = join(root, "scripts", "native-mac-signing-keychain.sh");

// Every workflow that signs on a Mac.  The guard has to cover all of them: a
// secret in argv in one of them is the same exposure as a secret in argv in
// the others.
const SIGNING_WORKFLOWS = [
  ".github/workflows/native-mac-release.yml",
  ".github/workflows/mac-commit-build.yml",
  ".github/workflows/release.yml",
];

const isMac = process.platform === "darwin";

/** The commands in a shell script, with the line continuations joined, so a
 * flag that sits on a continued line is still seen. */
function commandsOf(source) {
  const joined = source.replace(/\\\n\s*/g, " ");
  return joined
    .split("\n")
    .filter((line) => !/^\s*#/.test(line))
    .join("\n");
}

/** A throwaway self-signed certificate in a p12, so the test can prove a
 * passphrase is refused and a right one imports without a real identity. */
function makeCertificate(dir) {
  const key = join(dir, "key.pem");
  const cert = join(dir, "cert.pem");
  const p12 = join(dir, "cert.p12");
  const passphrase = "cert-passphrase-for-the-test";
  const made = spawnSync(
    "openssl",
    [
      "req", "-x509", "-newkey", "rsa:2048", "-keyout", key, "-out", cert,
      "-days", "2", "-nodes", "-subj", "/CN=BotFleet Keychain Test",
    ],
    { encoding: "utf8" }
  );
  assert.equal(made.status, 0, made.stderr);
  const exported = spawnSync(
    "openssl",
    ["pkcs12", "-export", "-out", p12, "-inkey", key, "-in", cert, "-passout", `pass:${passphrase}`],
    { encoding: "utf8" }
  );
  assert.equal(exported.status, 0, exported.stderr);
  return { p12, passphrase };
}

/** The keychains on the user's search list, so a test can put them back.
 * The paths are unquoted: `security list-keychains` prints them quoted, and
 * handing the quotes back would make it look for a path that ends in one. */
function keychainList() {
  const listed = spawnSync("security", ["list-keychains", "-d", "user"], { encoding: "utf8" });
  return listed.stdout
    .split("\n")
    .map((line) => line.trim().replace(/^"|"$/g, ""))
    .filter((line) => line.length > 0);
}

test("the helper keeps both secrets out of every process argument", () => {
  const source = readFileSync(helper, "utf8");
  // The helper's own comments name the old pattern as the thing it replaces,
  // so the check is on the commands themselves, not on the prose.
  const commands = commandsOf(source);
  // The keychain password and the certificate passphrase reach `security` on
  // stdin, so neither may be handed to it as a flag value.  Each command is
  // checked on its own: `security import -k` names the keychain to import
  // into (a path, not a secret), and `find-identity -p codesigning` names a
  // signing policy.
  const command = (name) =>
    commands
      .split("\n")
      .filter((line) => line.includes(`security ${name}`))
      .join("\n");
  assert.doesNotMatch(command("create-keychain"), /\s-p\s/);
  assert.doesNotMatch(command("unlock-keychain"), /\s-p\s/);
  assert.doesNotMatch(command("import"), /\s-P\s/);
  assert.doesNotMatch(command("set-key-partition-list"), /\s-k\s/);
  // And the helper itself takes no secret as an argument either.
  assert.match(source, /KEYCHAIN_PASSWORD="\$\{KEYCHAIN_PASSWORD:-\}"/);
  assert.match(source, /CERT_PASSPHRASE="\$\{CERT_PASSPHRASE:-\}"/);
  // The secrets enter only as here-string stdin redirections, not argv (and
  // not as the arguments of an external printf process).
  assert.match(command("create-keychain"), /<<< "\$KEYCHAIN_PASSWORD"\$'\\n'"\$KEYCHAIN_PASSWORD"/);
  assert.match(command("unlock-keychain"), /<<< "\$KEYCHAIN_PASSWORD"/);
  assert.match(command("import"), /<<< "\$CERT_PASSPHRASE"/);
  assert.match(command("set-key-partition-list"), /<<< "\$KEYCHAIN_PASSWORD"/);
  assert.doesNotMatch(commands, /printf[^\\n]*(?:KEYCHAIN_PASSWORD|CERT_PASSPHRASE)/);
});

test("the helper refuses a missing secret before it creates anything", () => {
  const source = readFileSync(helper, "utf8");
  // An empty passphrase would reach `security import` and fail there with a
  // confusing error, so the helper refuses it by name first.
  assert.match(source, /if \[ -z "\$KEYCHAIN_PASSWORD" \]/);
  assert.match(source, /if \[ -z "\$CERT_PASSPHRASE" \]/);
  // And the message names the variable, so an operator knows which secret to
  // supply.
  assert.match(source, /KEYCHAIN_PASSWORD is missing/);
  assert.match(source, /CERT_PASSPHRASE is missing/);
});

test("the helper checks the identity count, not just the exit code", () => {
  const source = readFileSync(helper, "utf8");
  // `security find-identity` exits 0 even when it found nothing, so the count
  // in its own output is what has to be read.
  assert.match(source, /valid identities found/);
  assert.match(source, /-lt 1/);
});

test("no signing workflow puts a secret in argv", () => {
  for (const relative of SIGNING_WORKFLOWS) {
    const workflow = commandsOf(readFileSync(join(root, relative), "utf8"));
    // The keychain password and the certificate passphrase are the two
    // secrets a signing job holds.
    assert.doesNotMatch(workflow, /security create-keychain[^\n]*\s-p\s/, relative);
    assert.doesNotMatch(workflow, /security unlock-keychain[^\n]*\s-p\s/, relative);
    assert.doesNotMatch(workflow, /security import[^\n]*\s-P\s/, relative);
    assert.doesNotMatch(workflow, /security set-key-partition-list[^\n]*\s-k\s/, relative);
    // And each of them goes through the helper.
    assert.match(workflow, /scripts\/native-mac-signing-keychain\.sh/, relative);
  }
});

test("a right passphrase imports and a wrong one is refused", { skip: !isMac }, () => {
  const dir = mkdtempSync(join(tmpdir(), "hh-keychain-"));
  const before = keychainList();
  const keychains = [];
  const cleanup = () => {
    // The helper puts the throwaway keychain on the user's search list, so
    // restore the list before deleting the keychains that it names.
    spawnSync("security", ["list-keychains", "-d", "user", "-s", ...before], { encoding: "utf8" });
    for (const name of keychains) {
      spawnSync("security", ["delete-keychain", name], { encoding: "utf8" });
    }
    rmSync(dir, { recursive: true, force: true });
  };
  try {
    const { p12, passphrase } = makeCertificate(dir);

    // The right passphrase: the certificate lands in the keychain.  A
    // self-signed certificate is not a trusted code-signing identity, so the
    // helper stops at its own identity check -- after the import, and with
    // the certificate in place.
    const good = join(dir, "good.keychain-db");
    keychains.push(good);
    const ok = spawnSync("bash", [helper, good, p12], {
      encoding: "utf8",
      cwd: dir,
      env: {
        ...process.env,
        KEYCHAIN_PASSWORD: "keychain-pass",
        CERT_PASSPHRASE: passphrase,
      },
    });
    const certs = spawnSync("security", ["find-certificate", "-a", good], { encoding: "utf8" });
    assert.match(certs.stdout, /cert\.p12|BotFleet Keychain Test/, "the certificate must be in the keychain");
    if (ok.status !== 0) {
      // The helper refuses to go on without a usable identity, and says so.
      assert.match(ok.stderr, /usable code-signing identity/);
    }

    // The wrong passphrase: refused, and nothing is imported.
    const bad = join(dir, "bad.keychain-db");
    keychains.push(bad);
    const refused = spawnSync("bash", [helper, bad, p12], {
      encoding: "utf8",
      cwd: dir,
      env: { ...process.env, KEYCHAIN_PASSWORD: "keychain-pass", CERT_PASSPHRASE: "not-the-passphrase" },
    });
    assert.notEqual(refused.status, 0, "a wrong passphrase must not import");
    assert.match(refused.stderr + refused.stdout, /passphrase|not correct/i);

    // A missing keychain password is refused before anything is created.
    const none = join(dir, "none.keychain-db");
    keychains.push(none);
    const missing = spawnSync("bash", [helper, none, p12], {
      encoding: "utf8",
      cwd: dir,
      env: { ...process.env, KEYCHAIN_PASSWORD: "", CERT_PASSPHRASE: passphrase },
    });
    assert.notEqual(missing.status, 0, "a missing keychain password must be refused");

    // A missing certificate passphrase is refused too, by name.
    const noPass = join(dir, "nopass.keychain-db");
    keychains.push(noPass);
    const absent = spawnSync("bash", [helper, noPass, p12], {
      encoding: "utf8",
      cwd: dir,
      env: { ...process.env, KEYCHAIN_PASSWORD: "keychain-pass", CERT_PASSPHRASE: "" },
    });
    assert.notEqual(absent.status, 0, "a missing certificate passphrase must be refused");
    assert.match(absent.stderr, /CERT_PASSPHRASE is missing/);
  } finally {
    cleanup();
  }
  assert.deepEqual(keychainList(), before, "the test must leave the user's search list unchanged");
});
