// The narrow bridge the Electron preload exposes. Absent in the browser.

import type { CompanionEndpoint } from "../lib/companion-pairing";

declare global {
type NativeSkillRecordingEvent = {
  type: "app" | "click" | "scroll" | "key" | "typing" | "clipboard" | "download";
  atMs: number;
  app?: string;
  windowTitle?: string;
  x?: number;
  y?: number;
  button?: "left" | "right" | "other";
  deltaY?: number;
  keycode?: number;
  meta?: boolean;
  control?: boolean;
  option?: boolean;
  shift?: boolean;
  /** Element identity for a click, from the accessibility tree. */
  role?: string;
  name?: string;
  identifier?: string;
  ancestry?: string[];
  /** Typed keystroke count (never the characters themselves). */
  keyCount?: number;
  /** Clipboard action kind — never its contents. */
  op?: "copy" | "cut" | "paste";
  /** Downloaded file name and its origin URLs. */
  filename?: string;
  whereFroms?: string[];
};

type SkillRecordingPayload = {
  name: string;
  description: string;
  durationMs: number;
  transcript: string;
  transcription?: { provider: "assemblyai"; model: string };
  audio?: string;
  events: Array<{
    type: "app" | "click" | "scroll" | "shortcut" | "typing" | "clipboard" | "download";
    atMs: number;
    app?: string;
    windowTitle?: string;
    direction?: "up" | "down";
    shortcut?: string;
    keyCount?: number;
    screenshot?: string;
    /** Element identity for a click. */
    role?: string;
    name?: string;
    identifier?: string;
    ancestry?: string[];
    /** Clipboard action kind — never its contents. */
    op?: "copy" | "cut" | "paste";
    /** Downloaded file name and its origin URLs. */
    filename?: string;
    whereFroms?: string[];
  }>;
};

  type DesktopCapabilities = {
    host: {
      platform: "darwin" | "linux" | "win32" | "other";
      /** The user's home folder, for showing paths as ~/… */
      homeDir?: string;
      label: string;
      session: "x11" | "wayland" | "headless" | "unknown";
      packaged: boolean;
    };
    windowChrome: "mac-inset" | "native";
    screenPreview: {
      available: boolean;
      interaction: "direct" | "portal-picker" | "none";
      reasonCode?: string;
    };
    dictation: {
      available: boolean;
      engine: "apple-speech" | "none";
      onDevice: boolean;
      personalVoice?: boolean;
      reasonCode?: string;
    };
    localComputer: {
      available: boolean;
      support: "supported" | "limited" | "unsupported";
      enabled: boolean;
      status: "disabled" | "checking" | "starting" | "ready" | "error" | "stopped" | "unavailable";
      reasonCode?: string;
      message?: string;
      driverPath?: string;
      driverVersion?: string;
      driverSource?: "bundled" | "environment" | "user-local" | "path";
      session?: "x11" | "wayland" | "headless" | "unknown";
      compositor?: "gnome-mutter";
    };
  };

  interface DesktopWorkspaceBounds {
    x: number;
    y: number;
    width: number;
    height: number;
  }

  interface DesktopWorkspaceState {
    contextId: string;
    open: boolean;
    status: "opening" | "ready" | "error" | "closed";
    interactive: boolean;
    code?: "load-failed" | "renderer-gone";
  }

  /** The build the running process reports.  There is deliberately no build
   *  number field: the Mac app carries a hand-maintained semver, so its patch
   *  component is not a build anyone can look up.  `version` is the truth. */
  interface AppRuntimeInfo {
    version: string;
    platform: string;
    arch: string;
    electron: string;
    node: string;
    packaged: boolean;
    harness: string | null;
    /** The same fields on one line, ready to copy into a bug report. */
    summary: string;
  }

  interface Window {
    ogb?: {
      platform: NodeJS.Platform;
      getCapabilities(): Promise<DesktopCapabilities>;
      onCapabilitiesChanged(cb: (capabilities: DesktopCapabilities) => void): () => void;
      appInfo?(): Promise<AppRuntimeInfo>;
      /** The companion sidecar: the one part of this app that listens off the
       * machine, so it runs as its own process and is off until switched on.
       * Every call answers with the whole state.  This is the preload's real
       * contract (electron/preload.cjs), stated once here. */
      companion?: {
        state(): Promise<CompanionState>;
        start(): Promise<CompanionState>;
        stop(): Promise<CompanionState>;
        /** Turns the hosted tunnel on or off.  The answer is the managed
         * connection's own state, not the companion's. */
        tryCloudflare(enabled: boolean): Promise<CompanionManagedConnection>;
        keepAwake(enabled: boolean): Promise<CompanionState>;
        pairing(open: boolean, expectedToken?: string): Promise<CompanionState>;
        cloudDesktop(deviceId: string, allowed: boolean): Promise<CompanionState>;
        revoke(deviceId: string): Promise<CompanionState>;
      };
      companionAccount?: {
        state(): Promise<CompanionAccountState>;
        requestCode(email: string): Promise<CompanionAccountState>;
        verifyCode(email: string, code: string): Promise<CompanionAccountState>;
        retry(): Promise<CompanionAccountState>;
        signOut(): Promise<CompanionAccountState>;
      };
      localControl: {
        status(): Promise<LinuxLocalControlStatus>;
        enable(): Promise<LinuxLocalControlStatus>;
        disable(): Promise<LinuxLocalControlStatus>;
        retry(): Promise<LinuxLocalControlStatus>;
      };
      /** Arms one user-initiated display capture request from this frame. */
      beginScreenPreviewIntent(): boolean;
      screenFrame(): Promise<string | null>;
      androidDevice?: {
        status(): Promise<AndroidDeviceStatus>;
        frame(serial: string): Promise<{ serial: string; dataUrl: string }>;
        input(serial: string, payload: AndroidDeviceInput): Promise<void>;
      };
      /** Start native dictation. Call mode supplies endpointMs so silence
       * finalizes a turn; composer dictation omits it and remains manual. */
      speechStart(options?: { endpointMs?: number }): Promise<void>;
      speechStop(): Promise<void>;
      /** Finish capture and emit the recognizer's final transcript. */
      speechFinish?(): Promise<void>;
      onSpeechTranscript(
        cb: (line: { partial?: boolean; text?: string; error?: string }) => void,
      ): () => void;
      onSpeechEnd(cb: (info: { code: number | null; reason?: string }) => void): () => void;
      personalVoice?: {
        isAvailable(): Promise<boolean>;
        list(): Promise<Array<{ id: string; name: string; locale?: string }>>;
        /** `onRange` fires as each word is about to be spoken.  `location`
         * and `length` are UTF-16 offsets into `text` (JavaScript string
         * indices); `elapsedMs` is the synthesizer's own clock since speech
         * began, or null. */
        speak(
          text: string,
          voiceId?: string,
          options?: {
            onRange?: (range: { location: number; length: number; elapsedMs: number | null }) => void;
          },
        ): Promise<void>;
        stop(): Promise<void>;
      };
      skillRecorder?: {
        permissions(): Promise<{ supported: boolean; reason?: string }>;
        start(): Promise<{ recording: boolean }>;
        stop(): Promise<{ recording: boolean }>;
        save(payload: SkillRecordingPayload): Promise<{ id: string; path: string; events: number }>;
        onEvent(cb: (event: NativeSkillRecordingEvent) => void): () => void;
        onEnd(cb: (info: { code: number | null; reason?: string }) => void): () => void;
      };
      transcription?: {
        status(): Promise<{ configured: boolean }>;
        setKey(value: string): Promise<{ configured: boolean }>;
        streamingToken(): Promise<{ token: string; expiresInSeconds: number }>;
      };
      // Speech-to-speech session tokens.  The permanent provider key stays in
      // the encrypted main-process store; the renderer only ever receives one
      // of these short-lived, single-session tokens, exactly like
      // transcription.streamingToken above.
      sts?: {
        /** Which STS providers have a credential configured. */
        status(): Promise<{ xai: boolean; gemini: boolean }>;
        xaiToken(): Promise<{ token: string; expiresInSeconds: number }>;
        geminiToken(): Promise<{ token: string; expiresInSeconds: number }>;
      };
      /** Absolute path of a dropped File ("" when the drag carried no
       * file on disk). Absent in older builds of the shell. */
      getPathForFile?(file: File): string;
      /** PNG bytes of a native-clipboard image (base64), or null when the
       * clipboard holds no image.  Absent in older builds of the shell. */
      readClipboardImage?(): Promise<{ pngBase64: string } | null>;
      /** {mic} TCC status: granted|denied|not-determined|unknown. Screen
       * status is deliberately absent — macOS 15+ caches it per-process,
       * so it lies for the whole session after a grant. */
      permStatus(): Promise<{ mic: string }>;
      /** Triggers the macOS microphone prompt; resolves true when granted. */
      permRequestMic(): Promise<boolean>;
      /** Opens System Settings on a privacy pane: mic|screen|speech|accessibility. */
      permOpenSettings(pane: "mic" | "screen" | "speech" | "accessibility"): Promise<void>;
      /** Copies an engine install command and opens a blank terminal. False
       * when no terminal could be launched; the clipboard still has it. */
      openInstallTerminal?(command: string): Promise<boolean>;
      /** Opens an http(s) link in the user's default browser. */
      openExternal?(url: string): Promise<boolean>;
      /** Recolor the native window chrome for a skin; absent on older builds. */
      applySkin?(skin: string): Promise<boolean>;
      /** Receives a GitHub package URL opened through botfleet://install. */
      onPackageInstall?(cb: (url: string) => void): () => void;
      /** Native menu bar actions dispatched from the main process. */
      onMenuAction?(cb: (action: string, payload?: unknown) => void): () => void;
      /** Updates the native Dock/taskbar unread indicator. */
      setUnreadCount?(count: number): void;
      /** Opens a live desktop as a sandboxed window owned by BotFleet. */
      desktopViewer?: {
        open(url: string, title: string, contextId: string): Promise<boolean>;
        /** Closes the live-desktop window, but only when it belongs to this bot. */
        close(contextId: string): Promise<boolean>;
        /** The current viewer state, for a panel to initialize from on mount. */
        currentState(): Promise<{ open: boolean; contextId: string | null }>;
        onState(cb: (state: { open: boolean; contextId: string | null }) => void): () => void;
      };
      /** Two Local VM viewers embedded in one app window. URLs are accepted
       * only by main-process validation and never return over this bridge. */
      desktopWorkspace?: {
        open(input: {
          contextId: string;
          url: string;
          title: string;
          bounds: DesktopWorkspaceBounds;
        }): Promise<DesktopWorkspaceState>;
        layout(items: Array<{
          contextId: string;
          bounds: DesktopWorkspaceBounds;
          visible: boolean;
        }>): Promise<boolean>;
        setInteractive(contextId: string | null): Promise<boolean>;
        close(contextId?: string): Promise<boolean>;
        onState(cb: (state: DesktopWorkspaceState) => void): () => void;
      };
      /** Native folder picker; resolves null when the user cancels.
       * `title` labels the dialog for what is being chosen. */
      pickFolder?(current?: string, title?: string): Promise<string | null>;
      /** Writes the redacted diagnostics report to a user-chosen file;
       * resolves the path, or null when cancelled. */
      exportDiagnostics?(): Promise<string | null>;
      /** Open a file directly with its default OS application. */
      openFile?(filePath: string): Promise<boolean>;
      /** Reveal a file in Finder / file manager with the file selected. */
      showInFolder?(filePath: string): Promise<boolean>;
      /** Reveal a user-chosen absolute file or folder outside ~/.botfleet. */
      revealLocalPath?(filePath: string): Promise<boolean>;
      /** Asks where to save a bot-created file (inside ~/.botfleet), copies
       * it there and reveals it. Resolves the chosen path, or null if the
       * user cancelled the dialog. */
      saveFile?(filePath: string): Promise<string | null>;
      /** Save a provider credential through Electron's OS-backed store. */
      setCredential?(
        name:
          | "composioApiKey"
          | "xaiApiKey"
          | "geminiApiKey"
          | "openaiCompatApiKey"
          | "minimaxApiKey"
          | "deepseekApiKey"
          | "boxToken"
          | "opencodeGoApiKey"
          | "ttsKey"
          | "openaiImageApiKey"
          | "infisicalClientSecret"
          | "infisicalReadToken"
          | "infisicalWriteToken",
        value: string,
        provider?: "minimax" | "system",
      ): Promise<ConfigStatus>;
      /** Save a user-added custom engine's API key through the same
       * OS-backed store `setCredential` uses — a sibling method, not a name
       * in that fixed union, because a custom engine's instance id is
       * dynamic (operator-chosen at creation) rather than one of
       * setCredential's known singleton slots. Call after the instance
       * already exists (POST /api/instances returns its id): the key never
       * lands in config.json, only in credentials.bin and the live running
       * instance's process-local environment. */
      setInstanceCredential?(instanceId: string, value: string): Promise<void>;
      /** Purge a deleted custom engine's key from the encrypted store
       * WITHOUT touching the live harness — unlike setInstanceCredential,
       * which PATCHes the live instance and would reload that provider
       * (settling any busy bot as no-longer-busy and defeating the delete
       * route's own busy-bot guard if called before the delete). Call AFTER
       * the instance is already gone, so a later engine that reuses the
       * same name (same slug, same instance id) cannot inherit this key on
       * the next app launch. */
      clearInstanceCredential?(instanceId: string): Promise<void>;
      /** In-app auto-update (packaged app only; dormant in dev). onState
       * fires immediately with the current state, then on transitions. */
      updater?: {
        check(): Promise<void>;
        download(): Promise<void>;
        /** quit-and-install the downloaded update */
        install(): Promise<void>;
        /** Mac-only: run ~/apps/update-botfleet.sh when GitHub has no latest-mac.yml. */
        local?(): Promise<void>;
        setEnabled?(enabled: boolean): Promise<void>;
        onState(cb: (s: UpdaterState) => void): () => void;
      };
      dialog?: {
        showOpenDialog(options: any): Promise<{ canceled: boolean; filePaths: string[] }>;
      };
    };
  }
}

export interface LinuxLocalControlStatus {
  enabled: boolean;
  status: "disabled" | "checking" | "starting" | "ready" | "error" | "stopped" | "unavailable";
  reasonCode?: string;
  message?: string;
  driverPath?: string;
  driverVersion?: string;
  driverSource?: "bundled" | "environment" | "user-local" | "path";
  session?: "x11" | "wayland" | "headless" | "unknown";
  compositor?: "gnome-mutter";
  warnings?: Array<{ label: string; status: string; message: string; detail?: string }>;
}

export interface UpdaterState {
  status:
    | "idle"
    | "checking"
    | "available"
    | "downloading"
    | "downloaded"
    | "installing"
    | "error";
  version?: string;
  percent?: number;
  message?: string;
  /** True when this Mac has ~/apps/update-botfleet.sh (owner local rebuild). */
  canLocalUpdate?: boolean;
}

export interface CompanionPhoneDevice {
  id: string;
  name: string;
  createdAt: number;
  lastSeenAt: number;
  cloudDesktopAccess: boolean;
}

/** The companion sidecar's whole state, as the preload hands it over. */
export interface CompanionState {
  enabled: boolean;
  keepAwake: boolean;
  port: number;
  devices: CompanionPhoneDevice[];
  connectedDeviceIds?: string[];
  /** The open pairing, if there is one.
   *
   *  `code` is the six digits the user reads to their phone.  `token` is the
   *  high-entropy half of the pairing link the phone scans, so it is in the
   *  renderer's hands on purpose:  the renderer builds that link and draws
   *  it as a QR code for the user to scan with their own phone.  It is a
   *  short-lived, single-use handoff credential and not a stored secret, and
   *  moving it to the main process would not keep it out of the renderer,
   *  because the renderer draws the link that carries it. */
  pairing: { code: string; token: string; expiresAt: number } | null;
  addresses?: string[];
  tailscale?: string;
  tailnetName?: string;
  lan?: string | null;
  hosts?: string[];
  endpoints?: CompanionEndpoint[];
  discovery?: { advertising: boolean; name: string };
  error?: string;
  /** The hosted tunnel, when the desktop app manages one. */
  managedConnection?: CompanionManagedConnection;
}

/** The hosted tunnel the companion can be reached through. */
export interface CompanionManagedConnection {
  status: string;
  configured: boolean;
  ready: boolean;
  /** The free, temporary tunnel URL.  It changes every time the app
   *  restarts, and it is absent while the tunnel is not up. */
  url?: string;
  /** The permanent hosted address.  It is not a free URL and does not
   *  change on restart, so it never belongs under the free one. */
  endpoint?: string;
  retryInMs?: number;
  error?: string;
}

export interface CompanionAccountState {
  available: boolean;
  /** False only when this build has no hosted control plane at all; the
   * sign-in card is then hidden rather than shown as "needs attention". */
  configured?: boolean;
  status: "signed-out" | "connecting" | "ready" | "error";
  email?: string;
  endpoint?: string;
  message?: string;
}

export type AndroidUsbDevice = {
  serial: string;
  state: string;
  connection: "usb";
  model: string;
  product?: string;
  transportId?: string;
};

export type AndroidDeviceStatus = {
  available: boolean;
  reasonCode?: "adb-unavailable" | "adb-failed";
  message?: string;
  devices: AndroidUsbDevice[];
};

export type AndroidDeviceInput =
  | { type: "tap"; x: number; y: number; width: number; height: number }
  | {
      type: "swipe";
      fromX: number;
      fromY: number;
      toX: number;
      toY: number;
      durationMs: number;
      width: number;
      height: number;
    }
  | { type: "key"; key: string; width?: number; height?: number }
  | { type: "text"; text: string; width?: number; height?: number };
