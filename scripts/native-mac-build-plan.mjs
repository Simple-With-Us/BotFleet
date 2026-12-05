import { readFileSync } from "node:fs";
import { fileURLToPath, pathToFileURL } from "node:url";
import { appVersionPolicy, mergeStampFor } from "./mac-release-version.mjs";
import { parseAppcast } from "./verify-native-release.mjs";

const versionPattern = /^[0-9]+\.[0-9]+\.[0-9]+$/;
const timestampPattern = /^[1-9][0-9]{11}$/;
const nativeTagStem = /^v([0-9]+\.[0-9]+\.[0-9]+)-([0-9]+)$/;
const legacyTagStem = /^v1\.0\.([0-9]+)$/;

function compareVersions(left, right) {
  const first = left.split(".").map(BigInt);
  const second = right.split(".").map(BigInt);
  const difference = first.findIndex((value, index) => value !== second[index]);
  if (difference === -1) return 0;
  return first[difference] > second[difference] ? 1 : -1;
}

export function nativeBuildPlan({ clock = new Date(), marketingFloor, version = "", build = "" }) {
  const plannedVersion = version || marketingFloor;
  if (!versionPattern.test(marketingFloor) || !versionPattern.test(plannedVersion) ||
      compareVersions(plannedVersion, marketingFloor) < 0) {
    throw new Error(`Native marketing version must be X.Y.Z and meet the configured floor ${marketingFloor}.`);
  }
  const plannedBuild = build || mergeStampFor(clock);
  if (!timestampPattern.test(plannedBuild) || BigInt(plannedBuild) === BigInt(plannedVersion.split(".")[2])) {
    throw new Error("Native build must be a 12-digit YYYYMMDDHHMM value distinct from the marketing patch.");
  }
  return { version: plannedVersion, build: plannedBuild };
}

function isReleaseInventoryEntry(release) {
  // The release workflow checks out this policy without installing dependencies.
  /* oxlint-disable anti-slop/no-runtime-typeof -- validate JSON record and scalar types at the release boundary. */
  return release !== null && typeof release === "object" && !Array.isArray(release) &&
    typeof release.tag_name === "string" && release.tag_name.trim().length > 0 &&
    typeof release.draft === "boolean";
  /* oxlint-enable anti-slop/no-runtime-typeof */
}

export function assertFreshNativeBuild({ version, build, pages, appcast, exemptDraftTag = "", tagSuffix = "-native" }) {
  if (!versionPattern.test(version) || !timestampPattern.test(build) || !Array.isArray(pages) ||
      pages.length === 0 || !pages.every(Array.isArray) || !/^-[A-Za-z0-9-]+$/.test(tagSuffix) ||
      (exemptDraftTag && exemptDraftTag !== `v${version}-${build}${tagSuffix}`)) {
    throw new Error("Complete native release inventory and a valid build identity are required.");
  }
  const releases = pages.flat();
  if (!releases.every(isReleaseInventoryEntry)) throw new Error("Malformed release inventory.");

  let floor = 0n;
  const candidateTag = `v${version}-${build}${tagSuffix}`;
  for (const { tag_name: tag, draft } of releases) {
    if (!tag.endsWith(tagSuffix)) continue;
    if (draft && tag === candidateTag) {
      if (tag === exemptDraftTag) continue;
      throw new Error(`Native build ${build} already has a draft. Retry the failed attachment or publication job with the original artifacts, or choose a newer build to archive again.`);
    }
    const stem = tag.slice(0, -tagSuffix.length);
    const match = nativeTagStem.exec(stem);
    const existing = match?.[2] ?? legacyTagStem.exec(stem)?.[1];
    if (!existing) throw new Error(`Unrecognized native release tag ${tag}.`);
    if (BigInt(existing) > floor) floor = BigInt(existing);
    if (!draft && match && timestampPattern.test(existing) && compareVersions(version, match[1]) < 0) {
      throw new Error(`Native marketing version ${version} is below the published native version ${match[1]}.`);
    }
  }
  if (appcast !== undefined) {
    const items = parseAppcast(appcast).items;
    if (!items.length || items.some((item) => !item.build || !/^[0-9]+$/.test(item.build))) {
      throw new Error("Canonical Sparkle appcast has no usable build inventory.");
    }
    for (const item of items) {
      if (BigInt(item.build) > floor) floor = BigInt(item.build);
      if (timestampPattern.test(item.build) && (!versionPattern.test(item.shortVersion) || compareVersions(version, item.shortVersion) < 0)) {
        throw new Error("Native marketing version is below the canonical Sparkle appcast.");
      }
    }
  }
  if (BigInt(build) <= floor) {
    throw new Error(`Native build ${build} is at or below the existing native build ${floor}; it was not bumped.`);
  }
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  const [, , command, ...args] = process.argv;
  try {
    if (command === "plan" && args.length === 2) {
      const policyRoot = fileURLToPath(new URL("../", import.meta.url));
      const { marketingVersion: marketingFloor } = appVersionPolicy(policyRoot, "botfleet");
      const plan = nativeBuildPlan({ marketingFloor, version: args[0], build: args[1] });
      console.log(`version=${plan.version}\nbuild=${plan.build}`);
    } else if (command === "fresh" && args.length === 5) {
      const [version, build, inventoryPath, appcastPath, exemptDraftTag] = args;
      assertFreshNativeBuild({ version, build, pages: JSON.parse(readFileSync(inventoryPath, "utf8")),
        appcast: appcastPath ? readFileSync(appcastPath, "utf8") : undefined, exemptDraftTag,
        tagSuffix: process.env.NATIVE_TAG_SUFFIX });
    } else {
      throw new Error("Usage: native-mac-build-plan.mjs plan <version-override> <build-override> or fresh <version> <build> <inventory> <appcast-or-empty> <draft-tag-or-empty>.");
    }
  } catch (error) {
    console.error(error.message);
    process.exitCode = 1;
  }
}
