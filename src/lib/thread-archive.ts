import { z } from "zod";
import { isThreadArchived } from "../../shared/thread-archive";
import type { RoutineRun } from "./routines";

type ArchiveThread = {
  threadId: string;
  archivedAt?: number;
  supportsThreadArchive?: boolean;
};

export function partitionThreadArchive<T extends ArchiveThread>(tasks: T[], shownThreadId: string) {
  const archived = tasks.filter((task) => isThreadArchived(task.archivedAt));
  const visible = tasks.filter((task) => task.threadId === shownThreadId || !isThreadArchived(task.archivedAt));
  return { visible, archived };
}

export function archiveBlocked(
  bot: { threadId: string; busy?: boolean },
  threadId: string,
  runs: Pick<RoutineRun, "threadId" | "status">[],
): boolean {
  return (bot.busy === true && threadId === bot.threadId)
    || runs.some((run) => run.threadId === threadId && (run.status === "running" || run.status === "waiting"));
}

const errorSchema = z.object({ error: z.string() });
export type ErrorResponse = z.infer<typeof errorSchema>;
const receiptSchema = z.object({
  task: z.object({ threadId: z.string(), archivedAt: z.number().optional(), supportsThreadArchive: z.literal(true) }),
});
export type ArchiveReceipt = z.infer<typeof receiptSchema>;

function taskRoute(botId: string, threadId: string): string {
  return `/api/bots/${encodeURIComponent(botId)}/tasks/${encodeURIComponent(threadId)}`;
}

function connectionScope() {
  return {
    controller: new AbortController(),
    pending: new Set<string>(),
  };
}

/** One client per renderer. Disconnecting invalidates all pending replies. */
export function createThreadArchiveClient(request: typeof fetch = (...args) => fetch(...args)) {
  let connection = connectionScope();

  const patch = (path: string, body: string, signal: AbortSignal) =>
    request(path, { method: "PATCH", body, signal, headers: { "content-type": "application/json" } });

  return {
    reset() {
      connection.controller.abort();
      connection = connectionScope();
    },
    async setArchived(
      botId: string,
      task: ArchiveThread,
      archived: boolean,
    ): Promise<ArchiveReceipt["task"] | undefined> {
      // Older harnesses can interpret an unknown task PATCH as a rename.
      if (task.supportsThreadArchive !== true) throw new Error("This BotFleet host does not support archiving conversations.");
      const { threadId } = task;
      const current = connection;
      const { signal } = current.controller;
      const path = taskRoute(botId, threadId);
      if (current.pending.has(path)) return;
      current.pending.add(path);
      try {
        const response = await patch(path, JSON.stringify({ archived }), signal);
        const body: unknown = await response.json().catch(() => undefined);
        if (signal.aborted) return;
        if (!response.ok) {
          const failure: ErrorResponse | undefined = errorSchema.safeParse(body).data;
          throw new Error(failure?.error ?? "The host refused this conversation change.");
        }
        const receipt = receiptSchema.safeParse(body);
        const confirmed = receipt.data?.task;
        if (!confirmed || confirmed.threadId !== threadId || isThreadArchived(confirmed.archivedAt) !== archived) {
          throw new Error("The host did not confirm this conversation change.");
        }
        return confirmed;
      } catch (error) {
        if (!signal.aborted) throw error;
      } finally {
        current.pending.delete(path);
      }
    },
  };
}
