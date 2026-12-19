import { useRef, useState, type DragEvent } from "react";
import { ImagePlus, Loader2, Trash2 } from "lucide-react";

import { type Bot } from "@/state/store";
import { guessImageMime, imageAttachmentFromFile } from "@/lib/composer-attachments";
import { cn } from "@/lib/cn";
import { productErrorHeadline } from "@/lib/product-error";
import {
  BOT_COLORS,
  BOT_COLOR_NAMES,
  type BotMotion,
  type BotState,
} from "@/lib/mascot";
import {
  avatarCropAfterUpload,
  BOT_AVATAR_CROPS,
  BOT_AVATAR_RECOLORABLE_MODES,
  botAvatarUrlFromStoredPath,
  isAvatarRecolorable,
  normalizeAvatarRecolorable,
  type BotAvatarCrop,
  type BotAvatarRecolorable,
} from "../../shared/bot-avatar";
import { validateAvatarPackBytes, type AvatarValidationReport } from "../../shared/avatar-validator";
import { avatarFamilyForCrop } from "../../shared/avatar-registry";
import { BotAvatar } from "./Avatar";

type AvatarPatch = Partial<
  Pick<Bot, "avatarCrop" | "avatarUrl" | "color" | "mascotExpression" | "recolorable">
>;

/**
 * What choosing a crop changes.  Expressions follow the bot's situation, so
 * the mascot and TV-Face crops clear any pinned expression.  TV-Face keeps the
 * bot's color.
 */
export function patchForCrop(next: NonNullable<Bot["avatarCrop"]>, color: Bot["color"] | undefined): AvatarPatch {
  if (next === "tvface") return { avatarCrop: "tvface", mascotExpression: null, color: color || "orange" };
  if (next === "mascot") return { avatarCrop: "mascot", mascotExpression: null };
  return { avatarCrop: next };
}

const CROP_LABEL = {
  mascot: "Mascot",
  tvface: "TV-Face",
  animated: "Animated",
  circle: "Circle",
  rounded: "Rounded",
  square: "Square",
} satisfies Record<BotAvatarCrop, string>;

const RECOLOR_LABEL = {
  none: "None",
  shell: "Shell",
  full: "Full",
} satisfies Record<BotAvatarRecolorable, string>;

export function BotProfileAvatarCard({
  bot,
  activeState,
  mascotMotion,
  onPatch,
}: {
  bot: Bot;
  activeState: BotState;
  mascotMotion: { kind: Exclude<BotMotion, "none">; nonce: number } | null;
  onPatch: (patch: AvatarPatch) => void;
}) {
  const fileRef = useRef<HTMLInputElement>(null);
  const [uploading, setUploading] = useState(false);
  const [dragOver, setDragOver] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const [packReport, setPackReport] = useState<AvatarValidationReport | null>(null);
  const crop = bot.avatarCrop ?? "mascot";
  const family = avatarFamilyForCrop(crop);
  const recolorMode: BotAvatarRecolorable = normalizeAvatarRecolorable(bot.recolorable) ?? "none";
  const cropRef = useRef(crop);
  cropRef.current = crop;

  const upload = async (file: File | undefined) => {
    if (!file) return;
    setUploading(true);
    setError(null);
    try {
      const mime = guessImageMime(file);
      // The bytes are read here, before the upload, because a one-file
      // animated avatar carries its manifest inside the file and only this
      // side of the wire can see them.  The file that goes up is the file
      // that came out of the picker, so the two always agree.
      const bytes = new Uint8Array(await file.arrayBuffer());
      const validation = validateAvatarPackBytes(bytes, file.name);
      const carriesManifest = validation.manifest !== null;
      const saved = await imageAttachmentFromFile({
        name: file.name,
        size: file.size,
        type: mime ?? file.type,
        arrayBuffer: async () => bytes.slice().buffer,
      });
      if (!saved) throw new Error("Drop a PNG, JPEG, GIF, WebP, HEIC, BMP, or SVG image");
      const avatarUrl = botAvatarUrlFromStoredPath(saved.path);
      if (!avatarUrl) throw new Error("The uploaded image could not be used as an avatar");
      const latestCrop = cropRef.current;
      // A file that carries a manifest IS an animated avatar, so the crop
      // follows the file.  Anything else keeps the crop an upload would
      // have had, which is what stops a plain picture from being left in a
      // crop that cannot draw it.  Manifest packs default to shell recoloring
      // so the Color row immediately tints bezel pixels while keeping glyphs crisp.
      setPackReport(validation.isWebP ? validation : null);
      onPatch({
        avatarUrl,
        avatarCrop: carriesManifest ? "animated" : avatarCropAfterUpload(latestCrop),
        recolorable: carriesManifest ? "shell" : "none",
      });
    } catch (uploadError) {
      setError(uploadError instanceof Error ? uploadError.message : String(uploadError));
    } finally {
      setUploading(false);
      if (fileRef.current) fileRef.current.value = "";
    }
  };

  const removeImage = () => {
    setError(null);
    setPackReport(null);
    onPatch({ avatarUrl: null, avatarCrop: "mascot", recolorable: "none" });
  };

  return (
    <div className="overflow-hidden rounded-xl border border-hairline/40 bg-card">
      <div className="flex items-center justify-between border-b border-hairline/40 px-3 py-2.5">
        <span className="rounded-lg bg-control px-3 py-1.5 text-[14px] font-medium text-ink">Avatar</span>
        <button
          onClick={() =>
            onPatch({
              avatarCrop: "mascot",
              color: "green",
              mascotExpression: null,
              recolorable: "none",
            })
          }
          className="rounded-md px-2 py-1.5 text-[13px] text-ink-secondary hover:bg-control hover:text-ink"
        >
          Reset mascot
        </button>
      </div>

      <div className="p-3">
        <div
          role="button"
          tabIndex={0}
          aria-label={"Bot avatar.\u00a0 Drop an image here to change it."}
          className={cn(
            "flex justify-center rounded-xl py-3 transition-colors",
            dragOver ? "bg-accent/10 ring-2 ring-accent-border" : "bg-transparent",
          )}
          onClick={() => fileRef.current?.click()}
          onKeyDown={(event) => {
            if (event.key === "Enter" || event.key === " ") {
              event.preventDefault();
              fileRef.current?.click();
            }
          }}
          onDragEnter={(event: DragEvent) => {
            event.preventDefault();
            setDragOver(true);
          }}
          onDragOver={(event: DragEvent) => {
            event.preventDefault();
            event.dataTransfer.dropEffect = "copy";
            setDragOver(true);
          }}
          onDragLeave={(event: DragEvent) => {
            if (event.currentTarget.contains(event.relatedTarget as Node)) return;
            setDragOver(false);
          }}
          onDrop={(event: DragEvent) => {
            event.preventDefault();
            setDragOver(false);
            const file = event.dataTransfer.files.item(0) ?? undefined;
            void upload(file);
          }}
        >
          <BotAvatar
            bot={bot}
            state={activeState}
            size={112}
            motion={mascotMotion?.kind ?? "none"}
            motionKey={mascotMotion?.nonce ?? 0}
          />
        </div>

        <div className="mt-2 flex gap-2">
          <input
            ref={fileRef}
            type="file"
            accept="image/png,image/jpeg,image/gif,image/webp,image/heic,image/heif,image/avif,image/bmp,image/svg+xml,.heic,.heif,.bmp,.svg,.gif"
            className="sr-only"
            onChange={(event) => void upload(event.target.files?.[0])}
          />
          <button
            type="button"
            onClick={() => fileRef.current?.click()}
            disabled={uploading}
            className="flex flex-1 items-center justify-center gap-1.5 rounded-lg bg-control px-3 py-2 text-[13px] text-ink hover:bg-raised-hover disabled:opacity-50"
          >
            {uploading ? <Loader2 size={14} className="animate-spin" /> : <ImagePlus size={14} />}
            Upload image
          </button>
          {bot.avatarUrl && (
            <button
              type="button"
              onClick={removeImage}
              disabled={uploading}
              aria-label="Remove Custom Avatar Image"
              title="Remove Custom Image"
              className="flex size-10 items-center justify-center rounded-lg text-ink-secondary hover:bg-control hover:text-danger disabled:opacity-50"
            >
              <Trash2 size={14} />
            </button>
          )}
        </div>
        <div className="mt-1.5 text-[11.5px] text-ink-secondary">
          Drop an image onto the avatar.&#160; PNG, JPEG, GIF, WebP, HEIC, BMP, or SVG · up to 10 MB
        </div>
        <div className="mt-1 text-[11.5px] text-ink-secondary">
          An animated WebP that carries its own manifest plays as one avatar file.
        </div>

        <div className="mb-2 mt-4 text-[12px] font-medium uppercase tracking-[0.08em] text-ink-secondary">
          Shape
        </div>
        <div className="grid grid-cols-6 overflow-hidden rounded-lg border border-hairline/40">
          {BOT_AVATAR_CROPS.map((candidate, index) => (
            <button
              key={candidate}
              type="button"
              aria-pressed={crop === candidate}
              onClick={() => onPatch(patchForCrop(candidate, bot.color))}
              className={cn(
                "py-1.5 text-[12.5px]",
                index > 0 && "border-l border-hairline/40",
                crop === candidate
                  ? "bg-control text-ink"
                  : "text-ink-secondary hover:bg-control/60 hover:text-ink",
              )}
            >
              {CROP_LABEL[candidate]}
            </button>
          ))}
        </div>
        {family && (
          <p className="mt-1.5 text-[11.5px] text-ink-secondary">
            {family.displayName}: {family.summary}
          </p>
        )}

        {crop === "animated" && (
          <>
            <div className="mb-2 mt-4 text-[12px] font-medium uppercase tracking-[0.08em] text-ink-secondary">
              Color Recoloring
            </div>
            <div className="grid grid-cols-3 overflow-hidden rounded-lg border border-hairline/40">
              {BOT_AVATAR_RECOLORABLE_MODES.map((candidate, index) => (
                <button
                  key={candidate}
                  type="button"
                  aria-pressed={recolorMode === candidate}
                  onClick={() => onPatch({ recolorable: candidate })}
                  className={cn(
                    "py-1.5 text-[12.5px]",
                    index > 0 && "border-l border-hairline/40",
                    recolorMode === candidate
                      ? "bg-control text-ink"
                      : "text-ink-secondary hover:bg-control/60 hover:text-ink",
                  )}
                >
                  {RECOLOR_LABEL[candidate]}
                </button>
              ))}
            </div>
            <p className="mt-1.5 text-[11.5px] text-ink-secondary">
              Shell tints the outer bezel while preserving bright visor glyphs.&#160; Full tints all opaque pixels.
            </p>
          </>
        )}

        {(crop === "mascot" || crop === "tvface" || (crop === "animated" && isAvatarRecolorable(bot.recolorable))) && (
          <>
            <div className="mb-2 mt-4 text-[12px] font-medium uppercase tracking-[0.08em] text-ink-secondary">
              Color
            </div>
            <p className="mb-2 text-[11.5px] text-ink-secondary">
              Expressions follow the bot's situation.
            </p>
            <div className="flex flex-wrap gap-2.5">
              {BOT_COLOR_NAMES.map((color) => (
                <button
                  key={color}
                  type="button"
                  aria-pressed={bot.color === color}
                  onClick={() => onPatch({ color })}
                  className={cn(
                    "size-10 rounded-full border-2 border-transparent transition-transform hover:scale-110",
                    bot.color === color && "ring-2 ring-accent-border ring-offset-2 ring-offset-card",
                  )}
                  style={{ backgroundColor: BOT_COLORS[color] }}
                  title={color}
                  aria-label={`Use ${color} mascot color`}
                />
              ))}
            </div>
          </>
        )}

        {packReport && (
          <div className="mt-3 rounded-lg border border-hairline/40 bg-raised/60 px-2.5 py-2 text-[11.5px] text-ink-secondary">
            <div className="flex items-center justify-between gap-2 font-medium text-ink">
              <span>{packReport.manifest ? `${packReport.manifest.name} · ${packReport.manifest.frame.count} frames` : "WebP Avatar"}</span>
              <span>{packReport.ok ? "Checklist Passed" : "Needs Attention"}</span>
            </div>
            <div className="mt-1">
              {(packReport.byteCount / 1024).toFixed(0)} KiB / 2048 KiB budget
              {packReport.manifest ? ` · ${packReport.coveredCoreStates.length}/7 core states` : ""}
            </div>
            {packReport.checks.some((row) => row.status !== "pass") && (
              <ul className="mt-1 list-disc space-y-0.5 pl-4">
                {packReport.checks
                  .filter((row) => row.status !== "pass")
                  .slice(0, 3)
                  .map((row) => (
                    <li key={row.id}>{row.label}: {row.detail}</li>
                  ))}
              </ul>
            )}
          </div>
        )}

        {error && (
          <div role="alert" className="mt-3 text-[12px] text-danger" title={error}>
            {productErrorHeadline(error)}
          </div>
        )}
      </div>
    </div>
  );
}
