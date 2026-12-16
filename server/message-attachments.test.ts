import { once } from "node:events";
import { mkdtempSync, rmSync, symlinkSync, truncateSync, writeFileSync } from "node:fs";
import { createServer, type Server } from "node:http";
import type { AddressInfo } from "node:net";
import { tmpdir } from "node:os";
import { basename, dirname, join } from "node:path";
import { afterAll, beforeAll, expect, it } from "vitest";

import { createProxyHandler } from "../companion/src/proxy.ts";

const root = mkdtempSync(join(tmpdir(), "bf-message-attachments-"));
process.env.OMB_DATA_DIR = root;
const { Store } = await import("./store.ts");
const { closeMessageDb } = await import("./message-db.ts");
const { ATTACHMENTS_DIR, FILE_MAX_BYTES, saveAttachment } = await import("./attachments.ts");
const { messageAttachmentRequest, serveMessageAttachment } = await import("./message-attachments.ts");
const store = new Store(() => ({ instanceId: "fixture", model: "fixture" }));
const servers: Server[] = [];
const token = "fixture-message-attachment-token";
const headers = { authorization: `Bearer ${token}` };
const pdf = Buffer.from("%PDF-1.7\n\x00\xff\x88\r\n%%EOF", "latin1");
let harness: string;
let sidecar: string;

async function listen(server: Server) {
  servers.push(server);
  server.listen(0, "127.0.0.1");
  await once(server, "listening");
  const address = server.address();
  if (!address) throw new Error("expected a loopback fixture");
  // SAFETY: the fixture bound an IP address and port, so it is a TCP address.
  return `http://127.0.0.1:${(address as AddressInfo).port}`;
}

beforeAll(async () => {
  harness = await listen(createServer(async (req, res) => {
    const request = req.method === "GET" ? messageAttachmentRequest(req.url ?? "") : null;
    if (request && await serveMessageAttachment(store, res, request.threadId, request.messageId, request.filename)) return;
    res.writeHead(404, { "content-type": "application/json" });
    res.end('{"error":"no such attachment"}');
  }));
  sidecar = await listen(createServer(createProxyHandler({
    harnessPort: Number(new URL(harness).port),
    authenticate: (candidate) => candidate === token ? { cloudDesktopAccess: false } : null,
    redeem: () => ({ error: "fixture only" }),
    serverName: () => "fixture",
  })));
});

afterAll(async () => {
  await Promise.all(servers.map((server) => new Promise<void>((resolve) => {
    server.close(() => resolve());
    server.closeAllConnections();
  })));
  store.flushBotsNow();
  closeMessageDb();
  rmSync(root, { recursive: true, force: true });
});

const pathFor = (thread: string, message: string, file: string) =>
  `/api/threads/${thread}/messages/${message}/attachments/${file}`;
const marker = (path: string) => `<attached-file path="${path}" />`;

it("reads exact PDF bytes and metadata through the Node paired phone route", async () => {
  const bot = store.createBot({ name: "PDF fixture" }, { seedMessages: false });
  const saved = saveAttachment(pdf, "application/pdf");
  const filename = basename(saved.path);
  const message = store.appendMessage(bot.threadId, { role: "bot", kind: "text", text: `The PDF is ready.\r\n\r\n${marker(saved.path)}\r\n` });
  const path = pathFor(bot.threadId, message.id, filename);
  const unauthorized = await fetch(sidecar + path);
  expect(unauthorized.status).toBe(401);
  await unauthorized.text();
  const response = await fetch(sidecar + path + "?filename=ignored", { headers });
  expect(response.status).toBe(200);
  expect(response.headers.get("content-type")).toBe("application/pdf");
  expect(response.headers.get("content-length")).toBe(String(pdf.length));
  expect(response.headers.get("content-disposition")).toBe(`attachment; filename="${filename}"`);
  expect(response.headers.get("x-content-type-options")).toBe("nosniff");
  expect(Buffer.from(await response.arrayBuffer())).toEqual(pdf);
  const generic = await fetch(sidecar + `/api/attachments/${filename}`, { headers });
  expect(generic.status).toBe(404);
  await generic.text();
});

it("keeps room JSON attachments byte-exact and verifies the visible row in its own thread", async () => {
  const bot = store.createBot({ name: "Room fixture" }, { seedMessages: false });
  const room = store.createGroup("Documents", [bot.id]);
  const bytes = Buffer.from('{ "sshAlias": "fixture file text", "count": 1.50 }\n');
  const saved = saveAttachment(bytes, "application/json");
  const filename = basename(saved.path);
  const source = store.appendMessage(room.threadId, { role: "bot", kind: "text", text: marker(`/api/attachments/${filename}`) });
  const response = await fetch(sidecar + pathFor(room.threadId, source.id, filename), { headers });
  expect(response.status).toBe(200);
  expect(response.headers.get("content-type")).toBe("application/json");
  expect(Buffer.from(await response.arrayBuffer())).toEqual(bytes);

  const unrelated = store.appendMessage(bot.threadId, { role: "bot", kind: "text", text: "No attachment here." });
  for (const [thread, message] of [
    [bot.threadId, source.id], [room.threadId, unrelated.id], [room.threadId, "missing"], ["missing", source.id],
  ]) {
    const refused = await fetch(sidecar + pathFor(thread!, message!, filename), { headers });
    expect(refused.status).toBe(404);
    await refused.text();
  }
});

it("refuses forged paths, hidden branches, missing files, oversize files and symlinks", async () => {
  const bot = store.createBot({ name: "Refusal fixture" }, { seedMessages: false });
  const saved = saveAttachment(pdf, "application/pdf");
  const filename = basename(saved.path);
  const anchor = store.appendMessage(bot.threadId, { role: "user", kind: "text", text: "Please review." });
  const hidden = store.appendMessage(bot.threadId, { role: "bot", kind: "text", text: marker(saved.path) });
  store.appendMessage(bot.threadId, { role: "bot", kind: "text", parentId: anchor.id, text: "The active reply." });
  expect(store.activePathIds(bot.threadId).has(hidden.id)).toBe(false);
  const refused = async (id: string, file = filename) => {
    const response = await fetch(harness + pathFor(bot.threadId, id, file));
    expect(response.status).toBe(404);
    await response.text();
  };
  await refused(hidden.id);
  for (const text of [
    marker(`https://files.invalid/${filename}`),
    marker(`/another-host/attachments/${filename}`),
    marker(`../attachments/${filename}`),
    marker(`${ATTACHMENTS_DIR}/../attachments/${filename}`),
    marker(`/api/attachments/${filename}?download=true`),
    `<attached-image path="${saved.path}" />`,
    `Inline prose ${marker(saved.path)}`,
    `${marker(saved.path)}\n\n${marker(saved.path)}`,
    `${marker(saved.path)}\n\n${marker(`/foreign/attachments/${filename}`)}`,
    `${marker(saved.path)}\nUnrelated adjacent content`,
    `\`\`\`xml\n\n${marker(saved.path)}\n\n\`\`\``,
    `<!--\n\n${marker(saved.path)}\n\n-->`,
  ]) {
    const row = store.appendMessage(bot.threadId, { role: "bot", kind: "text", text });
    await refused(row.id);
  }
  const missing = "e49f12fd-6694-4dca-b2d0-76bbda37b91d.pdf";
  const symlink = "7e49e78c-1569-4da5-879c-f6bf947cf95e.pdf";
  symlinkSync(saved.path, join(ATTACHMENTS_DIR, symlink));
  for (const file of [missing, symlink]) {
    const row = store.appendMessage(bot.threadId, { role: "bot", kind: "text", text: marker(`/api/attachments/${file}`) });
    await refused(row.id, file);
  }
  truncateSync(saved.path, FILE_MAX_BYTES + 1);
  const oversized = store.appendMessage(bot.threadId, { role: "bot", kind: "text", text: marker(saved.path) });
  await refused(oversized.id);
});

it("does not relay redirects, encoded bodies or untrusted attachment metadata through the Node proxy", async () => {
  const filename = "46d024a2-9164-43c1-8c3d-b8ad7cbdfd87.pdf";
  const upstream = await listen(createServer((req, res) => {
    const request = messageAttachmentRequest(req.url ?? "");
    if (request?.messageId === "redirect") {
      res.writeHead(302, { location: "/api/config" });
      res.end();
      return;
    }
    const metadata = {
      "content-type": "application/pdf",
      "content-length": String(pdf.length),
      "content-disposition": `attachment; filename="${filename}"`,
      "x-content-type-options": "nosniff",
    };
    if (request?.messageId === "oversize") metadata["content-length"] = String(FILE_MAX_BYTES + 1);
    if (request?.messageId === "wrong-type") metadata["content-type"] = "text/html";
    if (request?.messageId === "wrong-file") metadata["content-disposition"] = 'attachment; filename="unrelated.pdf"';
    if (request?.messageId === "encoded") res.writeHead(200, { ...metadata, "content-encoding": "gzip" });
    else res.writeHead(200, metadata);
    res.end(pdf);
  }));
  const proxy = await listen(createServer(createProxyHandler({
    harnessPort: Number(new URL(upstream).port),
    authenticate: (candidate) => candidate === token ? { cloudDesktopAccess: false } : null,
    redeem: () => ({ error: "fixture only" }),
    serverName: () => "fixture",
  })));
  for (const message of ["redirect", "encoded", "oversize", "wrong-type", "wrong-file"]) {
    const response = await fetch(proxy + pathFor("thread-1", message, filename), { headers, redirect: "manual" });
    expect(response.status, message).toBe(502);
    expect(response.headers.has("location"), message).toBe(false);
    expect(response.headers.has("content-encoding"), message).toBe(false);
    await response.text();
  }
});

it("refuses stored queue placeholders and non-user/bot roles while allowing a drained row", async () => {
  const bot = store.createBot({ name: "Legacy transcript fixture" }, { seedMessages: false });
  const saved = saveAttachment(pdf, "application/pdf");
  const text = marker(saved.path);
  const legacyRows = [
    { id: "system-row", role: "system" },
    { id: "unexpected-role", role: "assistant" },
    { id: "queued-flag", role: "user", queued: true, queueId: "queue-source" },
    { id: "queued-id-only", role: "user", queueId: "queued-id-only" },
    { id: "queued-id-mixed", role: "user", queued: false, queueId: "queued-id-mixed" },
    { id: "drained", role: "user", queued: false, queueId: "queue-source" },
  ];
  writeFileSync(join(dirname(ATTACHMENTS_DIR), `messages-${bot.threadId}.json`), JSON.stringify({
    activeLeafId: "drained",
    messages: legacyRows.map((row, index) => ({
      ...row, kind: "text", text, at: index + 1, parentId: legacyRows[index - 1]?.id ?? null,
    })),
  }));
  // Verify the fixture survives the real Store import as a visible row.
  expect(store.messageById(bot.threadId, "unexpected-role")?.role).toBe("assistant");
  for (const { id } of legacyRows) {
    expect(store.activePathIds(bot.threadId).has(id)).toBe(true);
    const response = await fetch(sidecar + pathFor(bot.threadId, id, basename(saved.path)), { headers });
    expect(response.status, id).toBe(id === "drained" ? 200 : 404);
    const bytes = Buffer.from(await response.arrayBuffer());
    if (id === "drained") expect(bytes).toEqual(pdf);
    else expect(bytes).not.toEqual(pdf);
  }
});
