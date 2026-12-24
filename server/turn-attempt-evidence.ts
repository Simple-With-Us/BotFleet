import { hostname } from "node:os";

import type { Message } from "./store.ts";
import { redactSecretsInText } from "./redact.ts";

type Activity = NonNullable<Message["tool"]>;

/** Evidence from the running container inspect, never from the image tag. */
export interface RunningLocalVm {
  guest: string;
  imageId: string;
}

function machineName(name: string | undefined): string {
  return name && /^[a-z0-9][a-z0-9._-]{0,252}$/i.test(name) ? name : "unknown";
}

export function runningLocalVm(guest: string | undefined, image: string | undefined): RunningLocalVm {
  const digest = image?.trim();
  const imageId = digest && /^(?:sha256:)?[a-f0-9]{64}$/i.test(digest)
    ? `sha256:${digest.replace(/^sha256:/i, "").toLowerCase()}`
    : "unknown";
  return { guest: machineName(guest), imageId };
}

/** These CLI/ACP engines spawn their CLI on the harness host. Local VM computer
 * tools are a separate process and do not move the engine into the guest. */
const LOCAL_CLI_DRIVERS = new Set([
  "antigravityAgent",
  "claudeAgent",
  "cli-wrapper",
  "codex",
  "cursorAgent",
  "deepseekAgent",
  "droidAgent",
  "dshAgent",
  "grokAgent",
  "hermesAgent",
  "kimiAgent",
  "mcodeAgent",
  "museAgent",
  "opencodeGo",
  "piAgent",
  "qwenAgent",
  "zcodeAcp",
  "zcodeAgent",
]);

export function turnAttemptLocation(driverKind: string, guest?: RunningLocalVm, host = hostname()): string {
  const executionHost = LOCAL_CLI_DRIVERS.has(driverKind) ? machineName(host) : "unknown";
  const location = `Execution host: ${executionHost}`;
  return guest
    ? `${location} · Local VM computer: ${guest.guest} · Running image: ${guest.imageId}`
    : location;
}

export function turnAttemptError(message: string, limit: number, location: string): Activity {
  const safe = redactSecretsInText(message).slice(0, limit);
  return { name: `error: ${safe}`, ok: false, detail: `${safe} · ${location}` };
}

/** One transcript row, bound to the dispatch that actually tried the fallback. */
export class FallbackAttemptReceipt {
  private readonly repliedTurnIds = new Set<string>();
  private outcome?: boolean;
  private location = turnAttemptLocation("");
  private readonly pending: Activity;
  private readonly update: (tool: Activity) => void;

  constructor(pending: Activity, update: (tool: Activity) => void) {
    this.pending = pending;
    this.update = update;
  }

  get succeeded(): boolean { return this.outcome === true; }
  get settled(): boolean { return this.outcome !== undefined; }

  recordLocation(location: string): void {
    this.location = location;
  }

  observeReply(turnId: string | undefined, text: string | undefined): void {
    if (turnId && text?.trim()) this.repliedTurnIds.add(turnId);
  }

  complete(turnId: string | undefined, ok: boolean, location: string): void {
    if (ok && turnId && this.repliedTurnIds.has(turnId)) this.settle(true, location);
    else this.fail(ok ? "No reply was returned" : "The fallback did not complete", location);
  }

  fail(reason: string, location = this.location): void {
    const failure = `${this.pending.name} · ${reason}`;
    this.settle(false, `${failure} · ${location}`);
  }

  private settle(ok: boolean, detail: string): void {
    if (this.outcome !== undefined) return;
    this.outcome = ok;
    this.update({ ...this.pending, ok, detail });
  }
}
