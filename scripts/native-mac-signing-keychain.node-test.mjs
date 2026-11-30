import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import test from "node:test";

const root = dirname(dirname(fileURLToPath(import.meta.url)));
const helper = join(root, "scripts", "native-mac-signing-keychain.sh");
const workflow = readFileSync(
  join(root, ".github", "workflows", "native-mac-release.yml"),
  "utf8"
);

const isMac = process.platform === "darwin";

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

test("the helper keeps both secrets out of every process argument", () => {
  const source = readFileSync(helper, "utf8");
  // The helper's own comments name the old pattern as the thing it replaces,
  // so the check is on the commands themselves, not on the prose.
  const commands = source
    .split("\n")
    .filter((line) => !/^\s*#/.test(line))
    .join("\n");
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
  // The secrets are read from the environment and handed to `security` by
  // printing them, never by naming them on a command line.
  assert.match(source, /printf '%s\\n%s\\n' "\$KEYCHAIN_PASSWORD" "\$KEYCHAIN_PASSWORD"/);
  assert.match(source, /printf '%s\\n' "\$CERT_PASSPHRASE"/);
});

test("neither signing job puts a secret in argv", () => {
  // The workflow's own keychain step must not name a secret on a command
  // line, and must call the helper instead.
  assert.doesNotMatch(workflow, /security create-keychain -p/);
  assert.doesNotMatch(workflow, /security unlock-keychain -p/);
  assert.doesNotMatch(workflow, /security import [^\n]*-P/);
  assert.doesNotMatch(workflow, /security set-key-partition-list[^\n]*-k/);
  assert.match(workflow, /scripts\/native-mac-signing-keychain\.sh/);
  // The passphrase reaches the helper through the environment, not argv.
  assert.match(workflow, /CERT_PASSPHRASE="\$MAC_CERT_PASSWORD"/);
});

test("a right passphrase imports and a wrong one is refused", { skip: !isMac }, () => {
  const dir = mkdtempSync(join(tmpdir(), "hh-keychain-"));
  try {
    const { p12, passphrase } = makeCertificate(dir);

    // The right passphrase: the certificate lands in the keychain.
    const good = join(dir, "good.keychain-db");
    const ok = spawnSync("bash", [helper, good, p12], {
      encoding: "utf8",
      env: { ...process.env, KEYCHAIN_PASSWORD: "keychain-pass", CERT_PASSPHRASE: passphrase },
    });
    assert.equal(ok.status, 0, `${ok.stdout}\n${ok.stderr}`);
    const listed = spawnSync("security", ["find-certificate", "-a", good], { encoding: "utf8" });
    assert.match(listed.stdout, /cert\.p12|HH Test|BotFleet/);

    // The wrong passphrase: refused, and nothing is imported.
    const bad = join(dir, "bad.keychain-db");
    const refused = spawnSync("bash", [helper, bad, p12], {
      encoding: "utf8",
      env: { ...process.env, KEYCHAIN_PASSWORD: "keychain-pass", CERT_PASSPHRASE: "not-the-passphrase" },
    });
    assert.notEqual(refused.status, 0, "a wrong passphrase must not import");
    assert.match(refused.stderr + refused.stdout, /passphrase|not correct/i);

    // A missing keychain password is refused before anything is created.
    const none = join(dir, "none.keychain-db");
    const missing = spawnSync("bash", [helper, none, p12], {
      encoding: "utf8",
      env: { ...process.env, KEYCHAIN_PASSWORD: "", CERT_PASSPHRASE: passphrase },
    });
    assert.notEqual(missing.status, 0, "a missing keychain password must be refused");
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});
