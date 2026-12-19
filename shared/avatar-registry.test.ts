import { describe, expect, it } from "vitest";

import { AVATAR_FAMILIES, avatarFamilyForCrop, findAvatarFamily } from "./avatar-registry.ts";

describe("avatar-registry", () => {
  it("lists Mascot and TV-Face with unique IDs and crops", () => {
    expect(AVATAR_FAMILIES.map((f) => f.id)).toEqual(["mascot", "tvface"]);
    expect(findAvatarFamily("tvface")?.defaultRecolorable).toBe("shell");
    expect(avatarFamilyForCrop("mascot")?.deliveryFormat).toBe("svg-vector");
    expect(avatarFamilyForCrop("circle")).toBeUndefined();
  });

  it("keeps TV-Face multiGifOnlyStates aligned with packs.ts", () => {
    const tvface = findAvatarFamily("tvface");
    expect(tvface?.multiGifOnlyStates).toEqual(["fleet", "routine", "screen", "git", "webhook"]);
    expect(tvface?.skins.length).toBe(12);
  });
});
