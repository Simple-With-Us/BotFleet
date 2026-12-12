/** Small, injected controller so lifecycle decisions can be exercised without a VM. */
export interface ControlTarget { key: string; label: string }
export interface ControlVm {
  key: string;
  name: string;
  running: boolean;
  state: string;
  ready?: boolean;
  desktopReady?: boolean;
  problem?: string | null;
  containerName?: string;
  runtime?: string | null;
  host?: string | null;
}
export interface ControlVmState {
  container: string;
  ready?: boolean;
  desktopReady?: boolean;
  problem?: string | null;
  container_name?: string;
  runtime?: string | null;
  host?: string | null;
}
export interface ControlDeps<T extends ControlTarget> {
  /** Human label used in conflict/error wording (defaults to "Local VM"). */
  kindLabel?: string;
  targets(): T[];
  status(target: T): Promise<ControlVmState>;
  /** Optional: read every target's state in one pass, keyed by target key.
   *
   *  `status` is called once per target, and each call repeats the probes
   *  that are identical for every target: is a container runtime usable, and
   *  is the prepared desktop image there.  With N targets that is N runtime
   *  probes and N image probes for the same answers.  A caller that can share
   *  those probes passes `statusAll` and gets one shared pass instead.  A
   *  target the batch does not answer falls back to `status`. */
  statusAll?(targets: T[]): Promise<Map<string, ControlVmState>>;
  owner(target: T): string | undefined;
  busy(): boolean;
  action(action: "stop" | "run" | "start" | "restart", target: T): Promise<void>;
  afterStop(target: T): void;
}

export class ControlConflict extends Error {}

export interface ShutdownReservation { release(): void }

/**
 * What is holding a stop, named the way a person would say it.
 *
 * A bare count tells the owner that something is in flight but not what to
 * do about it: the number is a sum over ~18 kinds of work, and the Control
 * app's confirmation dialog counts only bot turns.  So a refusal could say
 * "2 active operation(s) must finish" while the dialog right above it said
 * "0 bot turn(s) are active", which reads as a contradiction rather than as
 * an explanation.  Naming the kinds turns the refusal into something the
 * owner can act on: wait for the routine, stop the bot, or quit it.
 */
export interface BlockingWork {
  /** The count of work of this kind. */
  count: number;
  /** What to call it, e.g. "routine run" or "queued message". */
  label: string;
}

/**
 * Reserve shutdown before its first await.  All callbacks are synchronous.
 *
 * `blockingWork` is optional and only shapes the refusal message: a caller
 * that cannot name its kinds still gets a correct, countable refusal.
 */
export function reserveSystemShutdown(options: {
  guard(): void;
  activeWorkCount(): number;
  /** The kinds of work in flight, for a refusal the owner can act on. */
  blockingWork?(): BlockingWork[];
  /** When the caller can stop the work in flight itself, the count is not a
   *  refusal but the work its graceful stop has to settle.  Without it the
   *  refusal stands, which is the safe default:  the count is a refusal
   *  whenever the caller cannot say what would happen to the work. */
  canStopGracefully?(): boolean;
  /** The message the owner reads when the work in flight is a refusal.
   *
   *  The default counts the work and names its kinds.  A caller that knows
   *  more than a count (a graceful stop knows which kinds it can carry
   *  across the restart and which it cannot) passes its own wording, so the
   *  refusal says why the server stays up rather than that something is
   *  busy. */
  refusal?(): string;
  fence(): void;
  unfence(): void;
}): ShutdownReservation {
  options.guard();
  const count = options.activeWorkCount();
  if (count > 0 && !options.canStopGracefully?.()) {
    throw new ControlConflict(options.refusal ? options.refusal() : shutdownRefusal(count, options.blockingWork?.()));
  }
  options.fence();
  let released = false;
  return { release() {
    if (released) return;
    released = true;
    options.unfence();
  } };
}

/** The message the owner sees when a stop is refused. */
export function shutdownRefusal(count: number, blocking?: BlockingWork[]): string {
  const head = `${count} active operation(s) must finish before the server can stop`;
  const named = (blocking ?? []).filter((entry) => entry.count > 0);
  if (!named.length) return head;
  const breakdown = named.map((entry) => `${entry.count} ${entry.label}${entry.count === 1 ? "" : "s"}`).join(", ");
  return `${head}: ${breakdown}`;
}

export function createSystemControl<T extends ControlTarget>(deps: ControlDeps<T>) {
  const kindLabel = deps.kindLabel ?? "Local VM";
  const guard = (targets: T[]) => {
    if (deps.busy()) throw new ControlConflict(`a bot, ${kindLabel} setup, or lifecycle change is active`);
    const owned = targets.find((target) => deps.owner(target));
    if (owned) throw new ControlConflict(`the ${kindLabel} ${owned.label} is being used by a bot`);
  };
  const inspect = async (targets: T[]) => {
    if (deps.statusAll) {
      const shared = await deps.statusAll(targets);
      return Promise.all(targets.map(async (target) => ({
        target,
        state: shared.get(target.key) ?? await deps.status(target),
      })));
    }
    const states = await Promise.all(targets.map(async (target) => ({ target, state: await deps.status(target) })));
    return states;
  };
  return {
    guard: () => guard(deps.targets()),
    async list(): Promise<ControlVm[]> {
      return (await inspect(deps.targets())).map(({ target, state }) => {
        const vm: ControlVm = {
          key: target.key,
          name: target.label,
          running: state.container === "running",
          state: state.container,
        };
        if (state.ready !== undefined) vm.ready = state.ready;
        if (state.desktopReady !== undefined) vm.desktopReady = state.desktopReady;
        if (state.problem !== undefined) vm.problem = state.problem;
        if (state.container_name !== undefined) vm.containerName = state.container_name;
        if (state.runtime !== undefined) vm.runtime = state.runtime;
        if (state.host !== undefined) vm.host = state.host;
        return vm;
      });
    },
    async stopAll(): Promise<{ stopped: boolean; note?: string }> {
      const targets = deps.targets();
      guard(targets);
      const states = await inspect(targets);
      const failures: string[] = [];
      let stopped = false;
      for (const { target, state } of states) {
        if (state.container !== "running") continue;
        // Re-check before each mutation because a new turn may take a lease
        // while an earlier VM is stopping.
        guard(targets);
        try {
          await deps.action("stop", target);
          deps.afterStop(target);
          stopped = true;
        } catch (error) {
          failures.push(`${target.label}: ${error instanceof Error ? error.message : String(error)}`);
        }
      }
      if (failures.length) throw new Error(`${kindLabel} stop failed: ${failures.join("; ")}`);
      return { stopped };
    },
    async startShared(): Promise<ControlVm> {
      const targets = deps.targets();
      guard(targets);
      const shared = targets.find((target) => target.key === "shared");
      if (!shared) throw new ControlConflict(`the shared ${kindLabel} is unavailable`);
      const state = await deps.status(shared);
      if (state.container === "running") return { key: shared.key, name: shared.label, running: true, state: "running" };
      if (state.container === "stopped") {
        guard(targets);
        await deps.action("restart", shared);
        return { key: shared.key, name: shared.label, running: true, state: "running" };
      }
      if (state.container !== "missing" && state.container !== "created") {
        throw new ControlConflict(`This ${kindLabel} cannot safely resume.  Recreate it in Computer settings; its disk has been preserved.`);
      }
      guard(targets);
      await deps.action(state.container === "created" ? "start" : "run", shared);
      return { key: shared.key, name: shared.label, running: true, state: "running" };
    },
    async restartShared(): Promise<ControlVm> {
      const targets = deps.targets();
      guard(targets);
      const shared = targets.find((target) => target.key === "shared");
      if (!shared) throw new ControlConflict(`the shared ${kindLabel} is unavailable`);
      guard(targets);
      await deps.action("restart", shared);
      return { key: shared.key, name: shared.label, running: true, state: "running" };
    },
  };
}
