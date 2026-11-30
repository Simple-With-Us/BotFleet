import assert from "node:assert/strict";
import { chmodSync, existsSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, rmSync, symlinkSync, unlinkSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import test from "node:test";
import { z } from "zod";
import { HOST_CAPABILITIES, inspectHostMachO, verifyNativeHostArtifact, sha256 } from "./native-host-artifact.mjs";
import { nativeHostNotaryCredentials, packageNativeHost } from "./package-native-host.mjs";
import { build, identity, source, thin, universal } from "./native-host-macho.fixture.mjs";

// The wiring claim is about package.json, so the file is parsed through a
// schema instead of a bare JSON.parse: a shape that does not match is
// refused rather than read by accident.
//
// Only the entries this test reads are declared, and the schema strips
// everything it does not declare, at both levels: the parsed value holds the
// two named scripts and nothing else, never a key this test has not checked.
// The repository's other scripts and the file's other top-level keys are
// none of this gate's business, and nothing here is written back.
const PackageSchema = z.object({
  scripts: z.object({
    "test:native-release": z.string(),
    test: z.string(),
  }),
});

const signature = () => ({ codeIdentifier: "BotFleetNativeHost", teamIdentifier: "CC8UTF7ATG", adHoc: false, hardenedRuntime: true });
function fixture(bytes = universal()) {
  const root = mkdtempSync(join(tmpdir(), "bf-host-artifact-")); mkdirSync(join(root, "bin"), { mode: 0o755 });
  const executable = join(root, "bin", "BotFleetNativeHost"); writeFileSync(executable, bytes, { mode: 0o755 });
  return { root, executable, options: { executable, stageRoot: root, expectedSource: source, expectedBuild: build,
    inspectSignature: signature }, remove: () => rmSync(root, { recursive: true, force: true }) };
}
test("the binary stamp, both architecture signatures and artifact digest are verified without trusting a sidecar", () => {
  const f = fixture(), inspected = [];
  try {
    writeFileSync(join(f.root, "artifact.json"), JSON.stringify({ sourceCommit: "untrusted-sidecar" }));
    assert.throws(() => verifyNativeHostArtifact(f.options), "an unlisted sidecar must not ship in the payload");
    unlinkSync(join(f.root, "artifact.json"));
    const receipt = verifyNativeHostArtifact({ ...f.options, expectedSha256: sha256(universal()),
      inspectSignature: (file, arch) => { inspected.push([file, arch]); return signature(); } });
    assert.equal(receipt.identity.sourceCommit, source); assert.equal(receipt.signatureVerified, true);
    assert.equal(receipt.distributable, false); // Container notarization is a separate producer gate.
    assert.deepEqual(receipt.architectures, ["arm64", "x86_64"]);
    assert.equal(inspected.length, 2); assert.equal(receipt.files.length, 1);
    assert.throws(() => verifyNativeHostArtifact({ ...f.options, expectedSha256: "0".repeat(64) }));
  } finally { f.remove(); }
});
for (const [label, change] of [["unknown source", { sourceCommit: "0".repeat(40) }], ["dirty", { sourceDirty: true }],
  ["numeric build", { build: Number(build) }], ["wrong marketing", { marketingVersion: "1.0.0" }],
  ["unsupported control", { capabilities: [...identity().capabilities, "queued-jobs-v1"] }],
  ["extra field", { ignored: "not permitted" }], ["wrong code id", { codeIdentifier: "foreign" }]]) {
  test(`${label} cannot become a trusted identity`, () => {
    const f = fixture(universal(thin({ stamp: identity(change) }), thin({ arch: "x86_64", stamp: identity(change) })));
    try { assert.throws(() => verifyNativeHostArtifact(f.options)); } finally { f.remove(); }
  });
}
test("missing stamps, mismatched slices and expected source/build substitutions are refused", () => {
  for (const bytes of [universal(thin({ stamp: null }), thin({ arch: "x86_64", stamp: null })), thin(),
    universal(thin(), thin({ arch: "x86_64", stamp: identity({ build: "202611031001" }) }))]) {
    const f = fixture(bytes);
    try { assert.throws(() => verifyNativeHostArtifact(f.options)); } finally { f.remove(); }
  }
  const f = fixture();
  try {
    assert.throws(() => verifyNativeHostArtifact({ ...f.options, expectedSource: "a".repeat(40) }));
    assert.throws(() => verifyNativeHostArtifact({ ...f.options, expectedBuild: "202611031001" }));
  } finally { f.remove(); }
});
for (const bad of [{ teamIdentifier: "FOREIGNTEAM" }, { codeIdentifier: "foreign" }, { adHoc: true }, { hardenedRuntime: false }]) {
  test(`a bad x86 signature (${Object.keys(bad)[0]}) is refused even when arm64 is valid`, () => {
    const f = fixture();
    try { assert.throws(() => verifyNativeHostArtifact({ ...f.options,
      inspectSignature: (_, arch) => Object.assign(signature(), arch === "x86_64" ? bad : null) })); }
    finally { f.remove(); }
  });
}
test("malformed fat/slice/section bounds cannot reach signature inspection", () => {
  const mutations = [
    (b) => b.writeUInt32BE(0xfffffff0, 16),
    (b) => b.writeUInt32BE(4096, 36),
    (b) => b.writeUInt32BE(0, 32),
    (b) => b.writeUInt32LE(0, 4096 + 32 + 4),
    (b) => b.writeUInt32LE(0xfffffff0, 4096 + 32 + 120),
    (b) => b.writeBigUInt64LE(5000n, 4096 + 32 + 112),
    (b) => b.writeBigUInt64LE(0n, 4096 + 32 + 104),
  ];
  for (const mutate of mutations) {
    const bytes = universal(); mutate(bytes);
    const f = fixture(bytes);
    try { assert.throws(() => verifyNativeHostArtifact({ ...f.options, inspectSignature: () => assert.fail("Malformed image reached signing") })); }
    finally { f.remove(); }
  }
});
test("full-width Mach-O names are valid, but loader paths still require NUL termination", () => {
  const fullWidth = thin();
  Buffer.from("0123456789abcdef").copy(fullWidth, 32 + 72);
  assert.equal(inspectHostMachO(fullWidth)[0].stamp, undefined);
  const unterminatedLoad = thin({ loads: ["/usr/lib/foo"] });
  Buffer.from("abcdefghijklmnop").copy(unterminatedLoad, 32 + 152 + 24);
  assert.throws(() => inspectHostMachO(unterminatedLoad));
});
test("unused build tool rpaths do not affect relocation, but searchable external roots are refused", () => {
  const rpath = "/Applications/Xcode.app/Contents/Developer/Toolchains/XcodeDefault.xctoolchain/usr/lib/swift";
  const unused = fixture(universal(thin({ rpaths: [rpath] }), thin({ arch: "x86_64", rpaths: [rpath] })));
  try { assert.equal(verifyNativeHostArtifact(unused.options).files.length, 1); } finally { unused.remove(); }
  const used = fixture(universal(thin({ rpaths: [rpath], loads: ["@rpath/libfixture.dylib"] }),
    thin({ arch: "x86_64", rpaths: [rpath], loads: ["@rpath/libfixture.dylib"] })));
  try { assert.throws(() => verifyNativeHostArtifact(used.options)); } finally { used.remove(); }
});
test("a required loader resource must exist inside the relocated artifact with both slices", () => {
  const load = "@loader_path/../lib/libfixture.dylib";
  const f = fixture(universal(thin({ loads: [load] }), thin({ arch: "x86_64", loads: [load] })));
  try {
    assert.throws(() => verifyNativeHostArtifact(f.options));
    mkdirSync(join(f.root, "lib"), { mode: 0o755 });
    writeFileSync(join(f.root, "lib", "libfixture.dylib"), universal(thin({ stamp: null, fileType: 6 }),
      thin({ arch: "x86_64", stamp: null, fileType: 6 })), { mode: 0o644 });
    assert.equal(verifyNativeHostArtifact(f.options).files.length, 2);
  } finally { f.remove(); }
});
for (const load of ["/usr/lib/../../private/foreign.dylib", "@loader_path/../../foreign.dylib", "/Applications/Xcode.app/build/lib.dylib"]) {
  test(`loader escape ${load} is refused`, () => {
    const f = fixture(universal(thin({ loads: [load] }), thin({ arch: "x86_64", loads: [load] })));
    try { assert.throws(() => verifyNativeHostArtifact(f.options)); } finally { f.remove(); }
  });
}
test("lazy dylib loads and dyld environment commands cannot hide an external dependency", () => {
  for (const command of [0x20, 0x27]) {
    const arm = thin({ loads: ["/Applications/foreign.dylib"] });
    const intel = thin({ arch: "x86_64", loads: ["/Applications/foreign.dylib"] });
    arm.writeUInt32LE(command, 32 + 152);
    intel.writeUInt32LE(command, 32 + 152);
    const f = fixture(universal(arm, intel));
    try { assert.throws(() => verifyNativeHostArtifact(f.options)); }
    finally { f.remove(); }
  }
});
test("a resource symlink cannot point outside the staged tree", { skip: process.platform === "win32" }, () => {
  const load = "@loader_path/../lib.dylib", f = fixture(universal(thin({ loads: [load] }), thin({ arch: "x86_64", loads: [load] })));
  try { symlinkSync(process.execPath, join(f.root, "lib.dylib")); assert.throws(() => verifyNativeHostArtifact(f.options)); }
  finally { f.remove(); }
});
test("setuid files and sticky directories are refused like writable ones", { skip: process.platform === "win32" }, () => {
  const f = fixture();
  try {
    assert.equal(verifyNativeHostArtifact(f.options).files.length, 1);
    chmodSync(f.executable, 0o4755);
    assert.throws(() => verifyNativeHostArtifact(f.options));
    chmodSync(f.executable, 0o755);
    chmodSync(join(f.root, "bin"), 0o1755);
    assert.throws(() => verifyNativeHostArtifact(f.options));
  } finally { f.remove(); }
});
test("a missing notarization secret is named without printing any value", async (t) => {
  const logged = t.mock.method(console, "error", () => {});
  const printed = () => logged.mock.calls.map((call) => String(call.arguments[0])).join("\n");
  await assert.rejects(nativeHostNotaryCredentials({ env: {}, fetchImpl: () => assert.fail("No token reached the network") }), /packaging refused/);
  assert.match(printed(), /INFISICAL_NATIVE_RELEASE_READ_TOKEN/);
  const scope = { workspace: "836aebe2-c8f7-4e09-978e-7e3e82500bce", environment: "prod" };
  const fetchImpl = async (url) => new Response(JSON.stringify(String(url).includes("/service-token")
    ? { workspace: scope.workspace, scopes: [{ environment: "prod", secretPath: "/" }], permissions: ["read"], expiresAt: null }
    : { secrets: [{ ...scope, secretKey: "APPLE_API_KEY_ID", secretValueHidden: false, secretValue: "fixture-key-id" }] }));
  await assert.rejects(nativeHostNotaryCredentials({ env: { INFISICAL_NATIVE_RELEASE_READ_TOKEN: "fixture" }, fetchImpl }), /packaging refused/);
  assert.match(printed(), /APPLE_API_KEY_P8_BASE64 is missing or unresolved/);
  assert.doesNotMatch(printed(), /fixture-key-id/);
});
test("explicit unsigned-development mode remains nondistributable and never inspects credentials/signing", () => {
  const stamp = identity({ distribution: "unsigned-development", sourceDirty: true });
  const f = fixture(universal(thin({ stamp }), thin({ arch: "x86_64", stamp })));
  try {
    assert.throws(() => verifyNativeHostArtifact(f.options));
    const receipt = verifyNativeHostArtifact({ ...f.options, unsignedDevelopment: true,
      inspectSignature: () => assert.fail("Developer verification must not read signing material") });
    assert.equal(receipt.distributable, false);
  } finally { f.remove(); }
});
const swiftIntermediates = ["BotFleetNativeHost.build", "BotFleetNativeHost.product", "CompanionCore.build", "CompanionCore.swiftmodule", "Modules", "description.json"];
async function packageWithBinPathEntries(entries) {
  const root = mkdtempSync(join(tmpdir(), "bf-host-binpath-")), repo = join(root, "repo");
  mkdirSync(repo);
  const run = (command, args) => {
    if (command === "git") return args.includes("rev-parse") ? source : "";
    if (command === "/usr/bin/lipo") throw new Error("reached universal assembly");
    if (command !== "swift" || !args.includes("--show-bin-path")) return "";
    const arch = args[args.indexOf("--arch") + 1], binPath = join(root, `bin-${arch}`);
    mkdirSync(binPath);
    writeFileSync(join(binPath, "BotFleetNativeHost"), thin({ arch, stamp: identity({ distribution: "unsigned-development" }) }));
    for (const entry of entries) mkdirSync(join(binPath, entry));
    return `${binPath}\n`;
  };
  try {
    await packageNativeHost({ repoRoot: repo, output: join(root, "artifact"), build, platform: "darwin", unsignedDevelopment: true, run });
  } finally { rmSync(root, { recursive: true, force: true }); }
}
test("SwiftPM intermediates beside the executable do not refuse packaging", async () => {
  await assert.rejects(packageWithBinPathEntries(swiftIntermediates), /reached universal assembly/);
});
for (const product of ["Host_Core.bundle", "Core.framework", "libCore.dylib"]) {
  test(`an unpackaged ${product} product is refused before universal assembly`, async () => {
    await assert.rejects(packageWithBinPathEntries([...swiftIntermediates, product]), /packaging refused/);
  });
}
test("the native-release chain runs this proof, and hosted CI runs the chain", () => {
  // vitest does not collect *.node-test.mjs.  Hosted CI runs `pnpm test`,
  // which only reaches a node:test file that package.json names, so the
  // identity proof is only proved when both name it.
  const parsed = PackageSchema.safeParse(JSON.parse(readFileSync(new URL("../package.json", import.meta.url), "utf8")));
  assert.ok(parsed.success, "package.json names no native-release test chain");
  const pkg = parsed.data;
  const nativeRelease = pkg.scripts["test:native-release"];
  assert.match(nativeRelease, /scripts\/native-host-artifact\.node-test\.mjs/);
  assert.match(pkg.scripts.test, /pnpm test:native-release/);
  const ci = readFileSync(new URL("../.github/workflows/ci.yml", import.meta.url), "utf8");
  assert.match(ci, /run: pnpm test$/m);
});
test("the Swift stamp mirror names exactly the capabilities the packaging gate writes", () => {
  // BF-2605:  `NativeHostArtifactIdentity` (BotFleetNativeHost) reads the same
  // signed stamp this gate verifies, and its capability list was held to
  // HOST_CAPABILITIES only by convention.  This test reads the Swift source
  // and holds the literal list to the TypeScript one, so a capability added,
  // renamed or dropped on either side fails here before it can ship.
  const swift = readFileSync(new URL("../ios/Scripts/BotFleetNativeHost/NativeHostArtifactIdentity.swift", import.meta.url), "utf8");
  const match = swift.match(/static let capabilities = \[([^\]]*)\]/);
  assert.ok(match, "the Swift capability literal was not found");
  const swiftCapabilities = [...match[1].matchAll(/"([^"]+)"/g)].map((entry) => entry[1]);
  assert.deepEqual(swiftCapabilities, HOST_CAPABILITIES);
});
test("packaging refuses a symlinked output parent or dangling output before invoking a build", async () => {
  const root = mkdtempSync(join(tmpdir(), "bf-host-output-"));
  try {
    const repo = join(root, "repo"), alias = join(root, "alias"), dangling = join(root, "dangling");
    mkdirSync(repo);
    symlinkSync(repo, alias);
    symlinkSync(join(root, "missing"), dangling);
    const options = { repoRoot: repo, build, platform: "darwin", unsignedDevelopment: true,
      run: () => assert.fail("An unsafe output reached a build command") };
    await assert.rejects(packageNativeHost({ ...options, output: join(alias, "artifact") }));
    await assert.rejects(packageNativeHost({ ...options, output: dangling }));
    assert.equal(existsSync(join(repo, "artifact")), false);
  } finally { rmSync(root, { recursive: true, force: true }); }
});

// The signed branch of packageNativeHost: the create and attach probes are
// separate, so a host can answer one spelling and not the other, and the
// detach retries hdiutil when diskutil eject fails.  Both runs below drive
// the real function with an injected probe and a mocked run, so the signed
// path is covered without a signing identity or a notary key.
async function packageSignedHost({ attachAnswers, ejectFails = false, detachFails = false, keepRoot = false }) {
  const root = mkdtempSync(join(tmpdir(), "bf-host-signed-")), repo = join(root, "repo");
  mkdirSync(repo);
  const calls = [];
  const probeSpawn = (command, args) => {
    calls.push(["probe", command, ...args]);
    return { status: args[1] === "attach" && !attachAnswers ? 1 : 0 };
  };
  let ejectAttempts = 0;
  const mountPayload = (mountPoint) => {
    chmodSync(mountPoint, 0o755); // A mounted image presents its own root modes, not the placeholder's.
    mkdirSync(join(mountPoint, "bin"), { recursive: true, mode: 0o755 });
    writeFileSync(join(mountPoint, "bin", "BotFleetNativeHost"), universal(), { mode: 0o755 });
  };
  const run = (command, args) => {
    calls.push(["run", command, ...args]);
    if (command === "git") return args.includes("rev-parse") ? `${source}\n` : "";
    if (command === "swift") {
      if (!args.includes("--show-bin-path")) return "";
      const arch = args[args.indexOf("--arch") + 1], binPath = join(root, `bin-${arch}`);
      mkdirSync(binPath, { recursive: true });
      writeFileSync(join(binPath, "BotFleetNativeHost"), thin({ arch }), { mode: 0o755 });
      return `${binPath}\n`;
    }
    if (command === "/usr/bin/lipo") {
      writeFileSync(args[args.indexOf("-output") + 1], universal(), { mode: 0o755 });
      return "";
    }
    if (command === "/usr/bin/xcrun" && args[0] === "notarytool") return JSON.stringify({ status: "Accepted" });
    if ((command === "/usr/sbin/diskutil" && args[1] === "create") || (command === "/usr/bin/hdiutil" && args[0] === "create")) {
      writeFileSync(args[args.length - 1], "fixture-dmg");
      return "";
    }
    if (command === "/usr/sbin/diskutil" && args[1] === "attach") return void mountPayload(args[args.indexOf("--mountPoint") + 1]);
    if (command === "/usr/bin/hdiutil" && args[0] === "attach") return void mountPayload(args[args.indexOf("-mountpoint") + 1]);
    if (command === "/usr/sbin/diskutil" && args[0] === "eject") {
      ejectAttempts += 1;
      if (ejectFails && ejectAttempts === 1) throw new Error("eject refused");
      if (detachFails) throw new Error("eject refused");
      return "";
    }
    if (command === "/usr/bin/hdiutil" && args[0] === "detach") {
      if (detachFails) throw new Error("detach refused");
      return "";
    }
    return "";
  };
  const destination = join(root, "artifact");
  let receipt = null, error = null;
  try {
    receipt = await packageNativeHost({ repoRoot: repo, output: destination, build,
      platform: "darwin", signIdentity: "Developer ID Application: Fixture", run, probeSpawn,
      inspectSignature: signature,
      readCredentials: async () => ({ p8: "fixture-p8", keyId: "FIXTUREKEY", issuerId: "fixture-issuer" }) });
  } catch (thrown) { error = thrown; }
  if (!keepRoot) rmSync(root, { recursive: true, force: true });
  return { receipt, error, calls, root, destination };
}
const saw = (calls, command, ...verbs) => calls.some(([kind, c, ...rest]) => kind === "run" && c === command && verbs.every((v, i) => rest[i] === v));
test("signed packaging falls back to hdiutil attach when only diskutil create answers", async () => {
  const { receipt, calls } = await packageSignedHost({ attachAnswers: false });
  assert.equal(receipt.distributable, true);
  assert.ok(saw(calls, "/usr/sbin/diskutil", "image", "create"), "create used diskutil");
  assert.ok(!saw(calls, "/usr/sbin/diskutil", "image", "attach"), "attach did not use diskutil");
  assert.ok(saw(calls, "/usr/bin/hdiutil", "attach"), "attach fell back to hdiutil");
  assert.ok(saw(calls, "/usr/bin/hdiutil", "detach"), "detach used hdiutil");
});
test("signed packaging retries the detach with hdiutil when diskutil eject fails", async () => {
  const { receipt, calls } = await packageSignedHost({ attachAnswers: true, ejectFails: true });
  assert.equal(receipt.distributable, true);
  assert.ok(saw(calls, "/usr/sbin/diskutil", "image", "attach"), "attach used diskutil");
  assert.ok(saw(calls, "/usr/sbin/diskutil", "eject"), "detach tried diskutil eject first");
  assert.ok(saw(calls, "/usr/bin/hdiutil", "detach"), "detach retried with hdiutil");
});

test("signed packaging refuses when both detach spellings fail and leaves the reservation and work tree in place", async () => {
  const { error, root, destination } = await packageSignedHost({ attachAnswers: true, ejectFails: true,
    detachFails: true, keepRoot: true });
  try {
    assert.ok(error, "packaging must refuse when the image cannot be detached");
    assert.match(error.message, /could not be detached/);
    assert.equal(existsSync(destination), true, "the destination reservation stays");
    assert.ok(readdirSync(destination).some((name) => name.startsWith(".work-")), "the work tree stays");
  } finally { rmSync(root, { recursive: true, force: true }); }
});
