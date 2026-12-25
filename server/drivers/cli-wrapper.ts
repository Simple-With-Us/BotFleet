import type { ChildProcess } from "node:child_process";
import { homedir } from "node:os";

import { z } from "zod";

import type {
  DriverCreateInput,
  ProviderAdapter,
  ProviderDriver,
  ProviderInstance,
  ProviderSnapshot,
  RuntimeEvent,
  RuntimeEventListener,
  SendTurnInput,
  TurnStartResult,
} from "../contracts.ts";
import { newEventId, newId } from "../contracts.ts";
import { awaitSeatCredentials, launchedChildCredentials, primeSeatCredentials, seatCredentialsReady } from "../child-credentials.ts";
import { PROVIDER_CREDENTIAL_ENV, stripWorkspaceCredentialEnv } from "../config.ts";
import { augmentedPath } from "../env-path.ts";
import { describeSpawnFailure, execCli, isProbeTimeout, killCliTree, spawnCli } from "../procs.ts";

/** The longest prompt that may ride in argv.  ARG_MAX is megabytes on Linux
 * but the whole Windows command line is one 32KB buffer, and a prompt that
 * long means the caller inlined a transcript that `passPromptAs: "stdin"`
 * exists for (claude.ts carries the same rule in a comment).  Over the cap
 * the turn fails in words instead of an E2BIG spawn error nobody can read. */
const MAX_PROMPT_ARG_BYTES = 32_000;

/** Runtime config is a contract boundary, so it is parsed rather than
 * asserted.  Every field defaults, so an instance saved with no config still
 * decodes; a field saved with the wrong type is rejected, and registry.ts
 * turns that rejection into a shadow entry whose reason is this error.
 *
 * Unknown keys are rejected too, because a typo (`commmand`) would otherwise
 * decode to the default `echo` and quietly run the wrong program.  The
 * exception is the keys the harness writes into EVERY instance's config,
 * whatever its driver: the Engines page stores `fullAuto` (Bypass permissions)
 * and `cli`, and the credential flow stores `key` and `credentialStorage`
 * (`patchInstanceConfig` in server/config.ts).  The wrapper owns none of them,
 * so it accepts and drops them; a strict schema that refused them turned a
 * ticked checkbox into a shadow entry that took the engine offline. */
export const CliWrapperConfigSchema = z
  .object({
    command: z.string().min(1).default("echo"),
    args: z.array(z.string()).default([]),
    passPromptAs: z.enum(["stdin", "arg"]).default("arg"),
    fullAuto: z.boolean().optional(),
    cli: z.string().optional(),
    key: z.string().optional(),
    credentialStorage: z.string().optional(),
  })
  .strict()
  .transform(({ command, args, passPromptAs }) => ({ command, args, passPromptAs }));

export type CliWrapperConfig = z.infer<typeof CliWrapperConfigSchema>;

/** Variables a wrapped CLI inherits from the harness, compared upper-cased
 * because Windows spells them `SystemRoot` and `Path`.  Locale, terminal,
 * temp-dir, proxy and certificate settings that programs read to behave, plus
 * the handful Windows needs to start any process.  `PATH` is deliberately
 * absent: the driver sets it from `augmentedPath()`.  Nothing here is a
 * credential. */
const WRAPPER_INHERITED_ENV = new Set([
  "HOME", "USER", "LOGNAME", "SHELL", "LANG", "LANGUAGE", "TZ", "TERM", "COLORTERM", "NO_COLOR",
  "TMPDIR", "TMP", "TEMP",
  "HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "NO_PROXY",
  "SSL_CERT_FILE", "SSL_CERT_DIR", "NODE_EXTRA_CA_CERTS", "REQUESTS_CA_BUNDLE", "CURL_CA_BUNDLE",
  "SYSTEMROOT", "SYSTEMDRIVE", "WINDIR", "COMSPEC", "PATHEXT", "USERPROFILE", "USERNAME",
  "APPDATA", "LOCALAPPDATA", "PROGRAMDATA", "PROGRAMFILES", "PROGRAMFILES(X86)", "PROGRAMW6432",
  "HOMEDRIVE", "HOMEPATH", "COMPUTERNAME", "OS", "PROCESSOR_ARCHITECTURE", "NUMBER_OF_PROCESSORS",
]);

/** Prefixes for whole families of non-secret variables (`LC_ALL`, `XDG_CONFIG_HOME`). */
const WRAPPER_INHERITED_ENV_PREFIXES = ["LC_", "XDG_"];

/** The part of the harness environment a wrapped CLI may see: an allowlist, so
 * a variable nobody has named yet is withheld rather than leaked. */
export function wrapperBaseEnvironment(source: NodeJS.ProcessEnv = process.env) {
  return Object.fromEntries(
    Object.entries(source).flatMap(([name, value]) => {
      const upper = name.toUpperCase();
      const inherited =
        WRAPPER_INHERITED_ENV.has(upper) || WRAPPER_INHERITED_ENV_PREFIXES.some((prefix) => upper.startsWith(prefix));
      return value !== undefined && inherited ? [[name, value] as const] : [];
    }),
  );
}

export const CliWrapperDriver: ProviderDriver<CliWrapperConfig> = {
  driverKind: "cli-wrapper",
  metadata: {
    displayName: "Generic CLI Wrapper",
    supportsMultipleInstances: true,
    // The wrapper's `capabilities` block declares no channel and no image
    // input, and its `respondToRequest` returns "unavailable" outright — this
    // engine has no asks to answer because BotFleet never hands it one.  So
    // every derivable matrix cell is a genuine "no" here rather than an
    // unknown, and the row can say that.
    channelWiring: { agentsMcp: false, computerMcp: false, composioMcp: false, localComputerMcp: false, images: false },
  },
  models: {
    default: "default",
    options: [{ id: "default", label: "Default CLI" }],
  },
  defaultConfig(): CliWrapperConfig {
    return { command: "echo", args: ["CLI Wrapper not configured"], passPromptAs: "arg" };
  },
  decodeConfig(raw: unknown): CliWrapperConfig {
    return CliWrapperConfigSchema.parse(raw ?? {});
  },
  async create(input: DriverCreateInput<CliWrapperConfig>): Promise<ProviderInstance> {
    const { config, instanceId, displayName } = input;
    const listeners = new Set<RuntimeEventListener>();
    // Every child this instance spawned, keyed by thread, so an interrupt or
    // a teardown can reach the process instead of leaking it for the life of
    // the server.
    const children = new Map<string, ChildProcess>();
    const cancelledThreads = new Set<string>();

    const emit = (event: RuntimeEvent) => {
      for (const listener of listeners) {
        listener(event);
      }
    };

    // The wrapped CLI is an arbitrary executable.  It gets the PATH the app
    // resolves CLIs with, a short list of non-secret variables every program
    // needs (`wrapperBaseEnvironment`), and the instance's own approved
    // environment.  It does NOT get the rest of process.env: a scrub list can
    // only name the credentials someone already thought of, and a GitHub,
    // Sentry or webhook token added later would ride into an unknown binary
    // until somebody noticed.  The scrubs below stay as a second line for
    // anything the instance environment itself carries.
    const childEnv = (): Record<string, string | undefined> => {
      const env: Record<string, string | undefined> = {
        ...wrapperBaseEnvironment(),
        ...input.environment,
        PATH: augmentedPath(),
      };
      stripWorkspaceCredentialEnv(env);
      for (const key of PROVIDER_CREDENTIAL_ENV) delete env[key];
      return env;
    };

    const killThread = (threadId: string): void => {
      const child = children.get(threadId);
      if (!child) return;
      cancelledThreads.add(threadId);
      children.delete(threadId);
      try {
        killCliTree(child);
      } catch {
        // Already gone, or never got a pid.  The turn is settled either way.
      }
    };

    // One probe per instance, so the snapshot reports whether the configured
    // command actually resolves instead of a hardcoded "available" that fails
    // only at turn time (pi.ts probes the same way at pi.ts:975).
    let probePromise: Promise<ProviderSnapshot> | null = null;
    const probeCommand = (): Promise<ProviderSnapshot> => {
      if (!probePromise) {
        probePromise = new Promise<ProviderSnapshot>((resolve) => {
          execCli(
            config.command,
            [...config.args, "--version"],
            {
              env: childEnv(),
              // The probe runs where a turn with no folder of its own would
              // run, so the diagnosis below is about the same folder the
              // spawn would use.
              cwd: homedir(),
              timeout: 10_000,
              killSignal: "SIGKILL",
              maxBuffer: 1024 * 64,
            },
            (err, stdout) => {
              if (!err) {
                const version = stdout.trim().split("\n")[0] || null;
                resolve({ state: "available", authenticated: true, version });
                return;
              }
              if (isProbeTimeout(err)) {
                resolve({
                  state: "unavailable",
                  transient: true,
                  reason: `\`${config.command}\` did not answer in time`,
                });
                return;
              }
              const failure = describeSpawnFailure(err as NodeJS.ErrnoException, config.command, homedir());
              resolve({ state: "unavailable", reason: failure.message });
            },
          );
        });
      }
      return probePromise;
    };

    const adapter: ProviderAdapter = {
      provider: "cli-wrapper",
      capabilities: {
        sessionModelSwitch: "unsupported",
        // A wrapped command prints text and nothing else: no asks, no tool
        // steps, so there is no action auto-review could see.
        reviewHook: "none",
      },
      async sendTurn(turnInput: SendTurnInput): Promise<TurnStartResult> {
        const turnId = newId();
        const { threadId } = turnInput;

        const base = () => ({
          eventId: newEventId(),
          provider: "cli-wrapper" as const,
          providerInstanceId: instanceId,
          createdAt: new Date().toISOString(),
          turnId,
          threadId,
        });

        // The seat's CLI login is read in the BACKGROUND, and the read is
        // started here, before the guard:  the guard and the registration
        // that follows it have to stay free of `await`, or a second turn on
        // this thread would walk through the guard the first one already
        // passed.
        primeSeatCredentials(turnInput.launchIdentity?.seat);
      // The seat's credential read is started here, before the guard, so
      // it may still be in flight.  Waiting for it before the guard
      // keeps the slot free while the vault answers and leaves the
      // guard and the registration that follows it atomic.
      if (!seatCredentialsReady(turnInput.launchIdentity?.seat)) await awaitSeatCredentials(turnInput.launchIdentity?.seat);
        if (children.has(threadId)) throw new Error("a turn is already running on this thread");

        // Every driver opens its turn here, and sentry-ai.ts opens the
        // gen_ai.invoke_agent span on this event, so without it the driver
        // is untraced and index.ts's turnStats.started is skipped.
        emit({ ...base(), type: "turn.started" });

        // One terminal event per turn, whichever of `error` and `close` lands
        // first: a failed spawn fires BOTH, and a second turn.completed
        // re-runs the harness settle path and the failover chain (codex.ts
        // guards the same way).
        let settled = false;
        const settle = (ok: boolean, stopReason?: string): void => {
          if (settled) return;
          settled = true;
          children.delete(threadId);
          const wasCancelled = cancelledThreads.delete(threadId);
          const resolvedStopReason = wasCancelled ? "interrupted" : stopReason;
          emit({
            ...base(),
            type: "turn.completed",
            ok: wasCancelled ? false : ok,
            usage: { input: 0 },
            ...(resolvedStopReason ? { stopReason: resolvedStopReason } : {}),
          });
        };

        const args = [...config.args];
        if (config.passPromptAs === "arg") {
          const bytes = Buffer.byteLength(turnInput.text, "utf8");
          if (bytes > MAX_PROMPT_ARG_BYTES) {
            settle(false, "prompt_too_large");
            return { turnId, dispatched: false };
          }
          args.push(turnInput.text);
        }

        let child: ChildProcess;
        try {
          // spawnCli, not raw spawn: it resolves the Windows executable
          // (libuv ignores PATHEXT, so a bare "claude" never finds
          // claude.cmd), applies windowsHide, and attaches the stdin error
          // handler that keeps a dead child's EPIPE from killing the harness.
          child = spawnCli(config.command, args, {
            cwd: turnInput.cwd ?? homedir(),
            env: launchedChildCredentials(childEnv(), turnInput.launchIdentity, turnInput.launchIdentity?.seat),
            stdio: ["pipe", "pipe", "pipe"],
          });
        } catch (err) {
          const failure = describeSpawnFailure(
            err as NodeJS.ErrnoException,
            config.command,
            turnInput.cwd ?? homedir(),
          );
          emit({ ...base(), type: "runtime.error", ...failure });
          settle(false, "spawn_error");
          return { turnId, dispatched: false };
        }
        try {
          children.set(threadId, child);

          if (config.passPromptAs === "stdin") {
            child.stdin?.write(turnInput.text);
            child.stdin?.end();
          }
        } catch (err) {
          killThread(threadId);
          throw err;
        }

        child.stdout?.on("data", (chunk: Buffer) => {
          emit({
            ...base(),
            type: "content.delta",
            streamKind: "assistant_text",
            delta: chunk.toString("utf8"),
          });
        });

        child.stderr?.on("data", (chunk: Buffer) => {
          emit({
            ...base(),
            type: "content.delta",
            streamKind: "assistant_text",
            delta: `[stderr] ${chunk.toString("utf8")}`,
          });
        });

        child.on("close", (code) => settle(code === 0));

        child.on("error", (err) => {
          const failure = describeSpawnFailure(
            err as NodeJS.ErrnoException,
            config.command,
            turnInput.cwd ?? homedir(),
          );
          emit({ ...base(), type: "runtime.error", ...failure });
          settle(false, "spawn_error");
        });

        return { turnId };
      },
      async interruptTurn(threadId) {
        killThread(threadId);
      },
      async respondToRequest() {
        return "unavailable";
      },
      hasSession: () => false,
      stopAll: async () => {
        for (const threadId of [...children.keys()]) killThread(threadId);
      },
      onEvent: (listener) => {
        listeners.add(listener);
        return () => listeners.delete(listener);
      },
    };

    return {
      instanceId,
      driverKind: "cli-wrapper",
      displayName,
      enabled: input.enabled,
      models: CliWrapperDriver.models,
      adapter,
      async snapshot(): Promise<ProviderSnapshot> {
        return probeCommand();
      },
      async dispose() {
        await adapter.stopAll();
        listeners.clear();
      },
    };
  },
};
