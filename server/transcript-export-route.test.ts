import { mkdirSync, realpathSync, writeFileSync } from "node:fs";
import { homedir, tmpdir } from "node:os";
import { basename, dirname, join } from "node:path";
import { setTimeout as delay } from "node:timers/promises";
import { fileURLToPath } from "node:url";
import { expect, it } from "vitest";

import { DATA_DIR } from "./config.ts";
import { closeMessageDb } from "./message-db.ts";
import { Store } from "./store.ts";
import { spawnDetached, waitForExit } from "./testing/cleanup.ts";
import { harnessReady } from "./testing/harness-ready.ts";
import { freePortBlock } from "./testing/ports.ts";

it("exports visible bot and Room messages without sending attachment paths in Markdown", { timeout: 60_000 }, async () => {
  const home = homedir();
  // Fail closed unless the Vitest setup installed its own temporary home.
  const resolvedHome = realpathSync(home);
  expect(basename(resolvedHome)).toMatch(/^omb-test-home-[A-Za-z0-9]{6}$/);
  expect(dirname(resolvedHome)).toBe(realpathSync(tmpdir()));
  expect(DATA_DIR).toBe(join(home, ".botfleet"));
  const port = await freePortBlock([0, 1]);
  const base = `http://127.0.0.1:${port}`;
  const userPath = "/fixture/private-uploads/user-image.png";
  const botPath = "C:\\fixture\\private-uploads\\reply.pdf";
  const roomPath = "/api/attachments/room-notes.md";
  const roomTitle = '<attached-file path="/fixture/private-title/notes.md" />';
  const example = '```xml\n<attached-file path="/example/code-sample.md" />\n```';
  const userText = `## Résumé 🧪\r\n\r\n<attached-image path="${userPath}" />  \r\n`;
  const botText = `Here is the report.\n\n${example}\n\n<attached-file path="${botPath}" />`;
  const roomText = `<attached-file path="${roomPath}" />\n\nRoom prose.`;

  mkdirSync(DATA_DIR, { recursive: true });
  expect(realpathSync(DATA_DIR)).toBe(join(resolvedHome, ".botfleet"));
  writeFileSync(join(DATA_DIR, "config.json"), JSON.stringify({
    instances: { fixture: { driver: "not-a-real-driver", displayName: "Fixture" } },
  }));
  const store = new Store(() => ({ instanceId: "fixture", model: "fixture" }));
  const bot = store.createBot({ name: "Export Fixture" }, { seedMessages: false });
  const room = store.createGroup("Export Room", [bot.id]);
  try {
    store.renameGroupTask(room.id, room.threadId, roomTitle);
    const user = store.appendMessage(bot.threadId, { role: "user", kind: "text", text: userText });
    store.appendMessage(bot.threadId, { role: "bot", kind: "text", text: "Abandoned branch" });
    store.appendMessage(bot.threadId, { role: "bot", kind: "text", text: botText, parentId: user.id });
    store.appendMessage(room.threadId, {
      role: "bot", kind: "text", text: roomText, from: { botId: bot.id, name: bot.name, color: "blue" },
    });
    store.flushBotsNow();
  } finally {
    closeMessageDb();
  }

  const child = spawnDetached(process.execPath, [fileURLToPath(new URL("./index.ts", import.meta.url))], {
    cwd: fileURLToPath(new URL("../", import.meta.url)),
    env: {
      PATH: process.env.PATH,
      SystemRoot: process.env.SystemRoot,
      HOME: home,
      USERPROFILE: home,
      OMB_DATA_DIR: DATA_DIR,
      OMB_PORT: String(port),
      OMB_WEBHOOK_PORT: String(port + 1),
      OMB_STATIC_DIR: home,
      OMB_DISABLE_ANTIGRAVITY_QUOTA: "1",
    },
    stdio: "ignore",
  });
  try {
    const deadline = Date.now() + 45_000;
    while (!await harnessReady(base, 1_000)) {
      if (child.exitCode !== null || Date.now() >= deadline) throw new Error("Export fixture failed to start");
      await delay(100);
    }

    const fetchExport = (threadID: string, query = "", headers?: Record<string, string>) =>
      fetch(`${base}/api/threads/${threadID}/export${query}`, { headers, signal: AbortSignal.timeout(5_000) });
    const denied = await fetchExport(bot.threadId, "", { origin: "https://unrelated.invalid" });
    expect(denied.status).toBe(403);
    await denied.text();
    const markdown = await fetchExport(bot.threadId);
    expect(markdown.status).toBe(200);
    expect(markdown.headers.get("content-disposition")).toMatch(/\.md"$/);
    const contents = await markdown.text();
    expect(contents).toContain("## Résumé 🧪\r\n\r\nuser-image.png  \r\n");
    expect(contents).toContain(`Here is the report.\n\n${example}\n\nreply.pdf`);
    expect(contents).not.toContain(userPath);
    expect(contents).not.toContain(botPath);
    expect(contents).not.toContain("Abandoned branch");

    const structured = await fetchExport(bot.threadId, "?format=json");
    expect(structured.status).toBe(200);
    const json = await structured.json();
    expect(json).toMatchObject({ threadId: bot.threadId, messages: [{ text: userText }, { text: botText }] });

    const roomMarkdown = await fetchExport(room.threadId);
    expect(roomMarkdown.status).toBe(200);
    expect(roomMarkdown.headers.get("content-disposition")).toBe('attachment; filename="notesmd.md"');
    const roomContents = await roomMarkdown.text();
    expect(roomContents).toBe(`# notes.md\n\n**${bot.name}:**\n\nroom-notes.md\n\nRoom prose.\n`);

    const roomJSON = await fetchExport(room.threadId, "?format=json");
    expect(roomJSON.status).toBe(200);
    expect(await roomJSON.json()).toMatchObject({
      name: roomTitle, threadId: room.threadId, messages: [{ text: roomText }],
    });
  } finally {
    await waitForExit(child, { signal: "SIGTERM" });
  }
});
