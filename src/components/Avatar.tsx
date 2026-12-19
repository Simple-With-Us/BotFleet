// Bot avatar — the Blob Studio "Cursor" mascot (CursorAvatar.tsx), wrapped
// in the app's historical BotMascot API so no call site changes: per-bot
// color becomes a body gradient, the app's one-shot motion beats borrow the
// face/state for a moment, and the eyes follow the pointer. The previous
// hand-built Bot body + face engine (legacy face/driver) is gone;
// CursorAvatar owns morphing, blinking, drift, body motion and effects.
import {
  forwardRef,
  memo,
  useEffect,
  useImperativeHandle,
  useRef,
  useState,
  type PointerEvent as ReactPointerEvent,
} from "react";
import {
  BOT_COLORS,
  mapBotStateToCursorAvatarState,
  stateWithSpeech,
  type BotColor,
  type BotMotion,
  type BotState,
} from "@/lib/mascot";
import { useSpeakingBotId } from "@/lib/tts/useSpeech";
import { TVFaceAvatar } from "./tv-face/TVFaceAvatar";
import { AnimatedFileAvatar } from "./avatar-file/AnimatedFileAvatar";
import {
  CursorAvatar,
  DEFAULT_SILHOUETTE,
  type CursorAvatarHandle,
  type CursorSilhouette,
} from "./CursorAvatar";
import {
  botAvatarProfile,
  normalizeAvatarRecolorable,
  type BotAvatarCrop,
  type BotAvatarRecolorableInput,
} from "../../shared/bot-avatar";

/**
 * The pack's baked-in silhouette was exported with the body fill hardcoded
 * to black instead of the {{GRADIENT}} placeholder the component
 * substitutes, which painted every bot the same. Restore the slot so the
 * per-bot gradient actually lands on the body.
 */
const GRADIENT_SILHOUETTE: CursorSilhouette = {
  ...DEFAULT_SILHOUETTE,
  body: DEFAULT_SILHOUETTE.body.replace(/fill="#000000"/g, 'fill="{{GRADIENT}}"'),
};

/**
 * Legacy face-placement knobs from the Bot body era. The cursor mascot
 * places its own face; these remain only so the preview harness's sliders
 * keep compiling — the matching props are accepted and ignored.
 */
export const FACE_X = 80;
export const FACE_Y = 102;
export const FACE_SCALE = 0.47;
export const EYE_SCALE = 1.12;
export const MOUTH_WEIGHT = 11;

/**
 * How far the pointer may pull the eyes. Facing forward the full range is
 * safe; with the expressions' authored gaze they already start off-centre.
 */
const POINTER_GAZE = { forward: 1, authored: 0.25 };

/**
 * What a one-shot motion does while it plays: CursorAvatar animates the body
 * per state, so borrowing the state for a beat moves body and face together.
 */
interface MotionFaces
  extends Partial<
    Record<Exclude<BotMotion, "none">, { state?: BotState; blink?: boolean; spin?: number }>
  > {}

const MOTION_FACE: MotionFaces = {
  arrive: { state: "spawning", spin: 900 },
  switch: { state: "waking", spin: 620 },
  customize: { state: "proud", blink: true },
  alert: { state: "alerting" },
  thinking: { state: "thinking" },
  working: { state: "working" },
  launch: { state: "loading" },
  success: { state: "happy", blink: true },
  celebrate: { state: "celebrate", spin: 700 },
  blink: { blink: true },
  surprise: { state: "surprised", blink: true },
  failure: { state: "sad" },
};

/** How long a one-shot motion holds its state before the bot's own returns. */
const MOTION_FACE_MS = 1400;

/** Channel-wise mix of a hex color toward another, t in 0..1. */
function mix(hex: string, toward: string, t: number): string {
  const a = Number.parseInt(hex.slice(1), 16);
  const b = Number.parseInt(toward.slice(1), 16);
  const channel = (shift: number) => {
    const va = (a >> shift) & 0xff;
    const vb = (b >> shift) & 0xff;
    return Math.round(va + (vb - va) * t);
  };
  return `#${[channel(16), channel(8), channel(0)]
    .map((part) => part.toString(16).padStart(2, "0"))
    .join("")}`;
}

/**
 * Bot color -> the mascot's three-stop body gradient (highlight, base,
 * shadow), with the same light/dark spread as the pack's default green
 * ["#9FE6B5", "#3FAE6E", "#1C7A4C"].
 */
const gradientFor = (color: BotColor): [string, string, string] => {
  const fill = BOT_COLORS[color] ?? BOT_COLORS.green;
  return [mix(fill, "#ffffff", 0.55), fill, mix(fill, "#000000", 0.42)];
};

export type BotMascotHandle = CursorAvatarHandle;

export type BotMascotProps = {
  color: BotColor;
  /** Named behaviour — drives the expression pool, its cadence and blinking. */
  state?: BotState;
  /** Pin one of the 25 faces and stop the state's own drift. */
  expression?: number;
  size?: number;
  label?: string;
  motion?: BotMotion;
  motionKey?: number;
  /** Head turn in degrees. */
  turn?: number;
  gaze?: { x?: number; y?: number };
  spring?: number;
  eyeScale?: number;
  showMouth?: boolean;
  mouthStroke?: number;
  /**
   * Face the viewer at turn 0, cancelling each expression's authored gaze
   * direction. Off restores the engine's own drawn-in directions.
   */
  forward?: boolean;
  /** How much each expression glances around. Overrides `forward`'s 0-or-1. */
  lookAround?: number;
  /** Let the eyes follow the pointer across this avatar. */
  trackPointer?: boolean;
  /** Run the animation. Off renders the state's resting face. */
  animated?: boolean;
  /** Legacy Bot face-placement knobs — accepted, ignored. */
  eyeSpacing?: number;
  faceX?: number;
  faceY?: number;
  faceScale?: number;
};

function BotMascotComponent(
  {
    color,
    state = "idle",
    expression,
    size = 44,
    label,
    motion = "none",
    motionKey = 0,
    turn,
    gaze,
    spring,
    eyeScale,
    showMouth,
    mouthStroke,
    forward = true,
    lookAround,
    trackPointer = true,
    animated = true,
  }: BotMascotProps,
  ref: React.Ref<BotMascotHandle>,
) {
  const inner = useRef<CursorAvatarHandle>(null);
  useImperativeHandle(ref, () => ({
    blink: () => inner.current?.blink(),
    spin: (durationMs?: number) => inner.current?.spin(durationMs),
    setExpression: (index: number) => inner.current?.setExpression(index),
  }));

  // A one-shot motion borrows the state for a moment, then hands it back.
  const [motionState, setMotionState] = useState<BotState | null>(null);
  useEffect(() => {
    if (motion === "none" || !animated) return;
    const beat = MOTION_FACE[motion];
    if (!beat) return;
    if (beat.blink) inner.current?.blink();
    if (beat.spin) inner.current?.spin(beat.spin);
    if (!beat.state) return;
    setMotionState(beat.state);
    const timer = setTimeout(() => setMotionState(null), MOTION_FACE_MS);
    return () => clearTimeout(timer);
  }, [motion, motionKey, animated]);

  // Pointer-follow gaze, composed with any gaze the caller pins.
  const [pointer, setPointer] = useState({ x: 0, y: 0 });
  const range = forward ? POINTER_GAZE.forward : POINTER_GAZE.authored;
  const onPointerMove = (event: ReactPointerEvent<HTMLSpanElement>) => {
    if (!trackPointer || !animated) return;
    const rect = event.currentTarget.getBoundingClientRect();
    setPointer({
      x: Math.max(-1, Math.min(1, ((event.clientX - rect.left) / rect.width) * 2 - 1)) * range,
      y: Math.max(-1, Math.min(1, ((event.clientY - rect.top) / rect.height) * 2 - 1)) * range,
    });
  };
  const onPointerLeave = () => setPointer({ x: 0, y: 0 });

  return (
    <span
      className="inline-flex shrink-0"
      onPointerMove={trackPointer && animated ? onPointerMove : undefined}
      onPointerLeave={trackPointer && animated ? onPointerLeave : undefined}
    >
      <CursorAvatar
        ref={inner}
        state={mapBotStateToCursorAvatarState(motionState ?? state)}
        expression={expression}
        size={size}
        silhouette={GRADIENT_SILHOUETTE}
        gradient={gradientFor(color)}
        title={label ?? null}
        lookAround={lookAround ?? (forward ? 0 : 1)}
        gaze={{ x: (gaze?.x ?? 0) + pointer.x, y: (gaze?.y ?? 0) + pointer.y }}
        turn={turn}
        spring={spring}
        eyeScale={eyeScale}
        showMouth={showMouth}
        mouthStroke={mouthStroke}
        paused={!animated}
      />
    </span>
  );
}

export const BotMascot = memo(forwardRef(BotMascotComponent));

export type BotAvatarProps = Omit<BotMascotProps, "color"> & {
  bot: {
    /** The bot's id, which is how the speech snapshot names the bot talking. */
    id?: string;
    name?: string;
    color: BotColor;
    avatarUrl?: string | null;
    avatarCrop?: BotAvatarCrop;
    recolorable?: BotAvatarRecolorableInput;
  };
};

/**
 * The one renderer for a bot's chosen profile image. Malformed persisted
 * values and images that fail to load both fall back to the animated mascot,
 * so an old/corrupt profile can never leave a broken-image icon in the app.
 */
export function BotAvatar({ bot, size = 44, label, ...mascotProps }: BotAvatarProps) {
  const profile = botAvatarProfile(bot);
  const [imageFailed, setImageFailed] = useState(false);

  // A bot that is speaking is drawn as speaking, whatever else it is doing,
  // because a moving mouth is the thing a listener is watching.  The speaker
  // is a window-wide singleton, so this is the one place that can tell
  // whether this bot is the one talking.
  //
  // The subscription is narrow on purpose.  A screen can hold a long list of
  // avatars, and the speech snapshot is replaced on every caption, so every
  // avatar that read all of it re-rendered on every line of a spoken reply.
  // Reading only the name of the speaking bot means an avatar re-renders
  // when its own bot starts or stops talking, and not otherwise.
  const speakingBotId = useSpeakingBotId();
  const state = stateWithSpeech(mascotProps.state, speakingBotId, bot.id);

  useEffect(() => setImageFailed(false), [profile.avatarUrl]);

  if (profile.avatarCrop === "tvface") {
    return (
      <TVFaceAvatar
        state={state}
        color={bot.color}
        size={size}
        label={label ?? bot.name}
        animated={mascotProps.animated}
      />
    );
  }

  // The corner radius of an image crop.  It is worked out before the
  // branches because the animated crop needs it too: that crop is not a crop
  // at all, it plays the file's own frames, and the artwork is drawn whole.
  const radius =
    profile.avatarCrop === "circle"
      ? "50%"
      : profile.avatarCrop === "rounded"
        ? "22%"
        : "0";

  if (profile.avatarCrop === "animated" && profile.avatarUrl && !imageFailed) {
    // A one-file animated avatar.  The component draws the ordinary image
    // until the file proves it carries a manifest, so an avatar that turns
    // out to be a plain picture looks exactly as it always did.
    return (
      <AnimatedFileAvatar
        src={profile.avatarUrl}
        state={state}
        size={size}
        alt={label ?? (bot.name ? `${bot.name} avatar` : "Bot avatar")}
        radius={radius}
        animated={mascotProps.animated}
        color={bot.color}
        recolorable={normalizeAvatarRecolorable(bot.recolorable) ?? "none"}
        onError={() => setImageFailed(true)}
      />
    );
  }

  if (profile.avatarCrop === "mascot" || !profile.avatarUrl || imageFailed) {
    return (
      <BotMascot
        {...mascotProps}
        state={state}
        color={bot.color}
        size={size}
        label={label ?? bot.name}
      />
    );
  }

  return (
    <img
      src={profile.avatarUrl}
      alt={label ?? (bot.name ? `${bot.name} avatar` : "Bot avatar")}
      width={size}
      height={size}
      draggable={false}
      onError={() => setImageFailed(true)}
      className="block shrink-0 bg-raised object-cover"
      style={{ width: size, height: size, borderRadius: radius }}
    />
  );
}

export function GroupAvatar({ group, size = 44, label }: { group: import("@/state/store").Group, size?: number, label?: string }) {
  if (!group.avatarUrl) {
    return (
      <div className="flex items-center justify-center bg-control text-ink-secondary" style={{ width: size, height: size, borderRadius: "50%" }}>
        <span className="font-semibold text-[13px]">{group.name.slice(0, 2).toUpperCase()}</span>
      </div>
    );
  }
  const radius =
    group.avatarCrop === "circle"
      ? "50%"
      : group.avatarCrop === "rounded"
        ? "22%"
        : "0";
  return (
    <div className="relative shrink-0 overflow-hidden" style={{ width: size, height: size, borderRadius: radius }}>
      <img src={group.avatarUrl} alt={label ?? group.name} className="size-full object-cover" />
    </div>
  );
}

export function InitialsAvatar({
  initials,
  size = 32,
}: {
  initials: string;
  size?: number;
}) {
  return (
    <div
      className="flex shrink-0 items-center justify-center rounded-full bg-raised text-ink-secondary font-medium"
      style={{ width: size, height: size, fontSize: size * 0.38 }}
    >
      {initials}
    </div>
  );
}



/** @deprecated Temporary alias during the Maus → Bot rebrand. Prefer BotMascot. */
export const MausAvatar = BotMascot;
export type MausAvatarProps = BotMascotProps;
export type MausAvatarHandle = BotMascotHandle;
