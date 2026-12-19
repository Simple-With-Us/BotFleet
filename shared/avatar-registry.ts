/**
 * Declarative registry of shipped BotFleet avatar families.
 *
 * Mirrors `ios/Sources/CompanionCore/AvatarFamilyRegistry.swift` so adding a
 * second built-in avatar family alongside TV-Face requires one registry entry
 * plus its assets instead of scattered crop conditionals.
 */

import type { BotAvatarCrop, BotAvatarRecolorable } from "./bot-avatar.ts";

export interface AvatarFamilyDescriptor {
  id: string;
  displayName: string;
  crop: BotAvatarCrop;
  defaultRecolorable: BotAvatarRecolorable;
  deliveryFormat: "svg-vector" | "one-file-webp" | "uploaded-one-file";
  summary: string;
  supportsColorSwatches: boolean;
  supportsSituationExpressions: boolean;
  /** States still served from legacy multi-GIF / PNG stills until embedded in one-file packs. */
  multiGifOnlyStates: readonly string[];
  /** Shipped skin names when the family bundles built-in color variants. */
  skins: readonly string[];
  fallbackLadder: readonly string[];
}

export const AVATAR_FAMILIES: readonly AvatarFamilyDescriptor[] = [
  {
    id: "mascot",
    displayName: "Mascot",
    crop: "mascot",
    defaultRecolorable: "full",
    deliveryFormat: "svg-vector",
    summary: "Lightweight vector bot that follows every live situation and color choice.",
    supportsColorSwatches: true,
    supportsSituationExpressions: true,
    multiGifOnlyStates: [],
    skins: [
      "green", "blue", "red", "orange", "purple", "cyan",
      "pink", "yellow", "teal", "coral", "white", "black",
    ],
    fallbackLadder: ["vector-mascot", "symbol"],
  },
  {
    id: "tvface",
    displayName: "TV-Face",
    crop: "tvface",
    defaultRecolorable: "shell",
    deliveryFormat: "one-file-webp",
    summary: "Glossy CRT reference avatar using 256×256 one-file animated WebP packs under 2 MiB.",
    supportsColorSwatches: true,
    supportsSituationExpressions: true,
    multiGifOnlyStates: ["fleet", "routine", "screen", "git", "webhook"],
    skins: [
      "orange", "blue", "green", "purple", "pink", "red",
      "cyan", "yellow", "teal", "coral", "white", "black",
    ],
    fallbackLadder: ["one-file-webp", "situation-still-or-gif", "idle-shell", "mascot-or-symbol"],
  },
];

export function findAvatarFamily(id: string): AvatarFamilyDescriptor | undefined {
  return AVATAR_FAMILIES.find((family) => family.id === id);
}

export function avatarFamilyForCrop(crop: BotAvatarCrop): AvatarFamilyDescriptor | undefined {
  return AVATAR_FAMILIES.find((family) => family.crop === crop);
}
