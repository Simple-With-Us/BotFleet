// SQLite persistence for thread transcripts.
//
// messages-<threadId>.json rewrote the WHOLE thread file on every append —
// a long computer-use thread reaches megabytes, so each new message cost
// more disk than the last. This store writes deltas instead: one INSERT
// per message, one UPDATE per patch, and reads a thread once into the
// Store's in-memory cache. node:sqlite (built into Node ≥23.4) keeps it
// dependency-free — nothing new to bundle for the packaged app.
//
// Legacy JSON thread files import lazily: the first read of a thread with
// no rows pulls the old file in, after which the DB is the source of
// truth (the JSON file is left behind as a one-time backup).
import { chmodSync, closeSync, existsSync, openSync, readFileSync, renameSync, statSync } from "node:fs";
import { join } from "node:path";
import { DatabaseSync } from "node:sqlite";
import { z } from "zod";

import { DATA_DIR } from "./config.ts";
import type { Message } from "./store.ts";

const UserVersionRow = z.object({ user_version: z.number().int() });
export type UserVersionRow = z.infer<typeof UserVersionRow>;
const ActiveLeafRow = z.object({ active_leaf_id: z.string().nullable() });
export type ActiveLeafRow = z.infer<typeof ActiveLeafRow>;
const ActiveLeafBatchRow = z.object({
  thread_id: z.string(),
  active_leaf_id: z.string().nullable(),
});
export type ActiveLeafBatchRow = z.infer<typeof ActiveLeafBatchRow>;

const DB_FILE = () => join(DATA_DIR, "messages.db");

// Use the same whitespace as String.trim() in both the lookup and index.
const WRITTEN_USER_TEXT =
  "role = 'user' AND kind = 'text' AND trim(text, " +
  "char(9, 10, 11, 12, 13, 32, 160, 5760, 8192, 8193, 8194, 8195, 8196, 8197, 8198, 8199, " +
  "8200, 8201, 8202, 8232, 8233, 8239, 8287, 12288, 65279)) <> ''";

let handle: DatabaseSync | null = null;
let handlePath: string | null = null;

function open(): DatabaseSync {
  const file = DB_FILE();
  const isNewFile = !existsSync(file);
  // Transcripts can contain private conversations and tool output. Create
  // the database with owner-only permissions and also repair an existing
  // file that may have inherited a permissive umask.
  closeSync(openSync(file, "a", 0o600));
  try {
    chmodSync(file, 0o600);
  } catch {
    // best-effort permission repair; a file just created above is already 0o600
  }
  const db = new DatabaseSync(file);
  // auto_vacuum only takes effect set on an EMPTY database (SQLite ignores
  // it once a table exists, short of a full VACUUM), so this only ever runs
  // for a file this call just created — before journal_mode or the first
  // CREATE TABLE below writes a page. It lets pruneDeadThreads's freed pages
  // be reclaimed incrementally instead of sitting dead in the file until the
  // next freelist-triggered VACUUM.
  if (isNewFile) {
    try {
      db.exec("PRAGMA auto_vacuum = INCREMENTAL");
    } catch {
      // an older node:sqlite build without the pragma still works correctly;
      // it just leaves reclaiming freed pages to VACUUM alone
    }
  }
  db.exec("PRAGMA journal_mode = WAL");
  db.exec("PRAGMA synchronous = NORMAL");
  db.exec(`
    CREATE TABLE IF NOT EXISTS messages (
      thread_id TEXT NOT NULL,
      id TEXT NOT NULL,
      at INTEGER NOT NULL,
      role TEXT NOT NULL,
      kind TEXT NOT NULL,
      text TEXT,
      content TEXT,
      tool_name TEXT,
      json TEXT NOT NULL,
      PRIMARY KEY (thread_id, id)
    );
    CREATE INDEX IF NOT EXISTS messages_thread ON messages(thread_id);
    CREATE INDEX IF NOT EXISTS messages_options_by_thread ON messages(thread_id)
      WHERE kind = 'options';
    CREATE INDEX IF NOT EXISTS messages_written_user_text ON messages(thread_id, at DESC)
      WHERE ${WRITTEN_USER_TEXT};
    CREATE TABLE IF NOT EXISTS thread_state (
      thread_id TEXT PRIMARY KEY,
      active_leaf_id TEXT
    );
    CREATE TABLE IF NOT EXISTS conversation_action_receipts (
      thread_id TEXT NOT NULL,
      request_id TEXT NOT NULL,
      fingerprint TEXT NOT NULL,
      leaf_id TEXT NOT NULL,
      PRIMARY KEY (thread_id, request_id)
    );
    CREATE TABLE IF NOT EXISTS running_helpers (
      thread_id TEXT NOT NULL,
      message_id TEXT NOT NULL,
      started_at INTEGER NOT NULL,
      PRIMARY KEY (thread_id, message_id)
    );
  `);
  ensureSearchColumns(db);
  // Gate the legacy running_helpers backfill behind PRAGMA user_version so a
  // clean boot (where 0 helpers are running) never re-runs a full-table LIKE
  // scan across `messages`.
  const parsedVersion = UserVersionRow.safeParse(db.prepare("PRAGMA user_version").get());
  const version = parsedVersion.success ? parsedVersion.data.user_version : 0;
  if (version < 1) {
    backfillRunningHelpers(db);
    db.exec("PRAGMA user_version = 1");
  }
  return db;
}

/** Add `content` and `tool_name` columns to pre-existing databases once so
 * `/api/search` predicates never parse `json` across every row. */
function ensureSearchColumns(database: DatabaseSync): void {
  // SAFETY: `PRAGMA table_info(messages)` returns one row per column with `name: string`.
  const cols = new Set(
    (database.prepare("PRAGMA table_info(messages)").all() as Array<{ name: string }>).map((c) => c.name),
  );
  let migrated = false;
  if (!cols.has("content")) {
    database.exec("ALTER TABLE messages ADD COLUMN content TEXT");
    migrated = true;
  }
  if (!cols.has("tool_name")) {
    database.exec("ALTER TABLE messages ADD COLUMN tool_name TEXT");
    migrated = true;
  }
  if (migrated) {
    database.exec(
      "UPDATE messages SET " +
        "content = json_extract(json, '$.content'), " +
        "tool_name = CASE WHEN kind = 'activity' THEN json_extract(json, '$.tool.name') ELSE NULL END",
    );
  }
}

function searchColumns(message: Message & { content?: string }): [string | null, string | null] {
  const content = message.content ?? null;
  const toolName = message.kind === "activity" ? (message.tool?.name ?? null) : null;
  return [content, toolName];
}

const ACTIVE_PATH_CACHE_LIMIT = 256;
const activePathCache = new Map<string, { leafId: string; ids: Set<string> }>();

export interface ThreadSummary {
  lastMessage: Message | undefined;
  messageCount: number;
  startedAt: number | undefined;
}

export const TASK_PREVIEW_TEXT_LIMIT = 500;

/** Clip a message for lightweight summary storage and wire previews so neither
 * `threadSummaryCache` nor `wireTask` retains base64 screen captures, audio
 * recordings, or multi-kilobyte text blobs. */
export function clipTaskLastMessage(message: Message | undefined): Message | undefined {
  if (!message) return undefined;
  const clipped: Message = { ...message };
  delete clipped.png;
  delete clipped.recording;
  if (clipped.text && clipped.text.length > TASK_PREVIEW_TEXT_LIMIT) {
    clipped.text = clipped.text.slice(0, TASK_PREVIEW_TEXT_LIMIT);
  }
  if (clipped.tool?.detail && clipped.tool.detail.length > TASK_PREVIEW_TEXT_LIMIT) {
    clipped.tool = {
      ...clipped.tool,
      detail: clipped.tool.detail.slice(0, TASK_PREVIEW_TEXT_LIMIT),
    };
  }
  return clipped;
}

const THREAD_SUMMARY_CACHE_LIMIT = 512;
const threadSummaryCache = new Map<string, ThreadSummary>();
// Keep only the file identity and a Boolean to avoid retaining cold transcripts.
const legacyRoomRequests = new Map<string, { revision: string; pending: boolean }>();

function cacheThreadSummary(threadId: string, summary: ThreadSummary): ThreadSummary {
  const clipped: ThreadSummary = {
    ...summary,
    lastMessage: clipTaskLastMessage(summary.lastMessage),
  };
  if (threadSummaryCache.has(threadId)) {
    threadSummaryCache.delete(threadId);
  } else if (threadSummaryCache.size >= THREAD_SUMMARY_CACHE_LIMIT) {
    const oldest = threadSummaryCache.keys().next().value;
    if (oldest !== undefined) threadSummaryCache.delete(oldest);
  }
  threadSummaryCache.set(threadId, clipped);
  return { ...clipped };
}

/** One-time import for databases that predated the side table. */
function backfillRunningHelpers(database: DatabaseSync): void {
  // SAFETY: `COUNT(*)` on `running_helpers` always returns one numeric row.
  const count = database.prepare("SELECT COUNT(*) AS n FROM running_helpers").get() as { n: number };
  if (count.n > 0) return;
  // SAFETY: the query selects `thread_id`, `id`, and `json`, all TEXT columns on `messages`.
  const rows = database
    .prepare("SELECT thread_id, id, json FROM messages WHERE json LIKE ?")
    .all('%"status":"running"%') as Array<{ thread_id: string; id: string; json: string }>;
  const insert = database.prepare(
    "INSERT OR IGNORE INTO running_helpers (thread_id, message_id, started_at) VALUES (?, ?, ?)",
  );
  for (const row of rows) {
    let message: Message;
    try {
      // SAFETY: `json` is `JSON.stringify` of a `Message`, the same cast `rowToMessage` uses.
      message = JSON.parse(row.json) as Message;
    } catch (error) {
      console.error(
        `[message-db] backfillRunningHelpers: skipping unparseable message row ${row.thread_id}/${row.id}`,
        error,
      );
      continue;
    }
    if (message.helper?.status !== "running") continue;
    insert.run(row.thread_id, row.id, message.helper.startedAt ?? message.at ?? 0);
  }
}

function syncRunningHelper(threadId: string, message: Message): void {
  const database = db();
  if (message.helper?.status === "running") {
    database
      .prepare(
        "INSERT OR REPLACE INTO running_helpers (thread_id, message_id, started_at) VALUES (?, ?, ?)",
      )
      .run(threadId, message.id, message.helper.startedAt ?? message.at ?? 0);
    return;
  }
  database
    .prepare("DELETE FROM running_helpers WHERE thread_id = ? AND message_id = ?")
    .run(threadId, message.id);
}

/** The live handle — reopened when the file was removed out from under us
 * (tests wipe DATA_DIR between cases; a fresh Store must get a fresh DB,
 * not a handle onto an unlinked inode). */
function db(): DatabaseSync {
  if (handle && handlePath === DB_FILE() && existsSync(DB_FILE())) return handle;
  try {
    handle?.close();
  } catch (error) {
    console.error("[message-db] closing the previous database handle before reopen failed", error);
  }
  activePathCache.clear();
  threadSummaryCache.clear();
  legacyRoomRequests.clear();
  handle = open();
  handlePath = DB_FILE();
  return handle;
}

const rowToMessage = (row: { json: string }): Message => JSON.parse(row.json) as Message;

export interface ThreadRows {
  messages: Message[];
  activeLeafId: string | null;
}

/** Read one thread, importing its legacy JSON file on first touch. */
export function readThread(threadId: string, legacyFile: string): ThreadRows {
  // Stream row by row: `.all()` held every raw JSON string alongside the
  // parsed objects, doubling the peak for a large thread at boot.
  const messages: Message[] = [];
  // SAFETY: the query selects only `json`, a TEXT NOT NULL column on `messages`.
  for (const row of db()
    .prepare("SELECT json FROM messages WHERE thread_id = ? ORDER BY rowid")
    .iterate(threadId) as Iterable<{ json: string }>) {
    messages.push(rowToMessage(row));
  }
  if (messages.length) {
    const state = db()
      .prepare("SELECT active_leaf_id FROM thread_state WHERE thread_id = ?")
      .get(threadId) as { active_leaf_id: string | null } | undefined;
    cacheThreadSummary(threadId, {
      lastMessage: messages.at(-1),
      messageCount: messages.length,
      startedAt: messages[0]?.at,
    });
    return { messages, activeLeafId: state?.active_leaf_id ?? null };
  }
  return importLegacy(threadId, legacyFile);
}

/** Read a thread's count, start timestamp, and last message without hydrating
 * the full transcript. Uses an indexed bounded LRU summary cache so repeated
 * `wireTask` / `wireBot` serializations do not re-query SQLite. */
export function readThreadSummary(threadId: string, legacyFile?: string): ThreadSummary {
  const database = db();
  const cached = threadSummaryCache.get(threadId);
  if (cached) {
    threadSummaryCache.delete(threadId);
    threadSummaryCache.set(threadId, cached);
    return { ...cached };
  }
  // SAFETY: `COUNT(*)` always returns one `{ n: number }` row.
  const countRow = database
    .prepare("SELECT COUNT(*) AS n FROM messages WHERE thread_id = ?")
    .get(threadId) as { n: number };
  if (countRow.n === 0) {
    if (legacyFile && existsSync(legacyFile)) {
      const imported = importLegacy(threadId, legacyFile);
      return cacheThreadSummary(threadId, {
        lastMessage: imported.messages.at(-1),
        messageCount: imported.messages.length,
        startedAt: imported.messages[0]?.at,
      });
    }
    return cacheThreadSummary(threadId, {
      lastMessage: undefined,
      messageCount: 0,
      startedAt: undefined,
    });
  }
  // SAFETY: `ORDER BY rowid ASC LIMIT 1` returns at most one `{ at: number }` row for the earliest message.
  const firstRow = database
    .prepare("SELECT at FROM messages WHERE thread_id = ? ORDER BY rowid ASC LIMIT 1")
    .get(threadId) as { at: number } | undefined;
  // SAFETY: `ORDER BY rowid DESC LIMIT 1` returns at most one `{ json: string }` row for the latest message.
  const lastRow = database
    .prepare("SELECT json FROM messages WHERE thread_id = ? ORDER BY rowid DESC LIMIT 1")
    .get(threadId) as { json: string } | undefined;
  const lastMessage = lastRow ? rowToMessage(lastRow) : undefined;
  return cacheThreadSummary(threadId, {
    lastMessage,
    messageCount: countRow.n,
    startedAt: firstRow?.at,
  });
}

/** Read `active_leaf_id` for one thread without hydrating its messages. */
export function readActiveLeaf(threadId: string): string | null {
  const parsed = ActiveLeafRow.safeParse(
    db().prepare("SELECT active_leaf_id FROM thread_state WHERE thread_id = ?").get(threadId),
  );
  return parsed.success ? parsed.data.active_leaf_id : null;
}

/** The newest message id for one thread, read at the SQL boundary — the
 * fallback leaf for a thread whose `thread_state` row is missing or holds
 * a null leaf (a pre-branching legacy import stores exactly that), matching
 * the default `Store.cacheThread` and `activePathIds` already apply. */
export function readNewestMessageId(threadId: string): string | null {
  // SAFETY: `id` is a TEXT NOT NULL column on `messages`; `.get` returns
  // undefined when the thread has no rows.
  const row = db()
    .prepare("SELECT id FROM messages WHERE thread_id = ? ORDER BY rowid DESC LIMIT 1")
    .get(threadId) as { id: string } | undefined;
  return row?.id ?? null;
}

/** Batch read `active_leaf_id` for multiple threads in one SQL query. */
export function readActiveLeaves(threadIds: readonly string[]): Map<string, string | null> {
  const result = new Map<string, string | null>();
  const uniqueIds = Array.from(new Set(threadIds));
  if (uniqueIds.length === 0) return result;
  const placeholders = uniqueIds.map(() => "?").join(", ");
  const rawRows = db()
    .prepare(`SELECT thread_id, active_leaf_id FROM thread_state WHERE thread_id IN (${placeholders})`)
    .all(...uniqueIds);
  for (const raw of rawRows) {
    const parsed = ActiveLeafBatchRow.safeParse(raw);
    if (parsed.success) {
      result.set(parsed.data.thread_id, parsed.data.active_leaf_id);
    }
  }
  return result;
}

/** One message by id, without hydrating its thread — the boot helper sweep
 * and the held-work restore only ever need a single row. Returns null when
 * the thread has no such row (a legacy file that was never imported has no
 * rows to find it in; callers that must see it hydrate explicitly). */
export function readMessageById(threadId: string, messageId: string): Message | null {
  // SAFETY: the query selects only `json`, a TEXT NOT NULL column; `get` is undefined when no row matches.
  const row = db()
    .prepare("SELECT json FROM messages WHERE thread_id = ? AND id = ?")
    .get(threadId, messageId) as { json: string } | undefined;
  return row ? rowToMessage(row) : null;
}

/** Whether a thread has any rows at all — a `SELECT 1 … LIMIT 1` existence
 * probe, not a count or a read, so a caller can tell a legacy-only thread
 * (no rows yet, messages still only in its JSON file) from a migrated one
 * without hydrating either. */
export function hasThreadRows(threadId: string): boolean {
  return db().prepare("SELECT 1 AS one FROM messages WHERE thread_id = ? LIMIT 1").get(threadId) !== undefined;
}

const LegacyRoomTranscript = z.object({ messages: z.unknown() });
export const PendingRoomRequestSchema = z.object({
  kind: z.literal("options"),
  card: z.object({
    requestId: z.string().trim().min(1),
    // Keep an identifiable request open unless a decision was actually recorded.
    // Older transcripts can store false or null in an unanswered field.
    answered: z.string().trim().optional().catch(undefined),
    dismissed: z.boolean().optional().catch(false),
  }),
});
export type PendingRoomRequest = z.infer<typeof PendingRoomRequestSchema>;

export function isPendingRoomRequest(message: unknown): boolean {
  // Avoid running a schema for every ordinary text row on a warm thread.
  if (!message || typeof message !== "object" || !("kind" in message) || message.kind !== "options") return false;
  const parsed = PendingRoomRequestSchema.safeParse(message);
  return parsed.success && !parsed.data.card.answered && !parsed.data.card.dismissed;
}

function legacyRoomHasRequest(legacyFile: string): boolean {
  const stat = statSync(legacyFile, { bigint: true, throwIfNoEntry: false });
  if (!stat?.isFile()) {
    legacyRoomRequests.delete(legacyFile);
    return false;
  }
  const revision = [stat.dev, stat.ino, stat.size, stat.mtimeNs, stat.ctimeNs].join(":");
  const cached = legacyRoomRequests.get(legacyFile);
  if (cached?.revision === revision) return cached.pending;
  const raw: unknown = JSON.parse(readFileSync(legacyFile, "utf8"));
  const messages = Array.isArray(raw) ? raw : LegacyRoomTranscript.safeParse(raw).data?.messages;
  const pending = Array.isArray(messages) && messages.some(isPendingRoomRequest);
  if (!cached && legacyRoomRequests.size >= THREAD_SUMMARY_CACHE_LIMIT) {
    const oldest = legacyRoomRequests.keys().next().value;
    if (oldest !== undefined) legacyRoomRequests.delete(oldest);
  }
  legacyRoomRequests.set(legacyFile, { revision, pending });
  return pending;
}

/** Probe just the option rows, including requests older than the scrollback page. */
export function hasPendingRoomRequest(threadId: string, legacyFile: string): boolean {
  // SAFETY: the query selects only the non-null TEXT column json from messages.
  for (const row of db()
    .prepare("SELECT json FROM messages WHERE thread_id = ? AND kind = 'options'")
    .iterate(threadId) as Iterable<{ json: string }>) {
    if (isPendingRoomRequest(rowToMessage(row))) return true;
  }
  // SQLite wins even when the thread has no option rows.
  // Inspect a legacy-only thread without importing it into SQLite or the LRU.
  if (hasThreadRows(threadId)) return false;
  try {
    return legacyRoomHasRequest(legacyFile);
  } catch {
    return false;
  }
}

/** The first user text in a thread, read at the SQL boundary — naming a
 * task at boot must not hydrate (or cache) a whole transcript to find its
 * first line. Falls back to the legacy JSON file only when the thread has
 * no rows yet, mirroring `firstMessageAt`. */
export function firstUserText(threadId: string, legacyFile: string): string | null {
  if (hasThreadRows(threadId)) {
    // SAFETY: the query selects only `text`, a nullable TEXT column on `messages`.
    for (const row of db()
      .prepare("SELECT text FROM messages WHERE thread_id = ? AND role = 'user' AND kind = 'text' ORDER BY rowid")
      .iterate(threadId) as Iterable<{ text: string | null }>) {
      if (row.text?.trim()) return row.text;
    }
    return null;
  }
  try {
    const raw = JSON.parse(readFileSync(legacyFile, "utf8"));
    // SAFETY: a legacy messages file is either a bare `Message[]` or `{ messages: Message[] }`, the same two shapes
    // `importLegacy` reads; a malformed file throws or yields no match and lands in the catch / null below.
    const messages = Array.isArray(raw)
      ? (raw as Message[])
      : (((raw as { messages?: Message[] }).messages ?? []) as Message[]);
    return messages.find((m) => m.role === "user" && m.kind === "text" && m.text?.trim())?.text ?? null;
  } catch {
    return null;
  }
}

/** Latest written user text among the supplied threads, with ties left in
 * the caller's order. Each candidate reads at most one indexed timestamp. */
export function mostRecentlyWrittenThread(threadIds: readonly string[]): string | null {
  if (!threadIds.length) return null;
  const latest = db().prepare(
    `SELECT at FROM messages WHERE thread_id = ? AND ${WRITTEN_USER_TEXT}
      AND typeof(at) = 'integer' AND at BETWEEN ? AND ? ORDER BY at DESC LIMIT 1`,
  );
  let best: { threadId: string; at: number } | null = null;
  for (const threadId of threadIds) {
    const row = latest.get(threadId, Number.MIN_SAFE_INTEGER, Number.MAX_SAFE_INTEGER);
    if (typeof row?.at !== "number" || !Number.isSafeInteger(row.at)) continue;
    if (!best || row.at > best.at) best = { threadId, at: row.at };
  }
  return best?.threadId ?? null;
}

export interface ThreadTailRows extends ThreadRows {
  /** `true` means older rows exist beyond this page; `false` means the SQL
   * read returned the complete thread. Absent for a full legacy import.
   * Both false and absent results can be cached as a full load. */
  hasMore?: boolean;
}

/** The newest `limit` rows only, read at the SQL boundary — the fast path
 * for a display page (the GET /api/bots hydrate, a fresh scrollback view)
 * that never needs the rest of a long transcript. Reading every thread in
 * full through readThread() and caching it forever was the likely driver
 * of the harness's unbounded RSS (HS12/HS21). Falls back to a full legacy
 * import on first touch, same as readThread(); that read is a one-time
 * migration cost regardless of how much of the result the caller keeps. */
export function readThreadTail(threadId: string, legacyFile: string, limit: number): ThreadTailRows {
  const rows = db()
    .prepare("SELECT json FROM messages WHERE thread_id = ? ORDER BY rowid DESC LIMIT ?")
    .all(threadId, limit + 1) as Array<{ json: string }>;
  if (rows.length) {
    const hasMore = rows.length > limit;
    if (hasMore) rows.length = limit;
    rows.reverse();
    const state = db()
      .prepare("SELECT active_leaf_id FROM thread_state WHERE thread_id = ?")
      .get(threadId) as { active_leaf_id: string | null } | undefined;
    return { messages: rows.map(rowToMessage), activeLeafId: state?.active_leaf_id ?? null, hasMore };
  }
  return importLegacy(threadId, legacyFile);
}

/** Read the newest `limit` messages for multiple threads in one batched query.
 * Uses a window function to partition by thread_id and order by rowid so
 * only the tail rows are returned in chronological order. */
export function readThreadsTail(threadIds: readonly string[], limit: number): Map<string, Message[]> {
  const result = new Map<string, Message[]>();
  for (const id of threadIds) {
    result.set(id, []);
  }
  const uniqueIds = Array.from(new Set(threadIds));
  if (uniqueIds.length === 0 || limit <= 0) return result;

  const placeholders = uniqueIds.map(() => "?").join(", ");
  const statement = db().prepare(
    "SELECT thread_id, json FROM (" +
      "SELECT thread_id, rowid AS seq, json, ROW_NUMBER() OVER (PARTITION BY thread_id ORDER BY rowid DESC) AS rn " +
      `FROM messages WHERE thread_id IN (${placeholders})` +
    ") WHERE rn <= ? ORDER BY thread_id, seq ASC",
  );
  // SAFETY: query returns `thread_id` and `json`, both TEXT columns on `messages`.
  const rows = statement.all(...uniqueIds, limit) as Array<{ thread_id: string; json: string }>;
  for (const row of rows) {
    const list = result.get(row.thread_id);
    const msg = rowToMessage(row);
    if (list) {
      list.push(msg);
    } else {
      result.set(row.thread_id, [msg]);
    }
  }
  return result;
}

function importLegacy(threadId: string, legacyFile: string): ThreadRows {
  let messages: Message[] = [];
  let activeLeafId: string | null = null;
  let raw: unknown;
  try {
    raw = JSON.parse(readFileSync(legacyFile, "utf8"));
  } catch (error) {
    // ENOENT is a fresh thread with no legacy file yet; anything else means a
    // real transcript failed to read and is about to masquerade as empty.
    // SAFETY: a failed `readFileSync` throws an errno exception carrying `code`.
    if ((error as NodeJS.ErrnoException).code === "ENOENT") {
      cacheThreadSummary(threadId, {
        lastMessage: undefined,
        messageCount: 0,
        startedAt: undefined,
      });
    } else {
      console.error(`[message-db] could not read legacy thread file ${legacyFile}; treating the thread as empty`, error);
    }
    return { messages, activeLeafId }; // fresh thread
  }
  if (Array.isArray(raw)) messages = raw as Message[]; // pre-branching flat file
  else if (raw && typeof raw === "object") {
    messages = ((raw as { messages?: Message[] }).messages ?? []) as Message[];
    activeLeafId = (raw as { activeLeafId?: string | null }).activeLeafId ?? null;
  }
  const insert = db().prepare(
    "INSERT OR REPLACE INTO messages (thread_id, id, at, role, kind, text, content, tool_name, json) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)",
  );
  db().exec("BEGIN");
  try {
    for (const message of messages) {
      const [content, toolName] = searchColumns(message);
      insert.run(
        threadId,
        message.id,
        message.at,
        message.role,
        message.kind,
        message.text ?? null,
        content,
        toolName,
        JSON.stringify(message),
      );
    }
    setActiveLeaf(threadId, activeLeafId);
    db().exec("COMMIT");
    cacheThreadSummary(threadId, {
      lastMessage: messages.at(-1),
      messageCount: messages.length,
      startedAt: messages[0]?.at,
    });
  } catch (error) {
    db().exec("ROLLBACK");
    throw error;
  }
  // left beside the DB as a one-time backup, renamed so the import never
  // runs twice against a thread whose rows were later deleted
  try {
    renameSync(legacyFile, `${legacyFile}.imported`);
    try {
      chmodSync(`${legacyFile}.imported`, 0o600);
    } catch {
      // best-effort permission tightening on the one-time backup
    }
  } catch (error) {
    // Without the rename, a later read of a thread whose rows were deleted
    // would re-import this stale file as if it were live history.
    console.error(`[message-db] could not rename imported legacy thread file ${legacyFile} aside`, error);
  }
  return { messages, activeLeafId };
}

/** Cheap row count for one thread — used by automation rollover so we
 * do not load the whole transcript just to decide whether to mint a fresh
 * task.  Cached in-memory threads still prefer `messages.length`; callers
 * that already hold the cache should use that instead. */
export function countMessages(threadId: string): number {
  const row = db()
    .prepare("SELECT COUNT(*) AS n FROM messages WHERE thread_id = ?")
    .get(threadId) as { n: number } | undefined;
  return row?.n ?? 0;
}

export function insertMessage(threadId: string, message: Message): void {
  const [content, toolName] = searchColumns(message);
  db()
    .prepare(
      "INSERT OR REPLACE INTO messages (thread_id, id, at, role, kind, text, content, tool_name, json) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)",
    )
    .run(
      threadId,
      message.id,
      message.at,
      message.role,
      message.kind,
      message.text ?? null,
      content,
      toolName,
      JSON.stringify(message),
    );
  activePathCache.delete(threadId);
  threadSummaryCache.delete(threadId);
  syncRunningHelper(threadId, message);
}

export interface ConversationActionKey {
  requestId: string;
  fingerprint: string;
}

const ConversationActionReceipt = z.strictObject({ fingerprint: z.string(), leafId: z.string() });

export function readConversationActionReceipt(threadId: string, requestId: string) {
  const row = db().prepare(`
    SELECT fingerprint, leaf_id AS leafId FROM conversation_action_receipts WHERE thread_id = ? AND request_id = ?
  `).get(threadId, requestId);
  return row ? ConversationActionReceipt.parse(row) : undefined;
}

function saveConversationActionReceipt(threadId: string, leafId: string, key: ConversationActionKey): void {
  db().prepare(`
    INSERT INTO conversation_action_receipts (thread_id, request_id, fingerprint, leaf_id) VALUES (?, ?, ?, ?)
  `).run(threadId, key.requestId, key.fingerprint, leafId);
}

/** Persist a new message, the branch head, and any action receipt together. */
export function appendMessage(threadId: string, message: Message, key?: ConversationActionKey): void {
  const database = db();
  const previousSummary = threadSummaryCache.get(threadId);
  database.exec("BEGIN IMMEDIATE");
  try {
    insertMessage(threadId, message);
    setActiveLeaf(threadId, message.id);
    if (key) saveConversationActionReceipt(threadId, message.id, key);
    database.exec("COMMIT");
    if (previousSummary) {
      cacheThreadSummary(threadId, {
        lastMessage: message,
        messageCount: previousSummary.messageCount + 1,
        startedAt: previousSummary.startedAt ?? message.at,
      });
    }
  } catch (error) {
    database.exec("ROLLBACK");
    throw error;
  }
}

/** Persist a WHOLE transcript in one transaction.
 *
 * Folding a long conversation into another copies every message it holds,
 * and one transaction per message turned that into thousands of commits
 * that each blocked the event loop.  The rows land together and the branch
 * head moves to the last one, so the transcript reads exactly as it would
 * have if the messages had arrived one at a time. */
export function appendMessages(threadId: string, messages: Message[]): void {
  if (messages.length === 0) return;
  const database = db();
  database.exec("BEGIN IMMEDIATE");
  try {
    for (const message of messages) insertMessage(threadId, message);
    setActiveLeaf(threadId, messages[messages.length - 1]!.id);
    database.exec("COMMIT");
  } catch (error) {
    database.exec("ROLLBACK");
    throw error;
  }
}

/** When a thread first spoke, without hydrating the transcript.
 *
 * The first row by insertion order is the thread's start, which is what the
 * merge order reads; a comparator that asked for it through the full
 * transcript instead pulled every message — base64 captures included —
 * into memory, once per comparison.  A thread whose rows still live only in
 * its legacy JSON file is read from that file, not imported: this is a
 * question about a timestamp, not a reason to write. */
export function firstMessageAt(threadId: string, legacyFile: string): number | null {
  // SAFETY: the query selects the single column `at` from at most one row, so
  // the row is `{ at: number }` and `.get()` returns undefined when the thread
  // has no rows yet.
  const row = db()
    .prepare("SELECT at FROM messages WHERE thread_id = ? ORDER BY rowid LIMIT 1")
    .get(threadId) as { at: number } | undefined;
  if (row) return row.at;
  try {
    const raw = JSON.parse(readFileSync(legacyFile, "utf8"));
    // SAFETY: a legacy transcript file holds either the message array itself
    // or an object with a `messages` array.  Both shapes are read here, and
    // any other shape yields an empty list rather than a wrong answer.
    const messages = Array.isArray(raw)
      ? (raw as Message[])
      : (((raw as { messages?: Message[] }).messages ?? []) as Message[]);
    return messages[0]?.at ?? null;
  } catch (error) {
    // ENOENT just means no legacy file; a parse or IO failure returning null
    // would silently reorder a merge as if the thread never started.
    // SAFETY: a failed `readFileSync` throws an errno exception carrying `code`.
    if ((error as NodeJS.ErrnoException).code !== "ENOENT") {
      console.error(`[message-db] could not read legacy thread file ${legacyFile} for its first timestamp`, error);
    }
    return null;
  }
}

/** Rows whose stored helper is still running.  The LIKE pass is a candidate
 * filter; the helper status is what decides.  A restart has no live tracker,
 * so these are the cards that would otherwise tick forever. */
export function runningHelperRows(): Array<{ threadId: string; message: Message }> {
  // SAFETY: the join selects `thread_id` and `json`, both TEXT columns on their tables.
  const rows = db()
    .prepare(
      "SELECT rh.thread_id, m.json FROM running_helpers rh " +
        "INNER JOIN messages m ON m.thread_id = rh.thread_id AND m.id = rh.message_id",
    )
    .all() as Array<{ thread_id: string; json: string }>;
  const found: Array<{ threadId: string; message: Message }> = [];
  for (const { thread_id, json } of rows) {
    let message: Message;
    try {
      // SAFETY: `json` is `JSON.stringify` of a `Message`, the same cast `rowToMessage` uses.
      message = JSON.parse(json) as Message;
    } catch (error) {
      console.error(`[message-db] runningHelperRows: skipping unparseable message row in thread ${thread_id}`, error);
      continue;
    }
    if (message.helper?.status !== "running") {
      syncRunningHelper(thread_id, message);
      continue;
    }
    found.push({ threadId: thread_id, message });
  }
  return found;
}

export function updateMessage(threadId: string, message: Message): void {
  const [content, toolName] = searchColumns(message);
  db()
    .prepare(
      "UPDATE messages SET at = ?, role = ?, kind = ?, text = ?, content = ?, tool_name = ?, json = ? WHERE thread_id = ? AND id = ?",
    )
    .run(
      message.at,
      message.role,
      message.kind,
      message.text ?? null,
      content,
      toolName,
      JSON.stringify(message),
      threadId,
      message.id,
    );
  activePathCache.delete(threadId);
  threadSummaryCache.delete(threadId);
  syncRunningHelper(threadId, message);
}

export function setActiveLeaf(threadId: string, leafId: string | null): void {
  db()
    .prepare(
      "INSERT INTO thread_state (thread_id, active_leaf_id) VALUES (?, ?) " +
        "ON CONFLICT(thread_id) DO UPDATE SET active_leaf_id = excluded.active_leaf_id",
    )
    .run(threadId, leafId);
  activePathCache.delete(threadId);
}

export function switchConversationBranch(threadId: string, leafId: string, key: ConversationActionKey): void {
  const database = db();
  database.exec("BEGIN IMMEDIATE");
  try {
    setActiveLeaf(threadId, leafId);
    saveConversationActionReceipt(threadId, leafId, key);
    database.exec("COMMIT");
  } catch (error) {
    database.exec("ROLLBACK");
    throw error;
  }
}

export function deleteThread(threadId: string): void {
  db().prepare("DELETE FROM messages WHERE thread_id = ?").run(threadId);
  db().prepare("DELETE FROM thread_state WHERE thread_id = ?").run(threadId);
  db().prepare("DELETE FROM running_helpers WHERE thread_id = ?").run(threadId);
  db().prepare("DELETE FROM conversation_action_receipts WHERE thread_id = ?").run(threadId);
  activePathCache.delete(threadId);
  threadSummaryCache.delete(threadId);
}

/** Freelist bytes above which `pruneDeadThreads` runs a full `VACUUM`
 * (HS2's 251 MB / 58,532-row database was almost entirely dead pages from
 * `pruneScreenFrames` rewriting rows in place rather than shrinking the
 * file). Exposed so a test can force the VACUUM branch without allocating
 * tens of megabytes to build a real freelist that size. */
export const DEFAULT_VACUUM_THRESHOLD_BYTES = 32 * 1024 * 1024;

/** How long a thread must sit outside the live set before its rows are
 * eligible — the same 7-day bar `transcript-retention.ts`'s orphan sweep
 * uses, so a thread that stopped being used is not treated any less
 * carefully here than its logs are. */
export const DEFAULT_PRUNE_AGE_MS = 7 * 24 * 60 * 60 * 1000;

/** Refuse to prune when dead threads would be this large a share of every
 * thread the database holds.  A normal trickle of bot/task/group deletions
 * is a small fraction of the database; anything near "most of it" reads as
 * a store that failed to load, not organic cleanup — the same shape of risk
 * `Store`'s own constructor already guards against for `bots.json` (a file
 * that exists but fails to parse must not be read as "no bots"). */
export const DEFAULT_MAX_DEAD_SHARE = 0.5;

export interface PruneResult {
  /** rows deleted for real, or that a dry run confirms it would delete */
  messagesDeleted: number;
  threadStateDeleted: number;
  vacuumed: boolean;
  dryRun: boolean;
  /** set when candidates existed but the sweep declined to touch anything —
   *  an empty live set against a nonempty database (the likeliest read is a
   *  store that failed to load, not one with zero bots and real history),
   *  or dead threads crossing `maxDeadShare`.  Set on a dry run too, so a
   *  preview never claims a delete that a real run would refuse. */
  refused?: "empty-live-set" | "dead-share-too-large";
}

/** Delete every `messages` and `thread_state` row whose thread id is BOTH
 * not in `liveThreadIds` AND has had no message for `maxAgeMs` (a
 * thread_state row with no messages behind it has nothing to date by, and
 * is low-risk enough — a few dozen bytes, no content — to treat as always
 * old enough), then VACUUM only when that freed enough pages to be worth the
 * exclusive lock a VACUUM holds.  `deleteThread` already does the same
 * per-thread delete on an explicit removal, but nothing before this ever
 * swept the threads a bot/task/group delete missed (harness down at the
 * time, a pre-this-fix build) or ran the file-shrinking VACUUM at all.
 *
 * Two refusals sit in front of the delete, both live under dry run too so a
 * preview is never rosier than reality: `liveThreadIds` empty against a
 * nonempty database, and the dead share crossing `maxDeadShare`.  Both exist
 * for the same reason — an empty or partial `liveThreadIds` from a store
 * that failed to load looks, from here, identical to "the user deleted
 * everything", and this delete has no undo once `VACUUM` runs.
 *
 * `liveThreadIds` is the caller's job to build: every bot's active and task
 * threads, every group's active and task threads — the same set the
 * transcript orphan sweep uses, so a thread the store still knows about is
 * never at risk here either. */
export function pruneDeadThreads(
  liveThreadIds: Iterable<string>,
  opts: { now?: number; maxAgeMs?: number; vacuumThresholdBytes?: number; maxDeadShare?: number; dryRun?: boolean } = {},
): PruneResult {
  const live = new Set(liveThreadIds);
  const now = opts.now ?? Date.now();
  const maxAgeMs = opts.maxAgeMs ?? DEFAULT_PRUNE_AGE_MS;
  const maxDeadShare = opts.maxDeadShare ?? DEFAULT_MAX_DEAD_SHARE;
  const dryRun = opts.dryRun ?? false;
  const database = db();
  const base = { messagesDeleted: 0, threadStateDeleted: 0, vacuumed: false, dryRun };

  const allIds = new Set<string>();
  for (const row of database.prepare("SELECT DISTINCT thread_id FROM messages").all() as Array<{ thread_id: string }>) {
    allIds.add(row.thread_id);
  }
  for (const row of database.prepare("SELECT thread_id FROM thread_state").all() as Array<{ thread_id: string }>) {
    allIds.add(row.thread_id);
  }

  if (live.size === 0 && allIds.size > 0) {
    return { ...base, refused: "empty-live-set" };
  }

  const newestByThread = new Map<string, number>();
  for (const row of database
    .prepare("SELECT thread_id, MAX(at) AS max_at FROM messages GROUP BY thread_id")
    .all() as Array<{ thread_id: string; max_at: number }>) {
    newestByThread.set(row.thread_id, row.max_at);
  }

  const dead: string[] = [];
  for (const id of allIds) {
    if (live.has(id)) continue;
    const newest = newestByThread.get(id);
    if (newest !== undefined && now - newest < maxAgeMs) continue; // too recent to touch
    dead.push(id);
  }

  if (allIds.size > 0 && dead.length / allIds.size > maxDeadShare) {
    return { ...base, refused: "dead-share-too-large" };
  }
  if (dead.length === 0) return base;

  if (dryRun) {
    const countMessages = database.prepare("SELECT COUNT(*) AS n FROM messages WHERE thread_id = ?");
    const countState = database.prepare("SELECT COUNT(*) AS n FROM thread_state WHERE thread_id = ?");
    let messagesDeleted = 0;
    let threadStateDeleted = 0;
    for (const id of dead) {
      messagesDeleted += (countMessages.get(id) as { n: number } | undefined)?.n ?? 0;
      threadStateDeleted += (countState.get(id) as { n: number } | undefined)?.n ?? 0;
    }
    return { ...base, messagesDeleted, threadStateDeleted };
  }

  let messagesDeleted = 0;
  let threadStateDeleted = 0;
  const deleteMessages = database.prepare("DELETE FROM messages WHERE thread_id = ?");
  const deleteState = database.prepare("DELETE FROM thread_state WHERE thread_id = ?");
  const deleteReceipts = database.prepare("DELETE FROM conversation_action_receipts WHERE thread_id = ?");
  database.exec("BEGIN IMMEDIATE");
  try {
    for (const threadId of dead) {
      messagesDeleted += Number(deleteMessages.run(threadId).changes ?? 0);
      threadStateDeleted += Number(deleteState.run(threadId).changes ?? 0);
      deleteReceipts.run(threadId);
    }
    database.exec("COMMIT");
    for (const threadId of dead) {
      activePathCache.delete(threadId);
      threadSummaryCache.delete(threadId);
    }
  } catch (error) {
    database.exec("ROLLBACK");
    throw error;
  }

  const threshold = opts.vacuumThresholdBytes ?? DEFAULT_VACUUM_THRESHOLD_BYTES;
  const freelistRow = database.prepare("PRAGMA freelist_count").get() as { freelist_count: number } | undefined;
  const pageSizeRow = database.prepare("PRAGMA page_size").get() as { page_size: number } | undefined;
  const freelist = freelistRow?.freelist_count ?? 0;
  const pageSize = pageSizeRow?.page_size ?? 0;
  let vacuumed = false;
  if (freelist * pageSize > threshold) {
    database.exec("VACUUM");
    vacuumed = true;
  }
  return { messagesDeleted, threadStateDeleted, vacuumed, dryRun };
}

export interface SearchHit {
  threadId: string;
  messageId: string;
  at: number;
  role: string;
  kind: string;
  /** the matched text, trimmed to a window around the first hit */
  snippet: string;
  /** where the match sits inside `snippet`, for highlighting */
  matchStart: number;
  matchLength: number;
  /** room messages: which member said it */
  from?: string;
}

/** Case-insensitive substring search over text messages and activity tool names,
 * newest first. Filters purely on plain columns (`role`, `text`, `content`,
 * `kind`, `tool_name`) so large databases avoid per-row JSON parsing in the
 * scan predicate. */
export function searchMessages(query: string, limit = 40, threadId?: string): SearchHit[] {
  const needle = query.trim().toLowerCase();
  if (!needle) return [];
  // escape LIKE wildcards so a literal % or _ in the query stays literal
  const pattern = `%${needle.replace(/([\\%_])/g, "\\$1")}%`;
  const scope = threadId ? "thread_id = ? AND " : "";
  const statement = db().prepare(
    "SELECT thread_id, id, at, role, kind, text, content, tool_name, json_extract(json, '$.from.name') AS from_name FROM messages " +
      `WHERE ${scope}role IN ('user', 'bot') ` +
      "  AND ((lower(COALESCE(text, content, '')) LIKE ? ESCAPE '\\') " +
      "   OR (kind = 'activity' AND tool_name IS NOT NULL AND lower(tool_name) LIKE ? ESCAPE '\\')) " +
      "ORDER BY at DESC LIMIT ?",
  );
  // SAFETY: query returns columns from `messages` and JSON1 extractions.
  const rows = (threadId
    ? statement.all(threadId, pattern, pattern, limit)
    : statement.all(pattern, pattern, limit)) as Array<{
    thread_id: string;
    id: string;
    at: number;
    role: string;
    kind: string;
    text: string | null;
    content: string | null;
    tool_name: string | null;
    from_name: string | null;
  }>;
  return rows.map((row) => {
    const haystack = row.kind === "activity" ? (row.tool_name ?? "") : (row.text ?? row.content ?? "");
    const hitAt = Math.max(0, haystack.toLowerCase().indexOf(needle));
    const start = Math.max(0, hitAt - 60);
    const end = Math.min(haystack.length, hitAt + needle.length + 90);
    const head = start > 0 ? "…" : "";
    const body = haystack.slice(start, end).replace(/\s+/g, " ").trim();
    const snippet = head + body + (end < haystack.length ? "…" : "");
    // whitespace folding can shift the offset; find the match again inside
    const folded = needle.replace(/\s+/g, " ");
    const matchStart = snippet.toLowerCase().indexOf(folded);
    return {
      threadId: row.thread_id,
      messageId: row.id,
      at: row.at,
      role: row.role,
      kind: row.kind,
      snippet,
      matchStart: matchStart < 0 ? head.length : matchStart,
      // A defensive fallback must not mark arbitrary snippet text as the hit.
      matchLength: matchStart < 0 ? 0 : folded.length,
      ...(row.from_name ? { from: row.from_name } : {}),
    };
  });
}

/** Message IDs on a thread's active branch (root → active_leaf_id), read via
 * recursive CTE over the `(thread_id, id)` primary key without loading or
 * parsing the full thread. */
export function activePathIds(threadId: string): Set<string> {
  const database = db();
  // SAFETY: `active_leaf_id` is a nullable TEXT column on `thread_state`.
  const state = database
    .prepare("SELECT active_leaf_id FROM thread_state WHERE thread_id = ?")
    .get(threadId) as { active_leaf_id: string | null } | undefined;
  let leafId = state?.active_leaf_id ?? null;
  if (!leafId) {
    // Match Store.cacheThread(): a legacy thread with no active_leaf_id uses
    // its newest row as the active leaf.
    // SAFETY: `id` is a TEXT NOT NULL column on `messages`.
    const tail = database
      .prepare("SELECT id FROM messages WHERE thread_id = ? ORDER BY rowid DESC LIMIT 1")
      .get(threadId) as { id: string } | undefined;
    leafId = tail?.id ?? null;
  }
  if (!leafId) return new Set();
  const cached = activePathCache.get(threadId);
  if (cached && cached.leafId === leafId) {
    activePathCache.delete(threadId);
    activePathCache.set(threadId, cached);
    return cached.ids;
  }
  // SAFETY: recursive CTE projects only `id` (TEXT NOT NULL) using `UNION` to
  // guard against any parentId cycle. When `$.parentId` is absent (legacy rows
  // where `parentId === undefined`), fall back to the preceding `rowid`,
  // matching `Store.cacheThread`; an explicit `parentId: null` stops at root.
  const rows = database
    .prepare(
      "WITH RECURSIVE branch(id, parent_id) AS (" +
        "  SELECT m.id, CASE WHEN json_type(m.json, '$.parentId') IS NULL " +
        "    THEN (SELECT p.id FROM messages p WHERE p.thread_id = m.thread_id AND p.rowid < m.rowid ORDER BY p.rowid DESC LIMIT 1) " +
        "    ELSE json_extract(m.json, '$.parentId') END " +
        "  FROM messages m WHERE m.thread_id = ? AND m.id = ? " +
        "  UNION " +
        "  SELECT m.id, CASE WHEN json_type(m.json, '$.parentId') IS NULL " +
        "    THEN (SELECT p.id FROM messages p WHERE p.thread_id = m.thread_id AND p.rowid < m.rowid ORDER BY p.rowid DESC LIMIT 1) " +
        "    ELSE json_extract(m.json, '$.parentId') END " +
        "  FROM messages m JOIN branch b ON m.id = b.parent_id WHERE m.thread_id = ?" +
        ") SELECT id FROM branch",
    )
    .all(threadId, leafId, threadId) as Array<{ id: string }>;
  const ids = new Set(rows.map((row) => row.id));
  if (activePathCache.size >= ACTIVE_PATH_CACHE_LIMIT) {
    const oldest = activePathCache.keys().next().value;
    if (oldest !== undefined) activePathCache.delete(oldest);
  }
  activePathCache.set(threadId, { leafId, ids });
  return ids;
}

/** Test/shutdown hook — closes the handle so a wiped DATA_DIR starts clean. */
export function closeMessageDb(): void {
  activePathCache.clear();
  threadSummaryCache.clear();
  legacyRoomRequests.clear();
  try {
    handle?.close();
  } catch {
    // shutdown/test dispose; the handle is dropped either way
  }
  handle = null;
  handlePath = null;
}
