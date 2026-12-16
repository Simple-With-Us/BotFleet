import { describe, expect, it, vi } from "vitest";
import { archiveBlocked, createThreadArchiveClient, partitionThreadArchive } from "./thread-archive";

const task = { threadId: "thread-7", supportsThreadArchive: true };
const archivedTask = { ...task, archivedAt: 27 };

describe("archive presentation", () => {
  it("keeps the viewed archive visible and hides archived siblings", () => {
    const tasks = [{ threadId: "old", archivedAt: 0 }, archivedTask, { threadId: "active" }];
    expect(partitionThreadArchive(tasks, "thread-7")).toEqual({
      visible: [archivedTask, { threadId: "active" }],
      archived: [tasks[0], archivedTask],
    });
    expect(partitionThreadArchive(tasks, "active").visible).toEqual([{ threadId: "active" }]);
  });

  it("identifies a live active conversation or held routine without blocking its siblings", () => {
    const bot = { threadId: "active", busy: true };
    const runs = [{ threadId: "routine", status: "waiting" }] satisfies Parameters<typeof archiveBlocked>[2];
    expect(archiveBlocked(bot, "active", runs)).toBe(true);
    expect(archiveBlocked(bot, "routine", runs)).toBe(true);
    expect(archiveBlocked(bot, "idle", runs)).toBe(false);
  });
});

describe("the archive task PATCH", () => {
  it("does not send a request to a legacy host that could treat it as a rename", async () => {
    const request = vi.fn<typeof fetch>();
    const client = createThreadArchiveClient(request);
    await expect(client.setArchived("bot", { threadId: task.threadId }, true)).rejects.toThrow("does not support");
    await expect(client.setArchived("bot", { threadId: task.threadId, archivedAt: 27 }, false)).rejects.toThrow("does not support");
    expect(request).not.toHaveBeenCalled();
  });

  it("sends only the archive boolean and accepts the matching server echo", async () => {
    const request = vi.fn<typeof fetch>()
      .mockResolvedValueOnce(Response.json({ task: archivedTask }))
      .mockResolvedValueOnce(Response.json({ task }));
    const client = createThreadArchiveClient(request);
    await expect(client.setArchived("bot", task, true)).resolves.toEqual(archivedTask);
    await expect(client.setArchived("bot", archivedTask, false)).resolves.toEqual(task);
    expect(request.mock.calls.map(([url, init]) => [url, init?.method, init?.body])).toEqual([
      ["/api/bots/bot/tasks/thread-7", "PATCH", '{"archived":true}'],
      ["/api/bots/bot/tasks/thread-7", "PATCH", '{"archived":false}'],
    ]);
  });

  it("reports the host refusal and rejects unconfirmed or wrong-thread receipts", async () => {
    const request = vi.fn<typeof fetch>()
      .mockResolvedValueOnce(Response.json({ error: "this task is running or waiting on a request" }, { status: 409 }))
      .mockResolvedValueOnce(Response.json({ task }))
      .mockResolvedValueOnce(Response.json({ task: { ...archivedTask, threadId: "different-thread" } }))
      .mockResolvedValueOnce(Response.json({ task: { threadId: "thread-7" } }));
    const client = createThreadArchiveClient(request);
    await expect(client.setArchived("bot", task, true)).rejects.toThrow("running or waiting");
    await expect(client.setArchived("bot", task, true)).rejects.toThrow("did not confirm");
    await expect(client.setArchived("bot", task, true)).rejects.toThrow("did not confirm");
    await expect(client.setArchived("bot", archivedTask, false)).rejects.toThrow("did not confirm");
  });

  it("drops a late reply from the old host and deduplicates a pending task mutation", async () => {
    let reply: (response: Response) => void = () => {};
    const delayed = new Promise<Response>((resolve) => { reply = resolve; });
    const request = vi.fn<typeof fetch>()
      .mockReturnValueOnce(delayed)
      .mockResolvedValueOnce(Response.json({ task: { ...archivedTask, archivedAt: 42 } }));
    const client = createThreadArchiveClient(request);
    const pending = client.setArchived("bot", task, true);
    await expect(client.setArchived("bot", task, true)).resolves.toBeUndefined();
    expect(request).toHaveBeenCalledTimes(1);
    client.reset();
    expect(request.mock.calls[0]?.[1]?.signal?.aborted).toBe(true);
    reply(Response.json({ task: archivedTask }));
    await expect(pending).resolves.toBeUndefined();
    await expect(client.setArchived("bot", task, true)).resolves.toMatchObject({ archivedAt: 42 });
  });
});
