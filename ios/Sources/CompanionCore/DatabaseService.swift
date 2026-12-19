import CryptoKit
import Foundation
import SQLite3

public struct ThreadRecord: Equatable, Sendable, Identifiable {
    public let id: String
    public let title: String
    public let botId: String?
    public let createdAt: Double
    public let updatedAt: Double

    public init(id: String, title: String, botId: String? = nil, createdAt: Double = Date().timeIntervalSince1970, updatedAt: Double = Date().timeIntervalSince1970) {
        self.id = id
        self.title = title
        self.botId = botId
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}

public struct MessageRecord: Equatable, Sendable, Identifiable {
    public let id: String
    public let threadId: String
    public let role: String
    public let kind: String
    public let content: String
    public let createdAt: Double
    public let model: String?
    public let activeLeafId: String?
    /// The part of the source message JSON the native columns have no home for.
    ///
    /// The legacy store keeps a message's parent id, its reactions, its card,
    /// its tool payload and its audio inside the message's own JSON.  The
    /// native columns carry the text of a message, so the rest of that JSON is
    /// kept verbatim here instead of being dropped, and the native app can
    /// read it back.
    public let metadataJSON: String?

    public init(
        id: String,
        threadId: String,
        role: String,
        kind: String = "text",
        content: String,
        createdAt: Double = Date().timeIntervalSince1970,
        model: String? = nil,
        activeLeafId: String? = nil,
        metadataJSON: String? = nil
    ) {
        self.id = id
        self.threadId = threadId
        self.role = role
        self.kind = kind
        self.content = content
        self.createdAt = createdAt
        self.model = model
        self.activeLeafId = activeLeafId
        self.metadataJSON = metadataJSON
    }
}

public struct DatabaseSearchResult: Equatable, Sendable, Identifiable {
    public let id: String
    public let threadId: String
    public let snippet: String
    public let content: String
    public let createdAt: Double

    public init(id: String, threadId: String, snippet: String, content: String, createdAt: Double) {
        self.id = id
        self.threadId = threadId
        self.snippet = snippet
        self.content = content
        self.createdAt = createdAt
    }
}

public struct RoutineRunRecord: Equatable, Sendable, Identifiable {
    public let id: String
    public let routineId: String
    public let botId: String
    public let status: String
    public let startedAt: Double
    public let completedAt: Double?
    public let error: String?

    public init(
        id: String,
        routineId: String,
        botId: String,
        status: String,
        startedAt: Double = Date().timeIntervalSince1970,
        completedAt: Double? = nil,
        error: String? = nil
    ) {
        self.id = id
        self.routineId = routineId
        self.botId = botId
        self.status = status
        self.startedAt = startedAt
        self.completedAt = completedAt
        self.error = error
    }
}

public struct WebhookDeliveryRecord: Equatable, Sendable, Identifiable {
    public let id: String
    public let webhookId: String
    public let botId: String?
    public let statusCode: Int?
    public let deliveredAt: Double
    public let payload: String?
    public let response: String?

    public init(
        id: String,
        webhookId: String,
        botId: String? = nil,
        statusCode: Int? = nil,
        deliveredAt: Double = Date().timeIntervalSince1970,
        payload: String? = nil,
        response: String? = nil
    ) {
        self.id = id
        self.webhookId = webhookId
        self.botId = botId
        self.statusCode = statusCode
        self.deliveredAt = deliveredAt
        self.payload = payload
        self.response = response
    }
}

public struct StoredBotRecord: Equatable, Sendable, Identifiable {
    public let id: String
    public let name: String
    public let threadId: String?
    public let createdAt: Double
    public let snoozedUntil: Double?
    public let rawJSON: String

    public init(id: String, name: String, threadId: String? = nil, createdAt: Double, snoozedUntil: Double? = nil, rawJSON: String) {
        self.id = id
        self.name = name
        self.threadId = threadId
        self.createdAt = createdAt
        self.snoozedUntil = snoozedUntil
        self.rawJSON = rawJSON
    }
}

/// A room: several bots sharing one conversation.
///
/// The columns carry what the roster reads without touching the stored
/// JSON, and the JSON carries the room as the window's shape has it: its
/// members, its responder and its bulletin.
public struct StoredRoomRecord: Equatable, Sendable, Identifiable {
    public let id: String
    public let name: String
    public let threadId: String
    public let createdAt: Double
    public let rawJSON: String

    public init(id: String, name: String, threadId: String, createdAt: Double, rawJSON: String) {
        self.id = id
        self.name = name
        self.threadId = threadId
        self.createdAt = createdAt
        self.rawJSON = rawJSON
    }
}

public struct StoredRoutineRecord: Equatable, Sendable, Identifiable {
    public let id: String
    public let name: String
    public let botId: String
    public let schedule: String
    public let enabled: Bool
    public let createdAt: Double
    public let updatedAt: Double
    public let rawJSON: String

    public init(
        id: String,
        name: String,
        botId: String,
        schedule: String,
        enabled: Bool,
        createdAt: Double,
        updatedAt: Double,
        rawJSON: String
    ) {
        self.id = id
        self.name = name
        self.botId = botId
        self.schedule = schedule
        self.enabled = enabled
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.rawJSON = rawJSON
    }
}

public struct StoredWebhookRecord: Equatable, Sendable, Identifiable {
    public let id: String
    public let endpointId: String
    public let name: String
    public let botId: String
    public let enabled: Bool
    public let createdAt: Double
    public let updatedAt: Double
    public let rawJSON: String

    public init(
        id: String,
        endpointId: String,
        name: String,
        botId: String,
        enabled: Bool,
        createdAt: Double,
        updatedAt: Double,
        rawJSON: String
    ) {
        self.id = id
        self.endpointId = endpointId
        self.name = name
        self.botId = botId
        self.enabled = enabled
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.rawJSON = rawJSON
    }
}

public enum DatabaseError: LocalizedError, Equatable {
    case openFailed(String)
    case executionFailed(String)
    case prepareFailed(String)
    case stepFailed(String)
    case notFound
    /// A message id is already owned by a different thread.
    ///
    /// `messages` is keyed on `id`, while the legacy Node store keys a message
    /// on `(thread_id, id)`, so the same message id can exist in two threads
    /// there.  Writing it here would either drop a message or move it out of
    /// the thread that owns it, so the write is refused instead.
    case messageThreadConflict(id: String, existingThreadId: String, incomingThreadId: String)

    public var errorDescription: String? {
        switch self {
        case .openFailed(let msg): return "Failed to open SQLite database: \(msg)"
        case .executionFailed(let msg): return "SQLite execution failed: \(msg)"
        case .prepareFailed(let msg): return "SQLite statement prepare failed: \(msg)"
        case .stepFailed(let msg): return "SQLite step failed: \(msg)"
        case .notFound: return "Requested record not found in database"
        case .messageThreadConflict(let id, let existingThreadId, let incomingThreadId):
            return "Message '\(id)' already belongs to thread '\(existingThreadId)' and cannot be written to thread '\(incomingThreadId)'."
        }
    }
}

/// The room's setup is durable.  Its transcript and in-flight state are separate.
private struct NativeRoomSettings: Codable {
    var name: String
    var memberIds: [String]
    var defaultResponder: GroupResponder
    var bulletin: String
    var cwd: String?
    var section: String? = nil
    var pinnedMessageId: String? = nil
    var dm: Bool? = nil
}

extension Room {
    /// Compare opaque identifiers by their stored bytes, including responder order.
    /// Renames, pins and section moves do not change who can receive a message.
    public func hasSameNativeAudience(as other: Room) -> Bool {
        id.utf8.elementsEqual(other.id.utf8) && threadId.utf8.elementsEqual(other.threadId.utf8)
            && createdAt == other.createdAt && !isBotToBot && !other.isBotToBot
            && bulletin.utf8.elementsEqual(other.bulletin.utf8)
            && memberIds.elementsEqual(other.memberIds) { $0.utf8.elementsEqual($1.utf8) }
            && defaultResponder.kind == other.defaultResponder.kind
            && defaultResponder.botId.map { Data($0.utf8) } == other.defaultResponder.botId.map { Data($0.utf8) }
            && cwd.map { Data($0.utf8) } == other.cwd.map { Data($0.utf8) }
    }
}

public enum NativeRoomOrganizationChange: Sendable {
    case rename(String)
    case section(String?)
}

enum NativeRoomOrganizationError: LocalizedError, Equatable {
    case unavailable, wrongThread, nameChanged, sectionChanged, invalidName, invalidSection
    case membershipChanged, unavailableMember, invalidLead, invalidBulletin, busy

    var errorDescription: String? {
        switch self {
        case .unavailable: return "This Room is unavailable."
        case .wrongThread: return "This Room switched conversations.\u{00A0} Open it again."
        case .nameChanged: return "This Room’s name changed.\u{00A0} Open Rename Room again."
        case .sectionChanged: return "This Room’s section changed.\u{00A0} Open Move To Section again."
        case .membershipChanged: return "This Room changed.\u{00A0} Open Edit Members again."
        case .unavailableMember: return "Choose one or more available bots on This Mac."
        case .invalidLead: return "Choose a lead bot who is a member of this Room."
        case .invalidBulletin: return "Keep the Room bulletin within 12,000 characters."
        case .busy: return "Wait for the current Room activity to finish and try again."
        case .invalidName: return "Enter a Room name between 1 and 100 characters."
        case .invalidSection: return "Enter a section name between 1 and \(BotOrganize.sectionMaxLength) characters."
        }
    }
}

enum NativeRoomMessagePinError: Error, Equatable, LocalizedError {
    case invalidIDs, roomMissing, wrongThread, pinChanged, messageMissing

    var errorDescription: String? {
        switch self {
        case .invalidIDs: return "Choose a message from this Room."
        case .roomMissing: return "This Room is unavailable."
        case .wrongThread: return "This Room switched conversations.\u{00A0} Choose the message again."
        case .pinChanged: return "This conversation’s pin changed.\u{00A0} Choose the message again."
        case .messageMissing: return "This message is unavailable in the conversation."
        }
    }
}

enum NativeBotMessagePinError: Error, Equatable, LocalizedError {
    case invalidIDs, botMissing, wrongThread, pinChanged, messageMissing

    var errorDescription: String? {
        switch self {
        case .invalidIDs: return "Choose a message from this bot’s conversation."
        case .botMissing: return "This bot is unavailable."
        case .wrongThread: return "Choose a message in this bot’s active main conversation."
        case .pinChanged: return "This conversation’s pin changed.\u{00A0} Choose the message again."
        case .messageMissing: return "This message is unavailable in the conversation."
        }
    }
}

enum NativeBotOrganizationError: Error, Equatable, LocalizedError {
    case unsupportedChange, unavailable, changed, invalidSection, archiveChief, archiveLastActiveBot, chiefConflict

    var errorDescription: String? {
        switch self {
        case .unsupportedChange: return "Choose one supported bot organization action."
        case .unavailable: return "This bot is unavailable."
        case .changed: return "This setting changed.\u{00A0} Open the bot menu and try again."
        case .invalidSection: return "Enter a section name of up to \(BotOrganize.sectionMaxLength) characters."
        case .archiveChief: return BotOrganize.archiveChiefFirst
        case .archiveLastActiveBot: return BotOrganize.archiveKeepOneBot
        case .chiefConflict: return "That section already has a Chief of Staff."
        }
    }
}

private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// Native Swift SQLite persistence engine with WAL mode and FTS5 full-text search.
/// Replaces flat JSON transcript parsing and fsyncSync file rewrites with sub-millisecond
/// transactional reads, concurrent background writes, and instant snippet search.
public actor DatabaseService {
    private var db: OpaquePointer?
    private var visibleTranscriptIndex: OpaquePointer?
    private var profileObservers: [UUID: AsyncStream<NativeBotProfile>.Continuation] = [:]
    private var roomSettingsObservers: [UUID: AsyncStream<Room>.Continuation] = [:]
    private let databasePath: String

    /// Opens the native store.
    ///
    /// - Parameters:
    ///   - path: the store path, or nil for an in-memory store.
    ///   - createSchemaIfNeeded: false opens an already-provisioned store
    ///     without running the schema DDL.  The performance harness uses it
    ///     to time the launch path rather than the installer, because
    ///     `CREATE TABLE IF NOT EXISTS` is first-run install work.
    public init(path: String? = nil, createSchemaIfNeeded: Bool = true) throws {
        let dbPath = path ?? ":memory:"
        self.databasePath = dbPath
        if let parent = path.flatMap({ URL(fileURLWithPath: $0).deletingLastPathComponent().path }), parent != "/" && !parent.isEmpty {
            try? FileManager.default.createDirectory(atPath: parent, withIntermediateDirectories: true)
        }

        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        if sqlite3_open_v2(dbPath, &handle, flags, nil) != SQLITE_OK {
            let msg = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "Unknown error"
            sqlite3_close(handle)
            throw DatabaseError.openFailed(msg)
        }
        self.db = handle

        // Another writer can hold the store's write lock, so an ordinary open
        // waits for it instead of failing with SQLITE_BUSY.  The pragma is set
        // before the first statement that can need the lock.
        try execute(sql: "PRAGMA busy_timeout = 5000;")
        try execute(sql: "PRAGMA journal_mode = WAL;")
        // sqlite3_exec reports no error when WAL is unsupported and SQLite
        // silently keeps rollback journaling; read the mode back so the
        // degradation is loud instead of invisible.
        if let mode = try queryString(sql: "PRAGMA journal_mode;"), mode.lowercased() != "wal" {
            NSLog("DatabaseService: WAL journal_mode unavailable (got '\(mode)'); concurrent reads and crash-safe writes are degraded on this filesystem.")
        }
        try execute(sql: "PRAGMA synchronous = NORMAL;")
        try execute(sql: "PRAGMA foreign_keys = ON;")
        // REPLACE-style writes fire delete+insert trigger pairs; without this,
        // the FTS delete triggers do not cascade.
        try execute(sql: "PRAGMA recursive_triggers = ON;")

        try createSchema(createIfNeeded: createSchemaIfNeeded)
    }

    deinit {
        if let visibleTranscriptIndex { sqlite3_close(visibleTranscriptIndex) }
        if let db = db {
            sqlite3_close(db)
        }
    }

    private func queryString(sql: String) throws -> String? {
        guard let db = db else { throw DatabaseError.openFailed("Database connection closed") }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        guard let cText = sqlite3_column_text(stmt, 0) else { return nil }
        return String(cString: cText)
    }

    private func execute(sql: String) throws {
        guard let db = db else { throw DatabaseError.openFailed("Database connection closed") }
        var errmsg: UnsafeMutablePointer<CChar>?
        if sqlite3_exec(db, sql, nil, nil, &errmsg) != SQLITE_OK {
            let msg = errmsg.map { String(cString: $0) } ?? "Unknown error"
            sqlite3_free(errmsg)
            throw DatabaseError.executionFailed(msg)
        }
    }

    /// Creates the native schema.
    ///
    /// - Parameter createIfNeeded: false leaves an already-provisioned store
    ///   alone.  The performance harness opens the store this way so the
    ///   launch path is timed instead of the installer.
    private func createSchema(createIfNeeded: Bool = true) throws {
        guard createIfNeeded else { return }
        let schema = """
        CREATE TABLE IF NOT EXISTS threads (
            id TEXT PRIMARY KEY,
            title TEXT NOT NULL,
            bot_id TEXT,
            created_at REAL NOT NULL,
            updated_at REAL NOT NULL
        );

        CREATE TABLE IF NOT EXISTS messages (
            id TEXT PRIMARY KEY,
            thread_id TEXT NOT NULL,
            role TEXT NOT NULL,
            kind TEXT NOT NULL DEFAULT 'text',
            content TEXT NOT NULL,
            created_at REAL NOT NULL,
            model TEXT,
            active_leaf_id TEXT,
            metadata_json TEXT,
            FOREIGN KEY (thread_id) REFERENCES threads(id) ON DELETE CASCADE
        );

        CREATE INDEX IF NOT EXISTS idx_messages_thread_created ON messages(thread_id, created_at);
        CREATE INDEX IF NOT EXISTS idx_messages_thread_created_id ON messages(thread_id, created_at, id);
        CREATE INDEX IF NOT EXISTS idx_messages_thread_leaf ON messages(thread_id, created_at)
            WHERE active_leaf_id IS NOT NULL;

        CREATE VIRTUAL TABLE IF NOT EXISTS messages_fts USING fts5(
            content,
            thread_id UNINDEXED,
            message_id UNINDEXED,
            tokenize = '\(Self.transcriptTokenizer)'
        );

        CREATE TABLE IF NOT EXISTS routine_runs (
            id TEXT PRIMARY KEY,
            routine_id TEXT NOT NULL,
            bot_id TEXT NOT NULL,
            status TEXT NOT NULL,
            started_at REAL NOT NULL,
            completed_at REAL,
            error TEXT
        );

        CREATE INDEX IF NOT EXISTS idx_routine_runs_routine ON routine_runs(routine_id, started_at);

        CREATE TABLE IF NOT EXISTS native_event_waits (
            wait_id TEXT PRIMARY KEY,
            bot_id TEXT NOT NULL,
            status TEXT NOT NULL,
            created_at REAL NOT NULL,
            deadline_at REAL NOT NULL,
            revision INTEGER NOT NULL DEFAULT 0,
            snapshot_json TEXT NOT NULL
        );

        CREATE INDEX IF NOT EXISTS idx_native_event_waits_bot_status ON native_event_waits(bot_id, status);

        CREATE TABLE IF NOT EXISTS native_event_wait_dispatches (
            wait_id TEXT PRIMARY KEY,
            accepted_at REAL NOT NULL
        );

        INSERT OR IGNORE INTO native_event_wait_dispatches (wait_id, accepted_at)
        SELECT wait_id, created_at FROM native_event_waits
        WHERE status IN ('accepted', 'completed')
           OR (status = 'held' AND json_extract(snapshot_json, '$.admissionHold') IS NULL);

        CREATE TABLE IF NOT EXISTS routine_request_receipts (
            request_id TEXT PRIMARY KEY,
            message_id TEXT NOT NULL,
            bot_id TEXT NOT NULL,
            thread_id TEXT NOT NULL,
            action TEXT NOT NULL,
            fingerprint_version INTEGER NOT NULL,
            fingerprint TEXT NOT NULL,
            result_id TEXT NOT NULL,
            applied_at REAL NOT NULL
        );

        CREATE TABLE IF NOT EXISTS webhook_deliveries (
            id TEXT PRIMARY KEY,
            webhook_id TEXT NOT NULL,
            bot_id TEXT,
            status_code INTEGER,
            delivered_at REAL NOT NULL,
            payload TEXT,
            response TEXT
        );

        CREATE INDEX IF NOT EXISTS idx_webhook_deliveries ON webhook_deliveries(webhook_id, delivered_at);

        CREATE TABLE IF NOT EXISTS bots (
            id TEXT PRIMARY KEY,
            name TEXT NOT NULL,
            thread_id TEXT,
            created_at REAL NOT NULL,
            snoozed_until REAL,
            raw_json TEXT NOT NULL
        );

        CREATE TABLE IF NOT EXISTS native_rooms (
            id TEXT PRIMARY KEY NOT NULL,
            thread_id TEXT NOT NULL UNIQUE REFERENCES threads(id) ON DELETE CASCADE,
            settings_json TEXT NOT NULL
        );

        CREATE TRIGGER IF NOT EXISTS native_room_thread_stays_unowned
        BEFORE UPDATE OF bot_id ON threads
        WHEN NEW.bot_id IS NOT NULL AND EXISTS (SELECT 1 FROM native_rooms WHERE thread_id = OLD.id)
        BEGIN
            SELECT RAISE(ABORT, 'Room threads cannot be assigned to a bot');
        END;

        CREATE TRIGGER IF NOT EXISTS native_room_thread_is_not_a_bot_main_thread
        BEFORE INSERT ON bots
        WHEN EXISTS (SELECT 1 FROM native_rooms WHERE thread_id = NEW.thread_id)
        BEGIN
            SELECT RAISE(ABORT, 'Room threads cannot be used as a bot main thread');
        END;

        CREATE TABLE IF NOT EXISTS native_mac_send_queue (
            sequence INTEGER PRIMARY KEY AUTOINCREMENT,
            id TEXT NOT NULL UNIQUE,
            submission_id TEXT NOT NULL UNIQUE,
            bot_id TEXT NOT NULL,
            thread_id TEXT NOT NULL,
            draft TEXT NOT NULL,
            prompt TEXT NOT NULL,
            digest TEXT NOT NULL,
            attachment_count INTEGER NOT NULL,
            enqueued_at REAL NOT NULL,
            state TEXT NOT NULL CHECK (state IN ('waiting', 'claimed', 'blocked', 'committed', 'interrupted', 'settled', 'cancelled')),
            failure TEXT,
            outcome TEXT,
            revision INTEGER NOT NULL DEFAULT 0
        );
        CREATE INDEX IF NOT EXISTS native_mac_queue_fifo ON native_mac_send_queue(bot_id, sequence)
            WHERE state IN ('waiting', 'claimed', 'blocked', 'committed', 'interrupted');

        CREATE TABLE IF NOT EXISTS rooms (
            id TEXT PRIMARY KEY,
            name TEXT NOT NULL,
            thread_id TEXT NOT NULL,
            created_at REAL NOT NULL,
            raw_json TEXT NOT NULL
        );

        CREATE TRIGGER IF NOT EXISTS room_thread_stays_unowned
        BEFORE UPDATE OF bot_id ON threads
        WHEN NEW.bot_id IS NOT NULL AND EXISTS (SELECT 1 FROM rooms WHERE thread_id = OLD.id)
        BEGIN
            SELECT RAISE(ABORT, 'Room threads cannot be assigned to a bot');
        END;

        CREATE TRIGGER IF NOT EXISTS room_thread_is_not_a_bot_main_thread
        BEFORE INSERT ON bots
        WHEN EXISTS (SELECT 1 FROM rooms WHERE thread_id = NEW.thread_id)
        BEGIN
            SELECT RAISE(ABORT, 'Room threads cannot be used as a bot main thread');
        END;

        CREATE TABLE IF NOT EXISTS routines (
            id TEXT PRIMARY KEY,
            name TEXT NOT NULL,
            bot_id TEXT NOT NULL,
            schedule TEXT NOT NULL,
            enabled INTEGER NOT NULL DEFAULT 1,
            created_at REAL NOT NULL,
            updated_at REAL NOT NULL,
            raw_json TEXT NOT NULL
        );

        CREATE TABLE IF NOT EXISTS webhooks (
            id TEXT PRIMARY KEY,
            endpoint_id TEXT NOT NULL,
            name TEXT NOT NULL,
            bot_id TEXT NOT NULL,
            enabled INTEGER NOT NULL DEFAULT 1,
            created_at REAL NOT NULL,
            updated_at REAL NOT NULL,
            raw_json TEXT NOT NULL
        );
        """
        try execute(sql: schema)
        // A store provisioned by an earlier native build does not carry the
        // metadata column yet, so add it when it is missing.  The check keeps
        // the launch path free of a write on a store that is already current.
        if try !tableHasColumn("metadata_json", inTable: "messages") {
            try execute(sql: "ALTER TABLE messages ADD COLUMN metadata_json TEXT;")
        }
        try execute(sql: """
            CREATE INDEX IF NOT EXISTS idx_messages_thread_branch ON messages(thread_id)
            WHERE \(Self.nativeBotBranchEvidence);
            """)
        if try !tableHasColumn("revision", inTable: "native_event_waits") {
            try execute(sql: "ALTER TABLE native_event_waits ADD COLUMN revision INTEGER NOT NULL DEFAULT 0;")
        }
        if try !tableHasColumn("snoozed_until", inTable: "bots") {
            try execute(sql: "ALTER TABLE bots ADD COLUMN snoozed_until REAL;")
        }
        if try !tableHasColumn("revision", inTable: "native_mac_send_queue") {
            try nativeMacQueueTransaction {
                if try !tableHasColumn("revision", inTable: "native_mac_send_queue") {
                    try execute(sql: "ALTER TABLE native_mac_send_queue ADD COLUMN revision INTEGER NOT NULL DEFAULT 0;")
                }
            }
        }
        try ensureMessageTriggers()
    }

    /// Whether a table carries a named column.
    ///
    /// The table name is an internal constant, never anything from a caller.
    private func tableHasColumn(_ column: String, inTable table: String) throws -> Bool {
        guard let db = db else { throw DatabaseError.openFailed("Database connection closed") }
        let sql = "PRAGMA table_info(\(table));"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }

        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let name = sqlite3_column_text(stmt, 1) else { continue }
            if String(cString: name) == column {
                return true
            }
        }
        return false
    }

    /// Makes sure the FTS triggers exist and carry the current bodies.
    ///
    /// A store that predates the rewrite ran legacy trigger bodies: the
    /// insert trigger let SQLite assign the FTS rowid itself, and the update
    /// trigger removed a row by `message_id` before inserting a replacement
    /// with a new rowid.  A store still running those bodies ends up with an
    /// FTS rowid that no longer matches `messages.rowid`, so a search can pair
    /// a snippet with the wrong message.
    ///
    /// A healthy store already carries the three current triggers, so it is
    /// opened with no DDL at all.  A store that predates the rewrite, or one
    /// whose triggers were lost to an interrupted launch, has them replaced
    /// inside a single transaction: the drops, the creates and the index
    /// rebuild commit together, so a crash cannot leave the store with no
    /// triggers and a permanently stale index.
    private func ensureMessageTriggers() throws {
        let legacyTriggerCount = try countLegacyMessageTriggers()
        let currentTriggerCount = try countCurrentMessageTriggers()
        if currentTriggerCount == 3 && legacyTriggerCount == 0 {
            return
        }

        try execute(sql: "BEGIN IMMEDIATE TRANSACTION;")
        do {
            for name in ["trg_messages_ai", "trg_messages_ad", "trg_messages_au"] {
                try execute(sql: "DROP TRIGGER IF EXISTS \(name);")
            }
            try execute(sql: """
            CREATE TRIGGER trg_messages_ai AFTER INSERT ON messages BEGIN
                INSERT INTO messages_fts(rowid, content, thread_id, message_id)
                VALUES (new.rowid, new.content, new.thread_id, new.id);
            END;

            CREATE TRIGGER trg_messages_ad AFTER DELETE ON messages BEGIN
                DELETE FROM messages_fts WHERE rowid = old.rowid;
            END;

            CREATE TRIGGER trg_messages_au AFTER UPDATE ON messages BEGIN
                DELETE FROM messages_fts WHERE rowid = old.rowid;
                INSERT INTO messages_fts(rowid, content, thread_id, message_id)
                VALUES (new.rowid, new.content, new.thread_id, new.id);
            END;
            """)

            // The index is rebuilt only when the store was still carrying the
            // legacy bodies, because those bodies are what let the FTS rowid
            // drift away from the message rowid it belongs to.
            if legacyTriggerCount > 0 {
                try resyncFTSIndexInCurrentTransaction()
            }
            try execute(sql: "COMMIT;")
        } catch {
            try? execute(sql: "ROLLBACK;")
            throw error
        }
    }

    /// Counts the message triggers that still carry a legacy body.
    ///
    /// A current body names `rowid`; a legacy one lets SQLite assign the FTS
    /// rowid itself.
    private func countLegacyMessageTriggers() throws -> Int {
        try countMessageTriggers(matching: "sql NOT LIKE '%rowid%'")
    }

    /// Counts the message triggers that carry the current body.
    private func countCurrentMessageTriggers() throws -> Int {
        try countMessageTriggers(matching: "sql LIKE '%rowid%'")
    }

    /// Counts the message triggers whose stored body matches the predicate.
    private func countMessageTriggers(matching predicate: String) throws -> Int {
        let sql = """
        SELECT COUNT(*) FROM sqlite_master
        WHERE type = 'trigger'
          AND name IN ('trg_messages_ai', 'trg_messages_ad', 'trg_messages_au')
          AND \(predicate);
        """
        guard let value = try queryString(sql: sql) else { return 0 }
        return Int(value) ?? 0
    }

    /// Rebuilds the FTS index from `messages` so every index rowid matches the
    /// message rowid it belongs to.
    ///
    /// Runs inside the caller's transaction, so the rebuilt index and the
    /// replaced triggers commit together.
    private func resyncFTSIndexInCurrentTransaction() throws {
        try execute(sql: "DELETE FROM messages_fts;")
        try execute(sql: """
        INSERT INTO messages_fts(rowid, content, thread_id, message_id)
        SELECT rowid, content, thread_id, id FROM messages;
        """)
    }

    // MARK: - Thread Operations

    public func upsertThread(_ thread: ThreadRecord) throws {
        _ = try writeThread(thread, sql: """
        INSERT INTO threads (id, title, bot_id, created_at, updated_at)
        VALUES (?1, ?2, ?3, ?4, ?5)
        ON CONFLICT(id) DO UPDATE SET
            title = excluded.title,
            bot_id = excluded.bot_id,
            updated_at = excluded.updated_at;
        """)
    }

    /// Creates a conversation only if its bot still exists in the same store.
    func insertThreadForExistingBot(_ thread: ThreadRecord) throws -> Bool {
        try writeThread(thread, sql: """
        INSERT INTO threads (id, title, bot_id, created_at, updated_at)
        SELECT ?1, ?2, ?3, ?4, ?5 WHERE EXISTS (SELECT 1 FROM bots WHERE id = ?3);
        """) == 1
    }

    /// A typed /new leaves its source intact and requires a writable, nonempty conversation.
    func insertAfterIdleConversation(_ thread: ThreadRecord, sourceID: String) throws {
        guard let botID = thread.botId else { throw NativeDesktopThreadArchiveError.unavailable }
        try execute(sql: "BEGIN IMMEDIATE TRANSACTION;")
        do {
            try requireWritableDesktopThread(botId: botID, threadId: sourceID)
            guard let bot = try nativeBotOrganizationRecords(id: botID).first?.bot,
                  bot.id.utf8.elementsEqual(botID.utf8), bot.hidden != true, !bot.isOff,
                  try !loadMessages(forThread: sourceID, limit: 1).isEmpty else {
                throw NativeDesktopThreadArchiveError.unavailable
            }
            guard bot.busy != true, bot.inflightThreadId == nil,
                  try !hasUnfinishedNativeMacSends(botId: botID),
                  try !hasBlockingDesktopThreadWait(botId: botID) else {
                throw NativeDesktopBotManagementError.botBusy
            }
            try Task.checkCancellation()
            guard try insertThreadForExistingBot(thread) else { throw NativeDesktopThreadArchiveError.unavailable }
            try execute(sql: "COMMIT;")
        } catch {
            try? execute(sql: "ROLLBACK;")
            throw error
        }
    }

    private func writeThread(_ thread: ThreadRecord, sql: String) throws -> Int32 {
        guard let db = db else { throw DatabaseError.openFailed("Database connection closed") }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }

        sqlite3_bind_text(stmt, 1, (thread.id as NSString).utf8String, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 2, (thread.title as NSString).utf8String, -1, SQLITE_TRANSIENT)
        if let botId = thread.botId {
            sqlite3_bind_text(stmt, 3, (botId as NSString).utf8String, -1, SQLITE_TRANSIENT)
        } else {
            sqlite3_bind_null(stmt, 3)
        }
        sqlite3_bind_double(stmt, 4, thread.createdAt)
        sqlite3_bind_double(stmt, 5, thread.updatedAt)

        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw DatabaseError.stepFailed(String(cString: sqlite3_errmsg(db)))
        }
        return sqlite3_changes(db)
    }

    public func loadThreads(forBot botId: String? = nil, limit: Int = 100) throws -> [ThreadRecord] {
        guard let db = db else { throw DatabaseError.openFailed("Database connection closed") }
        let sql = botId == nil
            ? "SELECT id, title, bot_id, created_at, updated_at FROM threads ORDER BY updated_at DESC LIMIT ?1;"
            : "SELECT id, title, bot_id, created_at, updated_at FROM threads WHERE bot_id = ?2 ORDER BY updated_at DESC LIMIT ?1;"

        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }

        sqlite3_bind_int(stmt, 1, Int32(limit))
        if let botId = botId {
            sqlite3_bind_text(stmt, 2, (botId as NSString).utf8String, -1, SQLITE_TRANSIENT)
        }

        var results: [ThreadRecord] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let id = String(cString: sqlite3_column_text(stmt, 0))
            let title = String(cString: sqlite3_column_text(stmt, 1))
            let botId = sqlite3_column_type(stmt, 2) != SQLITE_NULL ? String(cString: sqlite3_column_text(stmt, 2)) : nil
            let createdAt = sqlite3_column_double(stmt, 3)
            let updatedAt = sqlite3_column_double(stmt, 4)
            results.append(ThreadRecord(id: id, title: title, botId: botId, createdAt: createdAt, updatedAt: updatedAt))
        }
        return results
    }

    public func deleteThread(id: String) throws {
        guard let db = db else { throw DatabaseError.openFailed("Database connection closed") }
        let sql = "DELETE FROM threads WHERE id = ?1;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }

        sqlite3_bind_text(stmt, 1, (id as NSString).utf8String, -1, SQLITE_TRANSIENT)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw DatabaseError.stepFailed(String(cString: sqlite3_errmsg(db)))
        }
    }

    public func deleteBot(id: String) throws {
        guard let db = db else { throw DatabaseError.openFailed("Database connection closed") }
        let sql = "DELETE FROM bots WHERE id = ?1;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }

        sqlite3_bind_text(stmt, 1, (id as NSString).utf8String, -1, SQLITE_TRANSIENT)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw DatabaseError.stepFailed(String(cString: sqlite3_errmsg(db)))
        }
    }

    func containsBot(id: String) throws -> Bool {
        guard let db else { throw DatabaseError.openFailed("Database connection closed") }
        guard !id.isEmpty, !id.contains("\0") else { return false }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT 1 FROM bots WHERE id = ?1;", -1, &stmt, nil) == SQLITE_OK else {
            throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, (id as NSString).utf8String, -1, SQLITE_TRANSIENT)
        switch sqlite3_step(stmt) {
        case SQLITE_ROW: return true
        case SQLITE_DONE: return false
        default: throw DatabaseError.stepFailed(String(cString: sqlite3_errmsg(db)))
        }
    }

    public func nativeBotProfileChanges() -> AsyncStream<NativeBotProfile> {
        let id = UUID()
        let (stream, continuation) = AsyncStream<NativeBotProfile>.makeStream(bufferingPolicy: .bufferingNewest(256))
        profileObservers[id] = continuation
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeProfileObserver(id) }
        }
        return stream
    }

    private func removeProfileObserver(_ id: UUID) { profileObservers.removeValue(forKey: id) }

    private func publishProfile(_ bot: Bot, includesMessagePin: Bool = false, includesOrganization: Bool = false) {
        let profile = NativeBotProfile(
            bot: bot, includesMessagePin: includesMessagePin, includesOrganization: includesOrganization
        )
        for continuation in profileObservers.values { continuation.yield(profile) }
    }

    /// A phone can acknowledge only the displayed main conversation.
    func markPairedNativeBotRead(
        botId: String, threadId: String, authorization: NativeBotProfileAuthorization
    ) throws {
        try authorization.perform {
            guard let current = try nativeBotOrganizationRecords(id: botId).first?.bot,
                  current.id.utf8.elementsEqual(botId.utf8), current.hidden != true,
                  current.threadId.utf8.elementsEqual(threadId.utf8) else {
                throw NativeBotOrganizationError.unavailable
            }
            if current.unread {
                _ = try changeNativeBotOrganization(current, patch: .init(unread: false))
            }
        }
    }

    func changeNativeBotOrganization(_ original: Bot, patch: BotOrganizePatch) throws -> Bot {
        guard patch.pinnedMessageId == nil, patch.chiefOfStaff == nil else {
            throw NativeBotOrganizationError.unsupportedChange
        }
        guard !original.id.isEmpty, !original.threadId.isEmpty,
              !original.id.utf8.contains(0), !original.threadId.utf8.contains(0) else {
            throw NativeBotOrganizationError.unavailable
        }
        try Task.checkCancellation()
        try execute(sql: "BEGIN IMMEDIATE TRANSACTION;")
        let saved: Bot
        do {
            guard let current = try nativeBotOrganizationRecords(id: original.id).first,
                  current.bot.threadId.utf8.elementsEqual(original.threadId.utf8) else {
                throw NativeBotOrganizationError.unavailable
            }
            let fields = try nativeBotOrganizationFields(patch, original: original, current: current.bot)
            let json = String(decoding: try JSONSerialization.data(withJSONObject: fields), as: UTF8.self)
            try Task.checkCancellation()
            let changed = try executeBotMutation(
                "UPDATE bots SET raw_json = json_patch(raw_json, ?2) WHERE id = ?1;", id: original.id, patch: json
            )
            guard changed == 1, let updated = try nativeBotOrganizationRecords(id: original.id).first,
                  updated.bot.threadId.utf8.elementsEqual(original.threadId.utf8) else {
                throw NativeBotOrganizationError.unavailable
            }
            var bot = updated.bot
            bot.messages = nil
            bot.hasMore = nil
            bot.supportsScopedMessagePins = NativeDesktopFleetSource.ownsBotMessagePinScope(
                bot, record: updated.record, thread: try loadThread(id: bot.threadId)
            ) ? true : nil
            try Task.checkCancellation()
            try execute(sql: "COMMIT;")
            saved = bot
        } catch {
            try? execute(sql: "ROLLBACK;")
            throw error
        }
        publishProfile(saved, includesOrganization: true)
        return saved
    }

    private func nativeBotOrganizationFields(
        _ patch: BotOrganizePatch, original: Bot, current: Bot
    ) throws -> [String: Any] {
        switch (patch.hidden, patch.pinned, patch.unread, patch.section) {
        case let (hidden?, nil, nil, nil):
            guard (current.hidden == true) == (original.hidden == true) else { throw NativeBotOrganizationError.changed }
            if hidden {
                guard current.chiefOfStaff != true else { throw NativeBotOrganizationError.archiveChief }
                if current.hidden != true {
                    let roster = try nativeBotOrganizationRecords()
                    guard roster.contains(where: { !$0.bot.id.utf8.elementsEqual(current.id.utf8) && $0.bot.hidden != true }) else {
                        throw NativeBotOrganizationError.archiveLastActiveBot
                    }
                    if try hasUnfinishedNativeMacSends(botId: current.id) || hasBlockingDesktopThreadWait(botId: current.id) {
                        throw NativeDesktopThreadArchiveError.working
                    }
                }
            }
            return ["hidden": hidden]
        case let (nil, pinned?, nil, nil):
            guard (current.pinned == true) == (original.pinned == true) else { throw NativeBotOrganizationError.changed }
            return ["pinned": pinned]
        case let (nil, nil, unread?, nil):
            guard current.unread == original.unread else { throw NativeBotOrganizationError.changed }
            return ["unread": unread]
        case let (nil, nil, nil, section?):
            guard current.section.map({ Data($0.utf8) }) == original.section.map({ Data($0.utf8) }) else {
                throw NativeBotOrganizationError.changed
            }
            let name: String?
            switch section {
            case let .set(value):
                guard let normalized = BotOrganize.sectionName(from: value), !normalized.utf8.contains(0) else {
                    throw NativeBotOrganizationError.invalidSection
                }
                name = normalized
            case .clear:
                name = nil
            }
            // Match the sidebar's canonical String equality for display sections.
            if current.chiefOfStaff == true, BotOrganize.normalizedSection(current.section) != name {
                let roster = try nativeBotOrganizationRecords()
                if roster.contains(where: { candidate in
                    !candidate.bot.id.utf8.elementsEqual(current.id.utf8) && candidate.bot.chiefOfStaff == true
                        && BotOrganize.normalizedSection(candidate.bot.section) == name
                }) {
                    throw NativeBotOrganizationError.chiefConflict
                }
            }
            return ["section": name.map { $0 as Any } ?? NSNull()]
        default:
            throw NativeBotOrganizationError.unsupportedChange
        }
    }

    /// Check the persisted roster inside the write transaction.  Require the
    /// JSON identity, bot columns, and owning thread to agree byte for byte.
    private func nativeBotOrganizationRecords(id: String? = nil) throws -> [(bot: Bot, record: StoredBotRecord)] {
        guard let db else { throw DatabaseError.openFailed("Database connection closed") }
        let idFilter = id == nil ? "" : "AND bots.id = ?1"
        let sql = """
            SELECT bots.id, bots.name, bots.thread_id, bots.created_at, bots.snoozed_until, bots.raw_json
            FROM bots JOIN threads ON threads.id = bots.thread_id AND threads.bot_id = bots.id
            WHERE instr(bots.id, char(0)) = 0 AND instr(bots.thread_id, char(0)) = 0
              AND instr(bots.raw_json, char(0)) = 0
              AND CASE WHEN json_valid(bots.raw_json) THEN
                  json_extract(bots.raw_json, '$.id') = bots.id
                  AND json_extract(bots.raw_json, '$.threadId') = bots.thread_id
                  AND NOT EXISTS (
                      SELECT 1 FROM json_each(bots.raw_json)
                      WHERE key IN ('id', 'threadId', 'hidden', 'pinned', 'unread', 'section', 'chiefOfStaff')
                      GROUP BY key HAVING count(*) > 1
                  )
              ELSE 0 END
              \(idFilter);
            """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }
        if let id { sqlite3_bind_text(stmt, 1, (id as NSString).utf8String, -1, SQLITE_TRANSIENT) }
        let decoder = JSONDecoder()
        var records: [(bot: Bot, record: StoredBotRecord)] = []
        while true {
            try Task.checkCancellation()
            switch sqlite3_step(stmt) {
            case SQLITE_ROW:
                let record = storedBot(from: stmt)
                guard !record.id.isEmpty, let threadId = record.threadId, !threadId.isEmpty,
                      let bot = try? decoder.decode(Bot.self, from: Data(record.rawJSON.utf8)),
                      bot.id.utf8.elementsEqual(record.id.utf8), bot.threadId.utf8.elementsEqual(threadId.utf8) else {
                    continue
                }
                records.append((bot, record))
            case SQLITE_DONE:
                return records
            default:
                throw DatabaseError.stepFailed(String(cString: sqlite3_errmsg(db)))
            }
        }
    }

    static func isNativeBotMessagePinID(_ id: String) -> Bool {
        id.utf8.count <= CompanionFieldLimits.waitIdentifier && BotOrganize.isMessageId(id)
    }

    func setNativeBotMessagePin(
        botId: String, threadId: String, pinnedMessageId: String?, expectedPinnedMessageId: String?,
        authorization: NativeBotProfileAuthorization? = nil
    ) throws {
        guard let selectedId = pinnedMessageId ?? expectedPinnedMessageId,
              [pinnedMessageId, expectedPinnedMessageId].compactMap({ $0 }).allSatisfy(Self.isNativeBotMessagePinID) else {
            throw NativeBotMessagePinError.invalidIDs
        }
        try execute(sql: "BEGIN IMMEDIATE TRANSACTION;")
        let saved: Bot
        do {
            var bot = try nativeBotMessagePinOwner(botId: botId, threadId: threadId)
            let current = bot.pinnedMessageId.map { Data($0.utf8) }
            guard current == expectedPinnedMessageId.map({ Data($0.utf8) }) else {
                throw NativeBotMessagePinError.pinChanged
            }
            guard try eligibleNativeBotMessagePins(threadId: threadId, messageIds: [selectedId]).contains(Data(selectedId.utf8)) else {
                throw NativeBotMessagePinError.messageMissing
            }
            let patch: [String: Any] = ["pinnedMessageId": pinnedMessageId.map { $0 as Any } ?? NSNull()]
            let json = String(decoding: try JSONSerialization.data(withJSONObject: patch), as: UTF8.self)
            func commit() throws {
                try Task.checkCancellation()
                let changed = try executeBotMutation("""
                    UPDATE bots SET raw_json = json_patch(raw_json, ?2)
                    WHERE id = ?1 AND json_extract(raw_json, '$.id') = id;
                    """, id: botId, patch: json)
                guard changed == 1 else { throw NativeBotMessagePinError.botMissing }
                try execute(sql: "COMMIT;")
            }
            if let authorization { try authorization.perform(commit) } else { try commit() }
            bot.pinnedMessageId = pinnedMessageId
            saved = bot
        } catch {
            try? execute(sql: "ROLLBACK;")
            throw error
        }
        publishProfile(saved, includesMessagePin: true)
    }

    func requireNativeBotMessagePin(botId: String, threadId: String, messageId: String) throws {
        guard Self.isNativeBotMessagePinID(messageId) else { throw NativeBotMessagePinError.invalidIDs }
        try execute(sql: "BEGIN;")
        do {
            let bot = try nativeBotMessagePinOwner(botId: botId, threadId: threadId)
            guard bot.pinnedMessageId?.utf8.elementsEqual(messageId.utf8) == true else {
                throw NativeBotMessagePinError.pinChanged
            }
            guard try eligibleNativeBotMessagePins(threadId: threadId, messageIds: [messageId]).contains(Data(messageId.utf8)) else {
                throw NativeBotMessagePinError.messageMissing
            }
            try execute(sql: "COMMIT;")
        } catch {
            try? execute(sql: "ROLLBACK;")
            throw error
        }
    }

    func nativeBotMessagePinCandidates(botId: String, threadId: String, messageIds: [String]) throws -> Set<Data> {
        let candidates = messageIds.filter(Self.isNativeBotMessagePinID)
        guard !candidates.isEmpty else { return [] }
        try execute(sql: "BEGIN;")
        do {
            _ = try nativeBotMessagePinOwner(botId: botId, threadId: threadId)
            let eligible = try eligibleNativeBotMessagePins(threadId: threadId, messageIds: candidates)
            try execute(sql: "COMMIT;")
            return eligible
        } catch {
            try? execute(sql: "ROLLBACK;")
            throw error
        }
    }

    private func nativeBotMessagePinOwner(botId: String, threadId: String) throws -> Bot {
        guard Self.isNativeBotMessagePinID(botId), Self.isNativeBotMessagePinID(threadId) else {
            throw NativeBotMessagePinError.invalidIDs
        }
        guard let record = try loadBot(id: botId), record.id.utf8.elementsEqual(botId.utf8),
              let bot = try? JSONDecoder().decode(Bot.self, from: Data(record.rawJSON.utf8)),
              bot.id.utf8.elementsEqual(botId.utf8) else { throw NativeBotMessagePinError.botMissing }
        guard bot.threadId.utf8.elementsEqual(threadId.utf8),
              NativeDesktopFleetSource.ownsBotMessagePinScope(bot, record: record, thread: try loadThread(id: threadId)) else {
            throw NativeBotMessagePinError.wrongThread
        }
        return bot
    }

    private func eligibleNativeBotMessagePins(threadId: String, messageIds: [String]) throws -> Set<Data> {
        guard let db else { throw DatabaseError.openFailed("Database connection closed") }
        let branch = try nativeBotMessageBranch(threadId: threadId)
        let sql = """
        SELECT message.id, message.thread_id, message.role, message.kind, message.content, message.created_at,
               message.model, message.active_leaf_id, message.metadata_json, message.rowid
        FROM (SELECT DISTINCT value FROM json_each(?2)) AS requested
        CROSS JOIN messages AS message ON message.id = requested.value
        WHERE message.thread_id = ?1;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }
        let ids = String(decoding: try JSONEncoder().encode(messageIds), as: UTF8.self)
        sqlite3_bind_text(stmt, 1, (threadId as NSString).utf8String, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 2, (ids as NSString).utf8String, -1, SQLITE_TRANSIENT)
        var eligible: Set<Data> = []
        var ancestryCandidates: Set<Data> = []
        candidateRows: while true {
            switch sqlite3_step(stmt) {
            case SQLITE_ROW:
                try Task.checkCancellation()
                let message = messageRecord(from: stmt)
                guard let visible = NativeDesktopFleetSource.message(from: message), visible.queued != true,
                      (StoredTranscriptMessage(message).metadata["queued"] as? Bool) != true,
                      BotOrganize.canPin(visible) else { continue }
                let id = Data(message.id.utf8)
                // Rows after the last branch metadata are chronological native appends.
                if let branch, sqlite3_column_int64(stmt, 9) <= branch.lastRow {
                    ancestryCandidates.insert(id)
                } else {
                    eligible.insert(id)
                }
            case SQLITE_DONE:
                break candidateRows
            default:
                throw DatabaseError.stepFailed(String(cString: sqlite3_errmsg(db)))
            }
        }

        if let branch, !ancestryCandidates.isEmpty {
            eligible.formUnion(try nativeBotMessageAncestors(threadId: threadId, leafId: branch.leafId, candidates: ancestryCandidates))
        }
        return eligible
    }

    private func nativeBotMessageAncestors(threadId: String, leafId: String, candidates: Set<Data>) throws -> Set<Data> {
        guard let db else { throw DatabaseError.openFailed("Database connection closed") }
        let sql = """
        SELECT CASE WHEN json_valid(metadata_json) THEN
                   metadata_json -> '$.parentId'
               END,
               CASE WHEN \(Self.legacyBotBranchEvidence) THEN content END,
               role, kind, created_at
        FROM messages WHERE id = ?1 AND thread_id = ?2;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 2, (threadId as NSString).utf8String, -1, SQLITE_TRANSIENT)
        let decoder = JSONDecoder()
        var matches: Set<Data> = []
        var visited: Set<Data> = []
        var next: String? = leafId
        while let id = next, matches.count < candidates.count {
            try Task.checkCancellation()
            let key = Data(id.utf8)
            guard !id.isEmpty, !id.utf8.contains(0), visited.insert(key).inserted else { break }
            sqlite3_reset(stmt)
            sqlite3_bind_text(stmt, 1, (id as NSString).utf8String, -1, SQLITE_TRANSIENT)
            switch sqlite3_step(stmt) {
            case SQLITE_ROW:
                if candidates.contains(key) { matches.insert(key) }
                if let parent = sqlite3_column_text(stmt, 0) {
                    next = try? decoder.decode(String.self, from: Data(bytes: parent, count: Int(sqlite3_column_bytes(stmt, 0))))
                } else if let content = sqlite3_column_text(stmt, 1) {
                    let row = MessageRecord(
                        id: id, threadId: threadId, role: String(cString: sqlite3_column_text(stmt, 2)),
                        kind: String(cString: sqlite3_column_text(stmt, 3)), content: String(cString: content),
                        createdAt: sqlite3_column_double(stmt, 4)
                    )
                    next = StoredTranscriptMessage(row).metadata["parentId"] as? String
                } else {
                    next = nil
                }
            case SQLITE_DONE:
                return matches
            default:
                throw DatabaseError.stepFailed(String(cString: sqlite3_errmsg(db)))
            }
        }
        return matches
    }

    private static let legacyBotBranchEvidence = """
    (metadata_json IS NULL AND CASE
        WHEN substr(ltrim(content, char(9, 10, 13, 32)), 1, 1) = '{' AND json_valid(content)
            THEN json_type(content, '$.parentId') IS NOT NULL
        ELSE 0 END)
    """

    private static let nativeBotBranchEvidence = """
    (active_leaf_id IS NOT NULL OR CASE
        WHEN json_valid(metadata_json) THEN json_type(metadata_json, '$.parentId') IS NOT NULL
        ELSE \(legacyBotBranchEvidence) END)
    """

    /// Imported histories carry a saved leaf and parent links.  Native bot
    /// dispatch appends unlinked rows, which form a chronological continuation.
    private func nativeBotMessageBranch(threadId: String) throws -> (leafId: String, lastRow: Int64)? {
        guard let db else { throw DatabaseError.openFailed("Database connection closed") }
        let sql = """
        SELECT id, thread_id, role, kind, content, created_at, model, active_leaf_id, metadata_json, rowid,
               (SELECT active_leaf_id FROM messages
                WHERE thread_id = ?1 AND active_leaf_id IS NOT NULL ORDER BY created_at DESC, rowid DESC LIMIT 1)
        FROM messages WHERE thread_id = ?1 AND \(Self.nativeBotBranchEvidence)
        ORDER BY rowid DESC;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, (threadId as NSString).utf8String, -1, SQLITE_TRANSIENT)
        while true {
            switch sqlite3_step(stmt) {
            case SQLITE_ROW:
                try Task.checkCancellation()
                let row = messageRecord(from: stmt)
                guard row.activeLeafId != nil || StoredTranscriptMessage(row).metadata["parentId"] != nil else { continue }
                let column: Int32 = sqlite3_column_type(stmt, 10) == SQLITE_NULL ? 0 : 10
                let leaf = String(decoding: UnsafeBufferPointer(
                    start: sqlite3_column_text(stmt, column), count: Int(sqlite3_column_bytes(stmt, column))
                ), as: UTF8.self)
                return (leaf, sqlite3_column_int64(stmt, 9))
            case SQLITE_DONE:
                return nil
            default:
                throw DatabaseError.stepFailed(String(cString: sqlite3_errmsg(db)))
            }
        }
    }

    func updatePairedBotProfile(
        id: String, patch: BotProfilePatch, authorization: NativeBotProfileAuthorization
    ) throws -> Bot {
        try execute(sql: "BEGIN IMMEDIATE TRANSACTION;")
        let updated: Bot
        do {
            guard let record = try loadBot(id: id), record.id.utf8.elementsEqual(id.utf8),
                  let bot = try? JSONDecoder().decode(Bot.self, from: Data(record.rawJSON.utf8)),
                  bot.id.utf8.elementsEqual(id.utf8),
                  record.threadId?.utf8.elementsEqual(bot.threadId.utf8) != false,
                  let thread = try loadThread(id: bot.threadId), thread.id.utf8.elementsEqual(bot.threadId.utf8),
                  thread.botId?.utf8.elementsEqual(id.utf8) == true else {
                throw DatabaseError.notFound
            }

            updated = try authorization.perform {
                try Task.checkCancellation()
                try writeDesktopBotProfile(id: id, patch: patch, paired: true)
                guard let record = try loadBot(id: id) else { throw DatabaseError.notFound }
                var saved = try JSONDecoder().decode(Bot.self, from: Data(record.rawJSON.utf8))
                saved.messages = nil
                saved.hasMore = nil
                try execute(sql: "COMMIT;")
                return saved
            }
        } catch {
            try? execute(sql: "ROLLBACK;")
            throw error
        }
        publishProfile(updated)
        return updated
    }

    func updateDesktopBotProfile(
        id: String, patch: BotProfilePatch, backupEdit: NativeCodexBackupEdit? = nil
    ) throws {
        if let backupEdit {
            // Reserve the writer before comparing the saved list. Updating a
            // profile and its array must be one all-or-nothing operation.
            try execute(sql: "BEGIN IMMEDIATE TRANSACTION;")
            do {
                try Task.checkCancellation()
                try writeDesktopBotProfile(id: id, patch: patch, paired: false, backupEdit: backupEdit)
                try execute(sql: "COMMIT;")
            } catch {
                try? execute(sql: "ROLLBACK;")
                throw error
            }
        } else {
            try writeDesktopBotProfile(id: id, patch: patch, paired: false)
        }
        if let record = try? loadBot(id: id),
           let bot = try? JSONDecoder().decode(Bot.self, from: Data(record.rawJSON.utf8)),
           record.id.utf8.elementsEqual(bot.id.utf8) {
            publishProfile(bot)
        }
    }

    /// Apply only the supplied display fields to the current raw record.  Keeping
    /// this as an UPDATE preserves unknown harness settings and cannot recreate
    /// a bot that a concurrent delete has removed.
    private func writeDesktopBotProfile(
        id: String, patch: BotProfilePatch, paired: Bool, backupEdit: NativeCodexBackupEdit? = nil
    ) throws {
        if let backupEdit {
            guard !paired, patch.modelSelection == backupEdit.selection else {
                throw NativeDesktopBotManagementError.invalidModelSelection
            }
        }
        var encoded = try JSONEncoder().encode(patch)
        let fields = try JSONSerialization.jsonObject(with: encoded) as? [String: Any]
        var editable: Set<String> = ["name", "title", "description", "notifications", "avatarCrop"]
        if !paired { editable.insert("modelSelection") }
        guard let fields, Set(fields.keys).isSubset(of: editable), !paired || !fields.isEmpty,
              patch.avatarCrop?.isNativeProfileChoice != false else {
            throw NativeDesktopBotManagementError.unsupportedProfileFields
        }
        if let name = patch.name,
           name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || name.utf16.count > 100 || name.contains("\0") {
            throw NativeDesktopBotManagementError.invalidName
        }
        guard (patch.title?.utf16.count ?? 0) <= 200, (patch.description?.utf16.count ?? 0) <= 4_000 else {
            throw NativeDesktopBotManagementError.profileTooLong
        }
        // Changing drivers also changes how credentials are resolved.  The
        // window can change only the model on the engine already registered.
        if let selection = patch.modelSelection {
            guard let record = try loadBot(id: id),
                  let bot = try? JSONDecoder().decode(Bot.self, from: Data(record.rawJSON.utf8)),
                  bot.id.utf8.elementsEqual(id.utf8),
                  selection.instanceId.utf8.elementsEqual(bot.modelSelection.instanceId.utf8) else {
                throw NativeDesktopBotManagementError.invalidModelSelection
            }
            var changes = fields
            var model: [String: Any] = ["model": selection.model]
            if let backupEdit {
                guard try backupEdit.matchesStored(bot, thread: record.threadId, rawJSON: record.rawJSON) else {
                    throw NativeDesktopBotManagementError.invalidModelSelection
                }
                try requireWritableDesktopThread(botId: id, threadId: bot.threadId)
                if let slots = backupEdit.selection.fallbacks {
                    model["fallbacks"] = slots.map { ["instanceId": $0.instanceId, "model": $0.model] }
                } else {
                    model["fallbacks"] = NSNull()
                }
            } else {
                // A primary-only change must leave imported fallback options intact.
                if NativeCodexBackupEdit.canEdit(bot), let slots = bot.modelSelection.fallbacks, !slots.isEmpty,
                   NativeCodexBackupEdit.validationMessage(
                       bot: bot, primaryModel: selection.model, models: slots.map(\.model)
                   ) != nil {
                    throw NativeDesktopBotManagementError.invalidModelSelection
                }
                guard MacModelSettings.nativeSelection(selection.model, from: bot.modelSelection) == selection else {
                    throw NativeDesktopBotManagementError.invalidModelSelection
                }
            }
            if selection.latest == nil { model["latest"] = NSNull() }
            changes["modelSelection"] = model
            encoded = try JSONSerialization.data(withJSONObject: changes)
        }
        let changed = try executeBotMutation("""
            UPDATE bots SET
                name = COALESCE(json_extract(?2, '$.name'), name),
                raw_json = json_patch(raw_json, ?2)
            WHERE id = ?1 AND json_extract(raw_json, '$.id') = id;
            """, id: id, patch: String(decoding: encoded, as: UTF8.self))
        guard changed == 1 else { throw DatabaseError.notFound }
    }

    /// Archive metadata follows the task in the bot record.  SQL ownership is
    /// checked in the same transaction, including for threads created natively
    /// that do not yet have a task entry in that record.
    func setDesktopThreadArchived(
        botId: String, threadId: String, expectedArchivedAt: Double?, archived: Bool,
        now: Date = Date()
    ) throws -> BotTask {
        guard !threadId.isEmpty, !threadId.utf8.contains(0),
              expectedArchivedAt?.isFinite != false else { throw NativeDesktopThreadArchiveError.unavailable }
        try execute(sql: "BEGIN IMMEDIATE TRANSACTION;")
        do {
            guard let record = try loadBot(id: botId), record.id.utf8.elementsEqual(botId.utf8),
                  let thread = try loadThread(id: threadId), thread.id.utf8.elementsEqual(threadId.utf8),
                  thread.botId?.utf8.elementsEqual(botId.utf8) == true else {
                throw NativeDesktopThreadArchiveError.unavailable
            }
            guard let bot = try? JSONDecoder().decode(Bot.self, from: Data(record.rawJSON.utf8)),
                  bot.id.utf8.elementsEqual(botId.utf8),
                  record.threadId?.utf8.elementsEqual(bot.threadId.utf8) != false,
                  try loadThreads(forBot: botId, limit: -1).filter({ $0.id == threadId }).count == 1 else {
                throw NativeDesktopThreadArchiveError.unavailable
            }
            let tasks = bot.tasks ?? []
            // String equality also detects canonically equivalent aliases.  An
            // alias alone is never taken as the exact task to update.
            let matches = tasks.indices.filter { tasks[$0].threadId == threadId }
            guard matches.count <= 1,
                  matches.first.map({ tasks[$0].threadId.utf8.elementsEqual(threadId.utf8) }) != false else {
                throw NativeDesktopThreadArchiveError.unavailable
            }
            let index = matches.first
            var task = NativeDesktopFleetSource.task(from: thread, metadata: index.map { tasks[$0] })
            guard task.archivedAt == expectedArchivedAt else { throw NativeDesktopThreadArchiveError.changed }

            if archived && task.archivedAt == nil {
                let liveThread = bot.inflightThreadId ?? bot.threadId
                if (bot.busy == true || bot.inflightThreadId != nil) && liveThread.utf8.elementsEqual(threadId.utf8) {
                    throw NativeDesktopThreadArchiveError.working
                }
                if try hasBlockingDesktopThreadWait(botId: botId, threadId: threadId) {
                    throw NativeDesktopThreadArchiveError.working
                }
                if try hasUnfinishedNativeMacSends(botId: botId, threadId: threadId) {
                    throw NativeDesktopThreadArchiveError.working
                }
                let archivedAt = now.timeIntervalSince1970 * 1000
                guard archivedAt.isFinite else { throw NativeDesktopThreadArchiveError.unavailable }
                task.archivedAt = archivedAt
            } else if !archived {
                task.archivedAt = nil
            }

            if task.archivedAt != expectedArchivedAt {
                let sql: String
                let value: String?
                if let index {
                    let path = "$.tasks[\(index)].archivedAt"
                    sql = task.archivedAt == nil
                        ? "UPDATE bots SET raw_json = json_remove(raw_json, '\(path)') WHERE id = ?1;"
                        : "UPDATE bots SET raw_json = json_set(raw_json, '\(path)', json(?2)) WHERE id = ?1;"
                    value = task.archivedAt.map { String($0) }
                } else {
                    sql = """
                        UPDATE bots SET raw_json = json_insert(
                            CASE WHEN json_type(raw_json, '$.tasks') = 'array' THEN raw_json
                                 ELSE json_set(raw_json, '$.tasks', json_array()) END,
                            '$.tasks[#]', json(?2)
                        ) WHERE id = ?1;
                        """
                    value = String(decoding: try JSONEncoder().encode(task), as: UTF8.self)
                }
                guard try executeBotMutation(sql, id: botId, patch: value) == 1 else {
                    throw NativeDesktopThreadArchiveError.unavailable
                }
            }
            try execute(sql: "COMMIT;")
            return task
        } catch {
            try? execute(sql: "ROLLBACK;")
            throw error
        }
    }

    private func hasBlockingDesktopThreadWait(botId: String, threadId: String? = nil) throws -> Bool {
        guard let db else { throw DatabaseError.openFailed("Database connection closed") }
        let sql = """
            SELECT 1 FROM native_event_waits
            WHERE bot_id = ?1 AND status NOT IN ('completed', 'cancelled', 'expired')
              AND (?2 IS NULL OR CASE WHEN json_valid(snapshot_json) THEN
                    CASE WHEN json_type(snapshot_json, '$.threadId') = 'text'
                         THEN json_extract(snapshot_json, '$.threadId') = ?2 ELSE 1 END
                  ELSE 1 END)
            LIMIT 1;
            """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, (botId as NSString).utf8String, -1, SQLITE_TRANSIENT)
        if let threadId { sqlite3_bind_text(stmt, 2, (threadId as NSString).utf8String, -1, SQLITE_TRANSIENT) }
        switch sqlite3_step(stmt) {
        case SQLITE_ROW: return true
        case SQLITE_DONE: return false
        default: throw DatabaseError.stepFailed(String(cString: sqlite3_errmsg(db)))
        }
    }

    /// Only SQL ownership determines which histories go with a bot.  A stale
    /// task reference in an imported profile cannot delete another bot's thread.
    func deleteDesktopBot(id: String) throws {
        try execute(sql: "BEGIN IMMEDIATE TRANSACTION;")
        do {
            if try hasUnfinishedNativeMacSends(botId: id) { throw NativeMacQueueError.unfinished }
            guard try executeBotMutation("DELETE FROM bots WHERE id = ?1;", id: id) == 1 else {
                throw DatabaseError.notFound
            }
            for sql in [
                "DELETE FROM threads WHERE bot_id = ?1;",
                "DELETE FROM routines WHERE bot_id = ?1;",
                "DELETE FROM webhooks WHERE bot_id = ?1;",
                "DELETE FROM native_event_waits WHERE bot_id = ?1;"
            ] {
                _ = try executeBotMutation(sql, id: id)
            }
            try execute(sql: "COMMIT;")
        } catch {
            try? execute(sql: "ROLLBACK;")
            throw error
        }
    }

    private func executeBotMutation(_ sql: String, id: String, patch: String? = nil) throws -> Int32 {
        guard let db else { throw DatabaseError.openFailed("Database connection closed") }
        guard !id.isEmpty, !id.contains("\0") else { throw DatabaseError.notFound }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, (id as NSString).utf8String, -1, SQLITE_TRANSIENT)
        if let patch { sqlite3_bind_text(stmt, 2, (patch as NSString).utf8String, -1, SQLITE_TRANSIENT) }
        guard sqlite3_step(stmt) == SQLITE_DONE else { throw DatabaseError.stepFailed(String(cString: sqlite3_errmsg(db))) }
        return sqlite3_changes(db)
    }

    // MARK: - Native Rooms

    /// Creates a room and its thread together.  A room always starts with a
    /// new thread so it cannot pick up another conversation's history.
    func insertNativeRoom(_ room: Room) throws {
        guard let db else { throw DatabaseError.openFailed("Database connection closed") }
        guard !room.id.isEmpty, !room.id.utf8.contains(0),
              !room.threadId.isEmpty, !room.threadId.utf8.contains(0),
              !room.name.utf8.contains(0), room.createdAt.isFinite else {
            throw DatabaseError.executionFailed("Invalid native room record")
        }

        let settings = NativeRoomSettings(
            name: room.name, memberIds: room.memberIds, defaultResponder: room.defaultResponder,
            bulletin: room.bulletin, cwd: room.cwd
        )
        let json = String(decoding: try JSONEncoder().encode(settings), as: UTF8.self)
        let seconds = room.createdAt / 1000
        let thread = ThreadRecord(id: room.threadId, title: room.name, createdAt: seconds, updatedAt: seconds)

        try execute(sql: "BEGIN IMMEDIATE TRANSACTION;")
        do {
            let inserted = try writeThread(thread, sql: """
            INSERT INTO threads (id, title, bot_id, created_at, updated_at)
            SELECT ?1, ?2, ?3, ?4, ?5 WHERE NOT EXISTS (SELECT 1 FROM bots WHERE thread_id = ?1);
            """)
            guard inserted == 1 else {
                throw DatabaseError.executionFailed("A bot already uses the room's thread ID")
            }

            let sql = "INSERT INTO native_rooms (id, thread_id, settings_json) VALUES (?1, ?2, ?3);"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
                throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
            }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_text(stmt, 1, (room.id as NSString).utf8String, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 2, (room.threadId as NSString).utf8String, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 3, (json as NSString).utf8String, -1, SQLITE_TRANSIENT)
            guard sqlite3_step(stmt) == SQLITE_DONE else {
                throw DatabaseError.stepFailed(String(cString: sqlite3_errmsg(db)))
            }

            try execute(sql: "COMMIT;")
        } catch {
            try? execute(sql: "ROLLBACK;")
            throw error
        }
    }

    func loadNativeRoom(id: String) throws -> Room? {
        try nativeRooms(id: id).first
    }

    func loadNativeRooms() throws -> [Room] {
        try nativeRooms()
    }

    private func nativeRooms(id: String? = nil) throws -> [Room] {
        guard let db else { throw DatabaseError.openFailed("Database connection closed") }
        let sql = """
        SELECT room.id, room.thread_id, room.settings_json, thread.created_at
        FROM native_rooms AS room
        JOIN threads AS thread ON thread.id = room.thread_id
        \(id == nil ? "ORDER BY room.rowid DESC" : "WHERE room.id = ?1");
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }
        if let id {
            // Reject a truncated alias for a different room before SQLite binds it.
            guard !id.utf8.contains(0) else { return [] }
            sqlite3_bind_text(stmt, 1, (id as NSString).utf8String, -1, SQLITE_TRANSIENT)
        }

        let decoder = JSONDecoder()
        var rooms: [Room] = []
        while true {
            switch sqlite3_step(stmt) {
            case SQLITE_ROW:
                let id = String(cString: sqlite3_column_text(stmt, 0))
                let threadId = String(cString: sqlite3_column_text(stmt, 1))
                let json = String(cString: sqlite3_column_text(stmt, 2))
                let settings = try decoder.decode(NativeRoomSettings.self, from: Data(json.utf8))
                rooms.append(Room(
                    id: id, threadId: threadId, name: settings.name, memberIds: settings.memberIds,
                    defaultResponder: settings.defaultResponder, bulletin: settings.bulletin, unread: false,
                    createdAt: sqlite3_column_double(stmt, 3) * 1000, dm: settings.dm, section: settings.section, cwd: settings.cwd,
                    supportsScopedMessagePins: true, pinnedMessageId: settings.pinnedMessageId
                ))
            case SQLITE_DONE:
                return rooms
            default:
                throw DatabaseError.stepFailed(String(cString: sqlite3_errmsg(db)))
            }
        }
    }

    public func nativeRoomMessagePinChanges() -> AsyncStream<Room> {
        nativeRoomSettingsChanges()
    }

    /// Each snapshot includes membership, name, section and the message pin after commit.
    public func nativeRoomSettingsChanges() -> AsyncStream<Room> {
        let id = UUID()
        let (stream, continuation) = AsyncStream<Room>.makeStream(bufferingPolicy: .bufferingNewest(256))
        roomSettingsObservers[id] = continuation
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeRoomSettingsObserver(id) }
        }
        return stream
    }

    private func removeRoomSettingsObserver(_ id: UUID) { roomSettingsObservers.removeValue(forKey: id) }

    /// Apply a Mac window edit only if the displayed Room still owns its thread
    /// and the edited field still has the displayed value.
    @discardableResult
    private func editNativeRoom(_ room: Room, apply: (Room) throws -> Void) throws -> Room {
        guard !room.isBotToBot, BotOrganize.isMessageId(room.id), BotOrganize.isMessageId(room.threadId) else {
            throw NativeRoomOrganizationError.unavailable
        }
        try Task.checkCancellation()
        try execute(sql: "BEGIN IMMEDIATE TRANSACTION;")
        let saved: Room
        do {
            guard let current = try loadNativeRoom(id: room.id), current.id.utf8.elementsEqual(room.id.utf8) else {
                throw NativeRoomOrganizationError.unavailable
            }
            guard current.threadId.utf8.elementsEqual(room.threadId.utf8), try ownsNativeRoomThread(room.threadId) else {
                throw NativeRoomOrganizationError.wrongThread
            }
            try apply(current)
            guard let updated = try loadNativeRoom(id: room.id) else {
                throw NativeRoomOrganizationError.unavailable
            }
            try Task.checkCancellation()
            try execute(sql: "COMMIT;")
            saved = updated
        } catch {
            try? execute(sql: "ROLLBACK;")
            throw error
        }
        for continuation in roomSettingsObservers.values { continuation.yield(saved) }
        return saved
    }

    func changeNativeRoomOrganization(_ room: Room, change: NativeRoomOrganizationChange) throws {
        try editNativeRoom(room) { current in
            switch change {
            case .rename(let raw):
                let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !raw.utf8.contains(0), !name.isEmpty, name.utf16.count <= 100 else {
                    throw NativeRoomOrganizationError.invalidName
                }
                guard current.name.utf8.elementsEqual(room.name.utf8) else {
                    throw NativeRoomOrganizationError.nameChanged
                }
                if !name.utf8.elementsEqual(current.name.utf8) {
                    try writeNativeRoomSetting("$.name", value: name, roomId: room.id, threadId: room.threadId)
                    try writeNativeRoomThreadTitle(name, threadId: room.threadId)
                }
            case .section(let raw):
                let section = raw.flatMap(BotOrganize.sectionName(from:))
                guard raw == nil || (raw?.utf8.contains(0) == false && section != nil) else {
                    throw NativeRoomOrganizationError.invalidSection
                }
                let currentSection = current.section.map { Data($0.utf8) }
                guard currentSection == room.section.map({ Data($0.utf8) }) else {
                    throw NativeRoomOrganizationError.sectionChanged
                }
                if currentSection != section.map({ Data($0.utf8) }) {
                    try writeNativeRoomSetting("$.section", value: section, roomId: room.id, threadId: room.threadId)
                }
            }
        }
    }

    /// The Room service reserves the round while this transaction verifies
    /// the editor’s original audience and the identities of the selected bots.
    @discardableResult
    func changeNativeRoomMembers(
        _ room: Room, members: [Bot], responder: GroupResponder? = nil, bulletin: String? = nil
    ) throws -> Room {
        try editNativeRoom(room) { current in
            guard current.hasSameNativeAudience(as: room) else {
                throw NativeRoomOrganizationError.membershipChanged
            }
            let ids = members.map(\.id)
            let selectedIDs = Set(ids.map { Data($0.utf8) })
            let retained = current.memberIds.filter { selectedIDs.contains(Data($0.utf8)) }
            guard !ids.isEmpty, selectedIDs.count == ids.count,
                  ids.starts(with: retained, by: { $0.utf8.elementsEqual($1.utf8) }) else {
                throw NativeRoomOrganizationError.unavailableMember
            }
            let policy = responder ?? current.defaultResponder
            let brief = bulletin ?? current.bulletin
            guard brief.utf16.count <= 12_000, !brief.utf8.contains(0) else {
                throw NativeRoomOrganizationError.invalidBulletin
            }
            switch policy.kind {
            case "member", "agent":
                guard let lead = policy.botId,
                      ids.contains(where: { $0.utf8.elementsEqual(lead.utf8) }) else {
                    throw NativeRoomOrganizationError.invalidLead
                }
            case "everyone", "mentions":
                guard policy.botId == nil else { throw NativeRoomOrganizationError.invalidLead }
            default: throw NativeRoomOrganizationError.invalidLead
            }
            for selected in members {
                guard BotOrganize.isMessageId(selected.id),
                      let bot = try nativeBotOrganizationRecords(id: selected.id).first?.bot,
                      bot.id.utf8.elementsEqual(selected.id.utf8),
                      bot.threadId.utf8.elementsEqual(selected.threadId.utf8),
                      bot.createdAt == selected.createdAt, bot.hidden != true, !bot.isOff,
                      !MacThreadArchive.isArchived(threadId: bot.threadId, of: bot) else {
                    throw NativeRoomOrganizationError.unavailableMember
                }
            }
            if !current.memberIds.elementsEqual(ids, by: { $0.utf8.elementsEqual($1.utf8) }) {
                let encoded = String(decoding: try JSONEncoder().encode(ids), as: UTF8.self)
                try writeNativeRoomSetting("$.memberIds", value: encoded, roomId: room.id, threadId: room.threadId)
            }
            if policy.kind != current.defaultResponder.kind
                || policy.botId.map({ Data($0.utf8) }) != current.defaultResponder.botId.map({ Data($0.utf8) }) {
                try writeNativeRoomSetting("$.defaultResponder.kind", value: policy.kind, roomId: room.id, threadId: room.threadId)
                try writeNativeRoomSetting("$.defaultResponder.botId", value: policy.botId, roomId: room.id, threadId: room.threadId)
            }
            if !brief.utf8.elementsEqual(current.bulletin.utf8) {
                try writeNativeRoomSetting("$.bulletin", value: brief, roomId: room.id, threadId: room.threadId)
            }
            guard let updated = try loadNativeRoom(id: room.id),
                  updated.memberIds == ids, updated.defaultResponder == policy,
                  updated.bulletin.utf8.elementsEqual(brief.utf8) else {
                throw NativeRoomOrganizationError.membershipChanged
            }
        }
    }

    private func ownsNativeRoomThread(_ threadId: String) throws -> Bool {
        guard let db else { throw DatabaseError.openFailed("Database connection closed") }
        let sql = """
        SELECT 1 FROM threads WHERE id = ?1 AND bot_id IS NULL
          AND NOT EXISTS (SELECT 1 FROM bots WHERE thread_id = ?1);
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, (threadId as NSString).utf8String, -1, SQLITE_TRANSIENT)
        switch sqlite3_step(stmt) {
        case SQLITE_ROW: return true
        case SQLITE_DONE: return false
        default: throw DatabaseError.stepFailed(String(cString: sqlite3_errmsg(db)))
        }
    }

    private func writeNativeRoomThreadTitle(_ title: String, threadId: String) throws {
        guard let db else { throw DatabaseError.openFailed("Database connection closed") }
        let sql = "UPDATE threads SET title = ?2 WHERE id = ?1;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, (threadId as NSString).utf8String, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 2, (title as NSString).utf8String, -1, SQLITE_TRANSIENT)
        guard sqlite3_step(stmt) == SQLITE_DONE, sqlite3_changes(db) == 1 else {
            throw DatabaseError.stepFailed(String(cString: sqlite3_errmsg(db)))
        }
    }

    func setNativeRoomMessagePin(
        roomId: String, threadId: String, pinnedMessageId: String?, expectedPinnedMessageId: String?,
        authorization: NativeBotProfileAuthorization? = nil
    ) throws {
        guard BotOrganize.isMessageId(roomId), BotOrganize.isMessageId(threadId),
              let selectedId = pinnedMessageId ?? expectedPinnedMessageId,
              [pinnedMessageId, expectedPinnedMessageId].compactMap({ $0 }).allSatisfy(BotOrganize.isMessageId)
        else { throw NativeRoomMessagePinError.invalidIDs }
        try execute(sql: "BEGIN IMMEDIATE TRANSACTION;")
        let saved: Room
        do {
            guard var room = try loadNativeRoom(id: roomId), room.id.utf8.elementsEqual(roomId.utf8) else {
                throw NativeRoomMessagePinError.roomMissing
            }
            guard room.threadId.utf8.elementsEqual(threadId.utf8),
                  let thread = try loadThread(id: threadId), thread.id.utf8.elementsEqual(threadId.utf8),
                  thread.botId == nil else { throw NativeRoomMessagePinError.wrongThread }
            guard room.pinnedMessageId == expectedPinnedMessageId else { throw NativeRoomMessagePinError.pinChanged }
            guard let message = try loadMessage(id: selectedId), message.id.utf8.elementsEqual(selectedId.utf8),
                  message.threadId.utf8.elementsEqual(threadId.utf8),
                  let visibleMessage = NativeDesktopFleetSource.message(from: message), BotOrganize.canPin(visibleMessage),
                  try isOnNativeRoomMessagePath(selectedId, threadId: threadId)
            else { throw NativeRoomMessagePinError.messageMissing }
            func commit() throws {
                try Task.checkCancellation()
                try writeNativeRoomSetting("$.pinnedMessageId", value: pinnedMessageId, roomId: roomId, threadId: threadId)
                try execute(sql: "COMMIT;")
            }
            if let authorization { try authorization.perform(commit) } else { try commit() }
            room.pinnedMessageId = pinnedMessageId
            saved = room
        } catch {
            try? execute(sql: "ROLLBACK;")
            throw error
        }
        for continuation in roomSettingsObservers.values { continuation.yield(saved) }
    }

    /// Native rooms append to the last inserted row. Follow its parent chain
    /// within this room so a sibling branch stays outside the pin scope.
    private func isOnNativeRoomMessagePath(_ id: String, threadId: String) throws -> Bool {
        guard let db else { throw DatabaseError.openFailed("Database connection closed") }
        let sql = """
        WITH RECURSIVE head(id) AS (
            SELECT id FROM messages WHERE thread_id = ?1 ORDER BY rowid DESC LIMIT 1
        ), ancestors(id) AS (
            SELECT id FROM head
            UNION
            SELECT CASE WHEN json_valid(messages.metadata_json) THEN
                CASE WHEN json_type(messages.metadata_json, '$.parentId') = 'text'
                THEN json_extract(messages.metadata_json, '$.parentId') END END
            FROM ancestors JOIN messages ON messages.id = ancestors.id AND messages.thread_id = ?1
            WHERE ancestors.id <> ?2
        )
        SELECT 1 FROM ancestors WHERE id = ?2 LIMIT 1;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, (threadId as NSString).utf8String, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 2, (id as NSString).utf8String, -1, SQLITE_TRANSIENT)
        switch sqlite3_step(stmt) {
        case SQLITE_ROW: return true
        case SQLITE_DONE: return false
        default: throw DatabaseError.stepFailed(String(cString: sqlite3_errmsg(db)))
        }
    }

    private func writeNativeRoomSetting(_ path: String, value: String?, roomId: String, threadId: String) throws {
        guard let db else { throw DatabaseError.openFailed("Database connection closed") }
        let sql = """
        UPDATE native_rooms SET settings_json = CASE WHEN ?4 IS NULL
            THEN json_remove(settings_json, ?3)
            WHEN ?3 = '$.memberIds' THEN json_set(settings_json, ?3, json(?4))
            ELSE json_set(settings_json, ?3, ?4) END
        WHERE id = ?1 AND thread_id = ?2;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, (roomId as NSString).utf8String, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 2, (threadId as NSString).utf8String, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 3, (path as NSString).utf8String, -1, SQLITE_TRANSIENT)
        if let value {
            sqlite3_bind_text(stmt, 4, (value as NSString).utf8String, -1, SQLITE_TRANSIENT)
        } else {
            sqlite3_bind_null(stmt, 4)
        }
        guard sqlite3_step(stmt) == SQLITE_DONE, sqlite3_changes(db) == 1 else {
            throw DatabaseError.stepFailed(String(cString: sqlite3_errmsg(db)))
        }
    }

    /// The persisted Room, its ownerless conversation and the responder must agree in one SQLite read.
    func permitsRoomLaunch(roomId: String, threadId: String, botId: String, invocationId: String) throws -> Bool {
        guard [roomId, threadId, botId, invocationId].allSatisfy({ !$0.isEmpty && !$0.utf8.contains(0) }) else { return false }
        guard let db else { throw DatabaseError.openFailed("Database connection closed") }
        let sql = """
        WITH stored_room(thread_id, payload, is_native) AS (
            SELECT thread_id, settings_json, 1 FROM native_rooms WHERE id = ?1
            UNION ALL
            SELECT thread_id, raw_json, 0 FROM rooms
            WHERE id = ?1 AND NOT EXISTS (SELECT 1 FROM native_rooms WHERE id = ?1)
        )
        SELECT stored_room.payload, stored_room.is_native FROM stored_room
        JOIN threads ON threads.id = stored_room.thread_id AND threads.bot_id IS NULL
        WHERE stored_room.thread_id = ?2
          AND EXISTS (SELECT 1 FROM bots WHERE id = ?3)
          AND NOT EXISTS (SELECT 1 FROM bots WHERE thread_id = ?2)
          AND NOT EXISTS (SELECT 1 FROM threads WHERE id = ?4);
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, (roomId as NSString).utf8String, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 2, (threadId as NSString).utf8String, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 3, (botId as NSString).utf8String, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 4, (invocationId as NSString).utf8String, -1, SQLITE_TRANSIENT)

        switch sqlite3_step(stmt) {
        case SQLITE_ROW:
            let data = Data(String(cString: sqlite3_column_text(stmt, 0)).utf8)
            let decoder = JSONDecoder()
            if sqlite3_column_int(stmt, 1) == 1 {
                let settings = try decoder.decode(NativeRoomSettings.self, from: data)
                return settings.memberIds.contains { $0.utf8.elementsEqual(botId.utf8) }
            }
            let room = try decoder.decode(Room.self, from: data)
            return room.id.utf8.elementsEqual(roomId.utf8)
                && room.threadId.utf8.elementsEqual(threadId.utf8)
                && room.memberIds.contains { $0.utf8.elementsEqual(botId.utf8) }
        case SQLITE_DONE:
            return false
        default:
            throw DatabaseError.stepFailed(String(cString: sqlite3_errmsg(db)))
        }
    }

    /// Admit a message using the room's stored ownership.  Keep the check
    /// and the insert together even when a second SQLite connection writes.
    /// Return the committed record with its resolved parent link.
    @discardableResult
    func saveNativeRoomMessage(_ message: MessageRecord, roomId: String, requireNewID: Bool = false) throws -> MessageRecord {
        guard !message.id.isEmpty, !message.id.utf8.contains(0), message.createdAt.isFinite else {
            throw DatabaseError.executionFailed("Invalid native room message record")
        }
        try execute(sql: "BEGIN IMMEDIATE TRANSACTION;")
        do {
            var room = try loadNativeRoom(id: roomId)
            if !requireNewID && room == nil {
                room = try loadRoom(id: roomId)
            }
            guard let room else { throw DatabaseError.notFound }
            guard room.threadId.utf8.elementsEqual(message.threadId.utf8) else {
                throw DatabaseError.executionFailed("Room message targets a different thread")
            }
            var metadata: [String: Any] = [:]
            if let json = message.metadataJSON {
                guard let object = try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any] else {
                    throw DatabaseError.executionFailed("Room message metadata must be a JSON object")
                }
                metadata = object
            }
            let parentId = try nativeRoomMessageParent(message)
            metadata["parentId"] = parentId.map { $0 as Any } ?? NSNull()
            let stored = MessageRecord(
                id: message.id, threadId: message.threadId, role: message.role, kind: message.kind,
                content: message.content, createdAt: message.createdAt, model: message.model,
                activeLeafId: message.activeLeafId,
                metadataJSON: String(decoding: try JSONSerialization.data(withJSONObject: metadata), as: UTF8.self)
            )
            if requireNewID {
                guard try writeMessage(stored, insertOnly: true) else {
                    throw EngineDriverError.protocolError(
                        code: "duplicate_user_message_id", message: "The message ID is already in use"
                    )
                }
            } else {
                try insertMessage(stored)
            }
            try execute(sql: "COMMIT;")
            return stored
        } catch {
            try? execute(sql: "ROLLBACK;")
            throw error
        }
    }

    /// A repeat write keeps the original link.  A fresh message follows the
    /// last inserted row, even when clock changes tie or reorder timestamps.
    private func nativeRoomMessageParent(_ message: MessageRecord) throws -> String? {
        guard let db else { throw DatabaseError.openFailed("Database connection closed") }
        let sql = """
        SELECT CASE WHEN existing.id IS NOT NULL THEN
            CASE WHEN json_valid(existing.metadata_json)
                 THEN json_extract(existing.metadata_json, '$.parentId') END
        ELSE (
            SELECT id FROM messages WHERE thread_id = ?1 ORDER BY rowid DESC LIMIT 1
        ) END
        FROM (SELECT 1)
        LEFT JOIN messages AS existing ON existing.id = ?2 AND existing.thread_id = ?1;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, (message.threadId as NSString).utf8String, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 2, (message.id as NSString).utf8String, -1, SQLITE_TRANSIENT)
        guard sqlite3_step(stmt) == SQLITE_ROW else {
            throw DatabaseError.stepFailed(String(cString: sqlite3_errmsg(db)))
        }
        return sqlite3_column_text(stmt, 0).map { String(cString: $0) }
    }

    // MARK: - Message Operations

    public func insertMessage(_ message: MessageRecord) throws {
        guard try writeMessage(message, insertOnly: false) else {
            throw EngineDriverError.protocolError(
                code: "duplicate_user_message_id", message: "The message ID is already in use"
            )
        }
    }

    /// Claims the message ID without overwriting any existing row.
    func insertMessageIfAbsent(_ message: MessageRecord) throws -> Bool {
        guard !message.id.isEmpty, !message.id.utf8.contains(0) else {
            throw DatabaseError.executionFailed("Invalid native message ID")
        }
        try execute(sql: "BEGIN IMMEDIATE TRANSACTION;")
        do {
            let inserted = try writeMessage(message, insertOnly: true)
            try execute(sql: "COMMIT;")
            return inserted
        } catch {
            try? execute(sql: "ROLLBACK;")
            throw error
        }
    }

    enum CompanionPromptClaim: Equatable, Sendable {
        case stored
        case duplicate
        case invalidMessageId
        case conversationUnavailable
    }

    /// Room replies use the insertion-order parent chain, unlike chronological
    /// main conversations.  Check it on the same connection that saves the reply.
    func saveNativeRoomReply(
        _ request: NativeMacReplyRequest, authorization: NativeMacQueueAuthorization
    ) throws -> MessageRecord {
        let reply = request.reply
        let changed = NativeDesktopChatError.threadNotOwned(threadId: reply.threadID)
        guard let roomID = reply.roomID, let audience = reply.roomAudience else { throw changed }
        let receipt = try NativeMacReplyReceipt(request)
        try Task.checkCancellation()
        try execute(sql: "BEGIN IMMEDIATE TRANSACTION;")
        do {
            if let prior = try loadMessage(id: request.messageID) {
                guard receipt.matches(prior, request: request) else { throw changed }
                throw EngineDriverError.protocolError(code: "duplicate_user_message_id", message: "Reply already saved")
            }
            guard let room = try loadNativeRoom(id: roomID), NativeMessageReply.audience(of: room) == audience,
                  let owner = try companionConversationOwners(threadIDs: [reply.threadID])[Data(reply.threadID.utf8)],
                  owner.groupId?.utf8.elementsEqual(roomID.utf8) == true,
                  let source = try loadMessage(id: reply.sourceID),
                  source.threadId.utf8.elementsEqual(reply.threadID.utf8), source.activeLeafId == nil,
                  ["user", "assistant", "bot"].contains(source.role),
                  let visible = NativeDesktopFleetSource.message(from: source), reply.matchesSource(visible),
                  let leaf = try loadMessage(id: reply.leafID), leaf.createdAt.isFinite,
                  leaf.threadId.utf8.elementsEqual(reply.threadID.utf8), leaf.activeLeafId == nil,
                  try isOnNativeRoomMessagePath(reply.sourceID, threadId: reply.threadID)
            else { throw changed }
            // A backward clock should not put a new reply above its source in a
            // timestamp-sorted snapshot.  The actual parent still follows rowid.
            let newest = try withBoundTextStatement("""
                SELECT max(created_at), count(active_leaf_id) FROM messages WHERE thread_id = ?1;
                """, [reply.threadID]) { statement -> Double in
                guard sqlite3_step(statement) == SQLITE_ROW, sqlite3_column_int64(statement, 1) == 0 else {
                    throw changed
                }
                return sqlite3_column_double(statement, 0)
            }
            let createdAt = max(Date().timeIntervalSince1970, newest.nextUp)
            let row = MessageRecord(
                id: request.messageID, threadId: reply.threadID, role: "user", content: request.text,
                createdAt: createdAt, metadataJSON: String(decoding: try JSONEncoder().encode(receipt), as: UTF8.self)
            )
            guard createdAt.isFinite, try nativeRoomMessageParent(row)?.utf8.elementsEqual(reply.leafID.utf8) == true
            else { throw changed }
            return try authorization.whileOpen {
                try Task.checkCancellation()
                guard try writeMessage(row, insertOnly: true) else { throw changed }
                try execute(sql: "COMMIT;")
                return row
            }
        } catch {
            try? execute(sql: "ROLLBACK;")
            throw error
        }
    }

    /// Validate the quote and append the raw user message in the same write transaction.
    /// A retry can recognize its receipt after the conversation has advanced.
    func claimNativeMacReply(
        _ request: NativeMacReplyRequest, model: String?, authorization: NativeMacQueueAuthorization
    ) throws -> CompanionPromptClaim {
        guard request.reply.roomID == nil else { return .conversationUnavailable }
        let metadata = try NativeMacReplyReceipt(request)
        try Task.checkCancellation()
        try execute(sql: "BEGIN IMMEDIATE TRANSACTION;")
        do {
            if let prior = try loadMessage(id: request.messageID) {
                try execute(sql: "COMMIT;")
                return metadata.matches(prior, request: request) ? .duplicate : .invalidMessageId
            }
            let reply = request.reply
            guard let leafAt = try writableNativeMacReplyLeaf(reply),
                  let source = try loadMessage(id: reply.sourceID),
                  source.threadId.utf8.elementsEqual(reply.threadID.utf8),
                  ["user", "assistant", "bot"].contains(source.role),
                  (StoredTranscriptMessage(source).metadata["queued"] as? Bool) != true,
                  let visible = NativeDesktopFleetSource.message(from: source),
                  reply.matchesSource(visible) else {
                try execute(sql: "COMMIT;")
                return .conversationUnavailable
            }
            let record = MessageRecord(
                id: request.messageID, threadId: reply.threadID, role: "user", content: request.text,
                createdAt: max(Date().timeIntervalSince1970, leafAt.nextUp), model: model,
                metadataJSON: String(decoding: try JSONEncoder().encode(metadata), as: UTF8.self)
            )
            return try authorization.whileOpen {
                try Task.checkCancellation()
                let inserted = try writeMessage(record, insertOnly: true)
                try execute(sql: "COMMIT;")
                return inserted ? .stored : .invalidMessageId
            }
        } catch {
            try? execute(sql: "ROLLBACK;")
            throw error
        }
    }

    func hasStoredNativeMacReply(_ request: NativeMacReplyRequest) throws -> Bool {
        guard let prior = try loadMessage(id: request.messageID) else { return false }
        return try NativeMacReplyReceipt(request).matches(prior, request: request)
    }

    private struct NativeMacReplyReceipt: Codable {
        let replyToId: String
        let clientNonce: String
        let nativeMacReplyReceipt: Data
        let parentId: String?

        init(_ request: NativeMacReplyRequest) throws {
            let reply = request.reply
            replyToId = reply.sourceID
            parentId = reply.roomID == nil ? nil : reply.leafID
            clientNonce = request.requestID
            // Encode byte arrays so canonically equivalent Unicode spellings remain distinct.
            var fields = [
                Data(reply.botID.utf8), Data(reply.threadID.utf8), Data(reply.sourceID.utf8), Data(reply.leafID.utf8),
                Data(reply.role.rawValue.utf8), Data(String(reply.timestamp.bitPattern).utf8), reply.sourceBytes,
                Data(request.requestID.utf8), Data(request.text.utf8)
            ]
            if let audience = reply.roomAudience {
                let sender = reply.sourceSender
                fields += [Data("native-room-v1".utf8), Data((reply.sourceParent ?? "").utf8),
                           Data((sender?.botId ?? "").utf8), Data((sender?.name ?? "").utf8),
                           Data((sender?.color ?? "").utf8)] + audience
            }
            let encoder = JSONEncoder()
            encoder.outputFormatting = .withoutEscapingSlashes
            nativeMacReplyReceipt = Data(SHA256.hash(data: try encoder.encode(fields)))
        }

        func matches(_ record: MessageRecord, request: NativeMacReplyRequest) -> Bool {
            guard record.id.utf8.elementsEqual(request.messageID.utf8),
                  record.threadId.utf8.elementsEqual(request.reply.threadID.utf8),
                  record.role == "user", record.kind == "text", record.activeLeafId == nil,
                  record.content.utf8.elementsEqual(request.text.utf8),
                  let json = record.metadataJSON,
                  let stored = try? JSONDecoder().decode(Self.self, from: Data(json.utf8)) else { return false }
            return stored.parentId.map { Data($0.utf8) } == parentId.map { Data($0.utf8) }
                && stored.replyToId.utf8.elementsEqual(replyToId.utf8)
                && stored.clientNonce.utf8.elementsEqual(clientNonce.utf8)
                && stored.nativeMacReplyReceipt == nativeMacReplyReceipt
        }
    }

    private func writableNativeMacReplyLeaf(_ reply: NativeMessageReply) throws -> Double? {
        guard let record = try loadBot(id: reply.botID),
              let bot = try? JSONDecoder().decode(Bot.self, from: Data(record.rawJSON.utf8)),
              bot.id.utf8.elementsEqual(reply.botID.utf8), bot.threadId.utf8.elementsEqual(reply.threadID.utf8),
              NativeDesktopFleetSource.ownsBotMessagePinScope(bot, record: record, thread: try loadThread(id: reply.threadID)),
              !bot.isOff, bot.busy != true, bot.inflightThreadId == nil,
              bot.activeLeafId == nil, bot.supportsScopedReplies != true,
              try !hasUnfinishedNativeMacSends(botId: reply.botID),
              try !hasBlockingDesktopThreadWait(botId: reply.botID) else { return nil }
        do {
            try requireWritableDesktopThread(botId: reply.botID, threadId: reply.threadID)
        } catch is NativeDesktopChatError {
            return nil
        }

        guard let db else { throw DatabaseError.openFailed("Database connection closed") }
        // Use the transcript's chronology and the partial branch index. Only
        // the latest row and the selected quote need to come back from SQLite.
        let sql = """
        SELECT id, created_at FROM messages
        WHERE thread_id = ?1 AND NOT EXISTS (
            SELECT 1 FROM messages WHERE thread_id = ?1 AND \(Self.nativeBotBranchEvidence)
        )
        ORDER BY created_at DESC, id DESC LIMIT 1;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, (reply.threadID as NSString).utf8String, -1, SQLITE_TRANSIENT)
        switch sqlite3_step(stmt) {
        case SQLITE_ROW:
            guard let bytes = sqlite3_column_text(stmt, 0) else { return nil }
            let id = UnsafeBufferPointer(start: bytes, count: Int(sqlite3_column_bytes(stmt, 0)))
            let at = sqlite3_column_double(stmt, 1)
            return id.elementsEqual(reply.leafID.utf8) && (at * 1000).isFinite ? at : nil
        case SQLITE_DONE:
            return nil
        default:
            throw DatabaseError.stepFailed(String(cString: sqlite3_errmsg(db)))
        }
    }

    /// Recheck the paired conversation and claim the prompt in one transaction.
    /// A deleted conversation cannot be recreated by an in-flight send.
    func claimCompanionPrompt(
        _ message: MessageRecord, botId: String, roomId: String?,
        nativeMacQueueAuthorization: NativeMacQueueAuthorization? = nil,
        beforePairedFileSync: (@Sendable () async -> Void)? = nil
    ) async throws -> CompanionPromptClaim {
        guard !message.id.isEmpty, !message.id.utf8.contains(0),
              !message.id.hasPrefix(NativeMacReplyRequest.messageIDPrefix) else { return .invalidMessageId }
        let fromNativeMacQueue = nativeMacQueueAuthorization != nil
        if !fromNativeMacQueue, message.id.hasPrefix(NativeMacQueuedSend.messageIDPrefix) { return .invalidMessageId }
        guard !message.threadId.isEmpty, !message.threadId.utf8.contains(0),
              !botId.isEmpty, !botId.utf8.contains(0),
              roomId.map({ !$0.isEmpty && !$0.utf8.contains(0) }) ?? true else { return .conversationUnavailable }
        try Task.checkCancellation()
        let pairedOwner = NativePairedPromptOwner.current
        let prepared: NativePairedFileCommit.Prepared?
        if let plan = pairedOwner?.pairedFile {
            guard !fromNativeMacQueue, roomId == nil, plan.botID.utf8.elementsEqual(botId.utf8),
                  try pairedOwner?.metadataForInsert(message) != nil,
                  try canClaimCompanionPrompt(threadId: message.threadId, botId: botId, roomId: roomId)
            else { return .conversationUnavailable }
            do {
                prepared = try await plan.prepare(beforeSync: beforePairedFileSync)
            } catch NativeCompanionChat.Failure.unavailable {
                return .conversationUnavailable
            }
        } else {
            prepared = nil
        }
        var keepPreparedFile = false
        defer { prepared?.finish(keepingFile: keepPreparedFile) }

        // File preparation can suspend.  Start a fresh claim with no further
        // suspension and recheck all mutable conversation and pairing state.
        try Task.checkCancellation()
        try execute(sql: "BEGIN IMMEDIATE TRANSACTION;")
        do {
            guard try canClaimCompanionPrompt(threadId: message.threadId, botId: botId, roomId: roomId) else {
                try execute(sql: "COMMIT;")
                return .conversationUnavailable
            }
            if fromNativeMacQueue {
                try requireWritableDesktopThread(botId: botId, threadId: message.threadId)
                guard roomId == nil, message.role == "user", message.kind == "text",
                      let queued = try loadNativeMacQueue(id: message.id), queued.entry.state == .claimed,
                      queued.entry.botId.utf8.elementsEqual(botId.utf8),
                      queued.entry.threadId.utf8.elementsEqual(message.threadId.utf8),
                      queued.prompt.utf8.elementsEqual(message.content.utf8) else {
                    throw NativeMacQueueError.conflict
                }
            }
            // The desktop tools may have suspended since admission. Check the
            // original primary conversation and device before publishing a file.
            if let plan = pairedOwner?.pairedFile {
                guard prepared != nil, plan.authorization.isAuthorized,
                      plan.listener.isAuthorized, plan.admission.isAuthorized,
                      let record = try loadBot(id: botId),
                      let bot = try? JSONDecoder().decode(Bot.self, from: Data(record.rawJSON.utf8)),
                      bot.id.utf8.elementsEqual(botId.utf8), bot.threadId.utf8.elementsEqual(message.threadId.utf8),
                      record.threadId?.utf8.elementsEqual(message.threadId.utf8) != false,
                      !bot.isOff, bot.busy != true, bot.inflightThreadId == nil, bot.activeLeafId == nil,
                      try !hasUnfinishedNativeMacSends(botId: botId),
                      try !hasBlockingDesktopThreadWait(botId: botId)
                else { throw NativeCompanionChat.Failure.unavailable }
                try requireWritableDesktopThread(botId: botId, threadId: message.threadId)
            }
            func commitPrompt() throws -> CompanionPromptClaim {
                try Task.checkCancellation()
                let claim: CompanionPromptClaim = try writeMessage(message, insertOnly: true) ? .stored : .duplicate
                if fromNativeMacQueue, case .stored = claim {
                    let changed = try changeNativeMacQueue("""
                        UPDATE native_mac_send_queue
                        SET state = 'committed', draft = '', prompt = '', failure = NULL
                        WHERE id = ? AND state = 'claimed';
                        """, [message.id])
                    guard changed == 1 else { throw NativeMacQueueError.conflict }
                }
                if case .stored = claim, let prepared {
                    try prepared.commit { try execute(sql: "COMMIT;") }
                    keepPreparedFile = true
                } else {
                    try execute(sql: "COMMIT;")
                }
                return claim
            }
            if let nativeMacQueueAuthorization { return try nativeMacQueueAuthorization.whileOpen(commitPrompt) }
            return try commitPrompt()
        } catch NativeCompanionChat.Failure.unavailable {
            try execute(sql: "ROLLBACK;")
            return .conversationUnavailable
        } catch is NativeDesktopChatError where NativePairedPromptOwner.current?.pairedFile != nil {
            try execute(sql: "ROLLBACK;")
            return .conversationUnavailable
        } catch {
            try? execute(sql: "ROLLBACK;")
            throw error
        }
    }

    private struct PromptVisibility: Decodable { let hidden: Bool? }

    private func canClaimCompanionPrompt(threadId: String, botId: String, roomId: String?) throws -> Bool {
        guard let thread = try loadThread(id: threadId),
              thread.id.utf8.elementsEqual(threadId.utf8),
              let record = try loadBot(id: botId), record.id.utf8.elementsEqual(botId.utf8),
              let flags = try? JSONDecoder().decode(PromptVisibility.self, from: Data(record.rawJSON.utf8)),
              flags.hidden != true else { return false }
        if let roomId {
            guard thread.botId == nil,
                  let room = try loadRoom(id: roomId),
                  room.id.utf8.elementsEqual(roomId.utf8),
                  room.threadId.utf8.elementsEqual(threadId.utf8) else { return false }
            return room.memberIds.contains { $0.utf8.elementsEqual(botId.utf8) }
        }
        return thread.botId?.utf8.elementsEqual(botId.utf8) == true
    }

    private func writeMessage(_ message: MessageRecord, insertOnly: Bool) throws -> Bool {
        guard let db = db else { throw DatabaseError.openFailed("Database connection closed") }
        let pairedMetadata = try NativePairedPromptOwner.current?.metadataForInsert(message)
        let onlyInsert = insertOnly || pairedMetadata != nil
        let conflictClause = onlyInsert ? "ON CONFLICT(id) DO NOTHING;" : """
        ON CONFLICT(id) DO UPDATE SET
            thread_id = excluded.thread_id,
            role = excluded.role,
            kind = excluded.kind,
            content = excluded.content,
            created_at = excluded.created_at,
            model = excluded.model,
            active_leaf_id = excluded.active_leaf_id,
            metadata_json = excluded.metadata_json
        WHERE messages.thread_id = excluded.thread_id;
        """
        let sql = """
        INSERT INTO messages (id, thread_id, role, kind, content, created_at, model, active_leaf_id, metadata_json)
        VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9)
        \(conflictClause)
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }

        sqlite3_bind_text(stmt, 1, (message.id as NSString).utf8String, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 2, (message.threadId as NSString).utf8String, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 3, (message.role as NSString).utf8String, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 4, (message.kind as NSString).utf8String, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 5, (message.content as NSString).utf8String, -1, SQLITE_TRANSIENT)
        sqlite3_bind_double(stmt, 6, message.createdAt)

        if let model = message.model {
            sqlite3_bind_text(stmt, 7, (model as NSString).utf8String, -1, SQLITE_TRANSIENT)
        } else {
            sqlite3_bind_null(stmt, 7)
        }

        if let leaf = message.activeLeafId {
            sqlite3_bind_text(stmt, 8, (leaf as NSString).utf8String, -1, SQLITE_TRANSIENT)
        } else {
            sqlite3_bind_null(stmt, 8)
        }

        if let metadata = pairedMetadata ?? message.metadataJSON {
            sqlite3_bind_text(stmt, 9, (metadata as NSString).utf8String, -1, SQLITE_TRANSIENT)
        } else {
            sqlite3_bind_null(stmt, 9)
        }

        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw DatabaseError.stepFailed(String(cString: sqlite3_errmsg(db)))
        }
        // The update above only fires for a row that already belongs to this
        // thread, so a write that changed nothing means the message id is
        // owned by another thread.  That is refused rather than allowed to
        // move the message out of the thread that has it.
        if sqlite3_changes(db) == 0 {
            if onlyInsert { return false }
            try throwIfOwnedByAnotherThread(message)
        }

        // Update thread updated_at timestamp inside the same logical write
        let updateThreadSql = "UPDATE threads SET updated_at = ?1 WHERE id = ?2;"
        var updateStmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, updateThreadSql, -1, &updateStmt, nil) == SQLITE_OK else {
            throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(updateStmt) }
        sqlite3_bind_double(updateStmt, 1, message.createdAt)
        sqlite3_bind_text(updateStmt, 2, (message.threadId as NSString).utf8String, -1, SQLITE_TRANSIENT)
        guard sqlite3_step(updateStmt) == SQLITE_DONE else {
            throw DatabaseError.stepFailed(String(cString: sqlite3_errmsg(db)))
        }
        return true
    }

    func loadMessage(id: String) throws -> MessageRecord? {
        guard !id.isEmpty, !id.utf8.contains(0) else { return nil }
        guard let db else { throw DatabaseError.openFailed("Database connection closed") }
        let sql = """
        SELECT id, thread_id, role, kind, content, created_at, model, active_leaf_id, metadata_json
        FROM messages WHERE id = ?1;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }

        sqlite3_bind_text(stmt, 1, (id as NSString).utf8String, -1, SQLITE_TRANSIENT)
        switch sqlite3_step(stmt) {
        case SQLITE_ROW: return messageRecord(from: stmt)
        case SQLITE_DONE: return nil
        default: throw DatabaseError.stepFailed(String(cString: sqlite3_errmsg(db)))
        }
    }

    /// Resolve the imported branch from the store before the editor opens.
    /// A native chronological page need not include its selected leaf.
    func checkNativeRecordingEdit(_ edit: MacRecordingEdit, legacyImport: NativeLegacyStoreImport) throws {
        try Task.checkCancellation()
        try execute(sql: "BEGIN DEFERRED TRANSACTION;")
        defer { try? execute(sql: "ROLLBACK;") }
        _ = try verifiedRecording(edit, legacyImport: legacyImport)
    }

    private func verifiedRecording(
        _ edit: MacRecordingEdit, legacyImport: NativeLegacyStoreImport?
    ) throws -> StoredTranscriptMessage {
        let changed = NativeRecordingReviewError.changed
        let target = edit.reference.target
        let id = edit.reference.messageID
        guard target.address.host == .nativeThisMac, edit.origin == nil else { throw changed }
        guard legacyImport?.canRetainRecordingEdits != false else {
            throw NativeRecordingReviewError.importPending
        }
        guard try ownsRecording(edit.reference),
              let record = try loadMessage(id: id), record.id.utf8.elementsEqual(id.utf8),
              record.threadId.utf8.elementsEqual(target.threadId.utf8),
              record.role == "user", record.kind == "text",
              let current = NativeDesktopFleetSource.message(from: record),
              edit.matches(target: target, message: current) else { throw changed }
        // Display tolerates old malformed fields. Editing must never
        // mistake an unreadable review for a missing one.
        let payload = StoredTranscriptMessage(record)
        guard let raw = payload.isLegacyEnvelope ? record.content : record.metadataJSON,
              let fields = try? JSONDecoder().decode(RecordingFields.self, from: Data(raw.utf8)),
              fields.hidden != true, fields.queued != true, fields.queueId != id,
              MacRecordingEdit.sameReview(fields.recordingReview, edit.expectedReview) else { throw changed }
        return payload
    }

    /// Save a correction on the same recorded turn the person reviewed.
    /// Import, branch selection and owner metadata can all change on a
    /// second connection while an editor is open.
    func saveNativeRecordingReview(
        _ edit: MacRecordingEdit, correction: String, comment: String,
        legacyImport: NativeLegacyStoreImport? = nil
    ) throws -> RecordingReview {
        let changed = NativeRecordingReviewError.changed
        let target = edit.reference.target
        let id = edit.reference.messageID
        guard target.address.host == .nativeThisMac, edit.origin == nil,
              edit.canSave(correction: correction, comment: comment) else { throw changed }
        try Task.checkCancellation()
        try execute(sql: "BEGIN IMMEDIATE TRANSACTION;")
        do {
            let payload = try verifiedRecording(edit, legacyImport: legacyImport)
            let stamp = max((Date().timeIntervalSince1970 * 1000).rounded(.down), (edit.expectedReview?.updatedAt ?? 0) + 1)
            let saved = RecordingReview(correction: correction, comment: comment, updatedAt: stamp)
            guard edit.accepts(saved) else { throw changed }
            let encoded = String(decoding: try JSONEncoder().encode(saved), as: UTF8.self)
            let column = payload.isLegacyEnvelope ? "content" : "metadata_json"
            // Patch only the review, retaining unknown fields. Bind the
            // encoded JSON as one value, including any escaped control bytes.
            let sql = """
                UPDATE messages
                SET \(column) = json_set(\(column), '$.recordingReview',
                    json_patch(CASE WHEN json_type(\(column), '$.recordingReview') = 'object'
                                    THEN \(column) -> '$.recordingReview' ELSE '{}' END, json(?3)))
                WHERE id = ?1 AND thread_id = ?2 AND json_valid(\(column))
                  AND NOT EXISTS (
                      SELECT 1 FROM json_tree(\(column))
                      WHERE typeof(key) = 'text' GROUP BY parent, key HAVING COUNT(*) > 1
                  );
                """
            try Task.checkCancellation()
            try withBoundTextStatement(sql, [id, target.threadId, encoded]) { statement in
                guard let db, sqlite3_step(statement) == SQLITE_DONE, sqlite3_changes(db) == 1 else { throw changed }
            }
            guard let updated = try loadMessage(id: id), let message = NativeDesktopFleetSource.message(from: updated),
                  edit.matchesRecording(message), MacRecordingEdit.sameReview(message.recordingReview, saved)
            else { throw changed }
            try Task.checkCancellation()
            try execute(sql: "COMMIT;")
            return saved
        } catch {
            try? execute(sql: "ROLLBACK;")
            throw error
        }
    }

    private struct RecordingFields: Decodable {
        let recording: IncomingRecording
        let recordingReview: RecordingReview?
        let hidden: Bool?
        let queued: Bool?
        let queueId: String?
    }

    private func ownsRecording(_ reference: MacSavedRecording) throws -> Bool {
        let threadID = reference.target.threadId
        guard let owner = try companionConversationOwners(threadIDs: [threadID])[Data(threadID.utf8)],
              let thread = try loadThread(id: threadID), thread.id.utf8.elementsEqual(threadID.utf8)
        else { return false }
        let tasks: [BotTask]
        var declaredLeaf: String?
        switch reference.target.destination {
        case .bot(let id):
            guard MacSavedRecording.isRouteID(id), owner.botId?.utf8.elementsEqual(id.utf8) == true,
                  let record = try loadBot(id: id),
                  let bot = try? JSONDecoder().decode(Bot.self, from: Data(record.rawJSON.utf8)) else { return false }
            try requireWritableDesktopThread(botId: id, threadId: threadID)
            tasks = (bot.tasks ?? []).filter { $0.threadId.utf8.elementsEqual(threadID.utf8) }
            if bot.threadId.utf8.elementsEqual(threadID.utf8) { declaredLeaf = bot.activeLeafId }
        case .room(let id):
            guard MacSavedRecording.isRouteID(id), owner.groupId?.utf8.elementsEqual(id.utf8) == true,
                  let room = try loadNativeRoom(id: id) ?? loadLegacyRoom(id: id),
                  room.threadId.utf8.elementsEqual(threadID.utf8) else { return false }
            tasks = (room.tasks ?? []).filter { $0.threadId.utf8.elementsEqual(threadID.utf8) }
        }
        guard tasks.count <= 1, tasks.first?.archivedAt == nil else { return false }
        return try recordingIsOnActivePath(reference, declaredLeaf: declaredLeaf)
    }

    private func recordingIsOnActivePath(_ reference: MacSavedRecording, declaredLeaf: String?) throws -> Bool {
        let changed = NativeRecordingReviewError.changed
        let threadID = reference.target.threadId
        let storedLeaf = try withBoundTextStatement("""
            SELECT DISTINCT active_leaf_id FROM messages
            WHERE thread_id = ?1 AND active_leaf_id IS NOT NULL LIMIT 2;
            """, [threadID]) { statement -> String? in
            let status = sqlite3_step(statement)
            if status == SQLITE_DONE { return nil }
            guard status == SQLITE_ROW, let bytes = sqlite3_column_text(statement, 0) else { throw changed }
            let id = String(cString: bytes)
            guard id.utf8.count == Int(sqlite3_column_bytes(statement, 0)),
                  sqlite3_step(statement) == SQLITE_DONE else { throw changed }
            return id
        }
        if let storedLeaf, let declaredLeaf, !storedLeaf.utf8.elementsEqual(declaredLeaf.utf8) { return false }
        guard let leaf = storedLeaf ?? declaredLeaf else {
            // A linked history without a chosen leaf is ambiguous.
            return try nativeBotMessageBranch(threadId: threadID) == nil
        }
        var seen = Set<Data>()
        var next: String? = leaf
        var found = false
        while let id = next {
            try Task.checkCancellation()
            guard !id.isEmpty, !id.utf8.contains(0), seen.insert(Data(id.utf8)).inserted,
                  let row = try loadMessage(id: id), row.id.utf8.elementsEqual(id.utf8),
                  row.threadId.utf8.elementsEqual(threadID.utf8) else { return false }
            if id.utf8.elementsEqual(reference.messageID.utf8) { found = true }
            if let raw = row.metadataJSON, StoredTranscriptMessage.object(raw) == nil { return false }
            let parent = StoredTranscriptMessage(row).metadata["parentId"]
            guard parent == nil || parent is NSNull || parent is String else { return false }
            next = parent as? String
        }
        return found
    }

    /// Change just the local user's emoji on an existing, exactly owned row.
    /// Keep ownership, row verification and the patch under the SQLite write
    /// lock so a second connection cannot move or replace the target between them.
    func setNativeDesktopReaction(_ request: NativeDesktopReactionRequest) throws -> Message {
        try Task.checkCancellation()
        try execute(sql: "BEGIN IMMEDIATE TRANSACTION;")
        do {
            guard try ownsDesktopReactionThread(request),
                  let record = try loadMessage(id: request.message.id),
                  record.id.utf8.elementsEqual(request.message.id.utf8),
                  record.threadId.utf8.elementsEqual(request.threadId.utf8),
                  let current = NativeDesktopFleetSource.message(from: record) else {
                throw NativeDesktopReactionError.unavailable
            }
            guard request.matches(current) else { throw NativeDesktopReactionError.changed }

            let payload = StoredTranscriptMessage(record)
            let raw = payload.isLegacyEnvelope ? record.content : record.metadataJSON
            if let raw, StoredTranscriptMessage.object(raw) == nil {
                throw NativeDesktopReactionError.invalidMetadata
            }
            let entries: [[String: Any]]
            if let reactions = payload.metadata["reactions"], !(reactions is NSNull) {
                guard let decoded = reactions as? [[String: Any]], decoded.allSatisfy({
                    $0["emoji"] is String && $0["by"] is String
                }) else { throw NativeDesktopReactionError.invalidMetadata }
                entries = decoded
            } else {
                entries = []
            }
            let matching = entries.indices.filter { index in
                entries[index]["by"] as? String == "user"
                    && (entries[index]["emoji"] as? String)?.utf8.elementsEqual(request.emoji.utf8) == true
            }
            var result = current
            if matching.count != (request.isPresent ? 1 : 0) {
                try Task.checkCancellation()
                try patchNativeReactionJSON(request, legacyEnvelope: payload.isLegacyEnvelope, retainedIndex: request.isPresent ? matching.first : nil)
                guard let updated = try loadMessage(id: record.id),
                      let decoded = NativeDesktopFleetSource.message(from: updated), request.matches(decoded),
                      request.confirmsDesiredReaction(decoded) else {
                    throw NativeDesktopReactionError.invalidMetadata
                }
                result = decoded
            }
            try execute(sql: "COMMIT;")
            return result
        } catch {
            try? execute(sql: "ROLLBACK;")
            throw error
        }
    }

    private func ownsDesktopReactionThread(_ request: NativeDesktopReactionRequest) throws -> Bool {
        guard let thread = try loadThread(id: request.threadId),
              thread.id.utf8.elementsEqual(request.threadId.utf8) else { return false }
        switch request.owner {
        case .bot(let id):
            guard thread.botId?.utf8.elementsEqual(id.utf8) == true,
                  let record = try loadBot(id: id),
                  let bot = try? JSONDecoder().decode(Bot.self, from: Data(record.rawJSON.utf8)) else { return false }
            return bot.id.utf8.elementsEqual(id.utf8)
                && record.threadId?.utf8.elementsEqual(bot.threadId.utf8) != false
        case .room(let id):
            guard thread.botId == nil else { return false }
            if let native = try loadNativeRoom(id: id) {
                return native.id.utf8.elementsEqual(id.utf8) && native.threadId.utf8.elementsEqual(thread.id.utf8)
            }
            guard let legacy = try loadLegacyRoom(id: id), legacy.threadId.utf8.elementsEqual(thread.id.utf8) else { return false }
            // Legacy imports did not enforce a unique room per thread.
            return try loadRooms().filter { $0.threadId.utf8.elementsEqual(thread.id.utf8) }.count == 1
        }
    }

    private func patchNativeReactionJSON(
        _ request: NativeDesktopReactionRequest, legacyEnvelope: Bool, retainedIndex: Int?
    ) throws {
        guard let db else { throw DatabaseError.openFailed("Database connection closed") }
        // A legacy envelope lives in content and must stay there.  Writing
        // metadata_json on that row would make the envelope appear as message text.
        let column = legacyEnvelope ? "content" : "metadata_json"
        let original = "COALESCE(\(column), '{}')"
        let expression: String
        if request.isPresent && retainedIndex == nil {
            expression = """
                CASE WHEN json_type(\(original), '$.reactions') = 'array'
                     THEN json_insert(\(original), '$.reactions[#]', json_object('by', 'user', 'emoji', ?3))
                     ELSE json_set(\(original), '$.reactions', json_array(json_object('by', 'user', 'emoji', ?3))) END
                """
        } else {
            expression = """
                json_set(\(original), '$.reactions', json((
                    SELECT json_group_array(json(value)) FROM (
                        SELECT entry.value AS value FROM json_each(\(original), '$.reactions') AS entry
                        WHERE entry.key = ?4 OR NOT (json_extract(entry.value, '$.by') = 'user'
                                                 AND json_extract(entry.value, '$.emoji') = ?3)
                        ORDER BY entry.key
                    )
                )))
                """
        }
        let sql = "UPDATE messages SET \(column) = \(expression) WHERE id = ?1 AND thread_id = ?2;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, (request.message.id as NSString).utf8String, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 2, (request.threadId as NSString).utf8String, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 3, (request.emoji as NSString).utf8String, -1, SQLITE_TRANSIENT)
        if !request.isPresent || retainedIndex != nil { sqlite3_bind_int64(stmt, 4, Int64(retainedIndex ?? -1)) }
        guard sqlite3_step(stmt) == SQLITE_DONE, sqlite3_changes(db) == 1 else {
            throw DatabaseError.stepFailed(String(cString: sqlite3_errmsg(db)))
        }
    }

    /// Every message of a thread, oldest first (BF-2730).
    ///
    /// The export needs the whole conversation, not a page of it, and the
    /// pages it walks are keyed on the row's own order in the table rather
    /// than on its timestamp:  two messages written in the same millisecond
    /// share a timestamp, and a page that ends between them would skip one.
    /// `loadMessages(forThread:limit:before:)` pages on the timestamp, so it
    /// cannot be used for this.
    public func loadAllMessages(
        forThread threadId: String, pageSize: Int = 500, maximumRecords: Int? = nil, maximumBytes: Int? = nil
    ) throws -> [MessageRecord] {
        guard let db = db else { throw DatabaseError.openFailed("Database connection closed") }
        let pageLimit = min(max(pageSize, 1), Int(Int32.max) - 1)
        let recordLimit = max(0, maximumRecords ?? Int.max)
        var remainingBytes = max(0, maximumBytes ?? Int.max)
        var messages: [MessageRecord] = []
        var lastRowId: Int64 = 0
        while messages.count < recordLimit {
            try Task.checkCancellation()
            let size = min(pageLimit, recordLimit - messages.count)
            let sql = "SELECT rowid, id, thread_id, role, kind, content, created_at, model, active_leaf_id, metadata_json FROM messages WHERE thread_id = ?1 AND rowid > ?2 ORDER BY rowid ASC LIMIT ?3;"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
                throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
            }
            defer { sqlite3_finalize(stmt) }

            sqlite3_bind_text(stmt, 1, (threadId as NSString).utf8String, -1, SQLITE_TRANSIENT)
            sqlite3_bind_int64(stmt, 2, lastRowId)
            sqlite3_bind_int(stmt, 3, Int32(size))

            var page: [MessageRecord] = []
            while true {
                let step = sqlite3_step(stmt)
                if step == SQLITE_ROW {
                    lastRowId = sqlite3_column_int64(stmt, 0)
                    if maximumBytes != nil {
                        // Reject oversized text before copying a row into Swift.
                        // A NUL must never turn a longer identifier into a different parent.
                        for column: Int32 in [1, 2, 3, 4, 5, 7, 8, 9] {
                            guard sqlite3_column_type(stmt, column) != SQLITE_NULL else { continue }
                            guard let text = sqlite3_column_text(stmt, column) else {
                                throw NativeConversationTranscriptExport.ExportError.incomplete
                            }
                            let length = Int(sqlite3_column_bytes(stmt, column))
                            guard length <= remainingBytes else { throw NativeConversationTranscriptExport.ExportError.tooLarge }
                            remainingBytes -= length
                            guard !UnsafeBufferPointer(start: text, count: length).contains(0) else {
                                throw NativeConversationTranscriptExport.ExportError.incomplete
                            }
                        }
                    }
                    page.append(messageRecord(from: stmt, offset: 1))
                } else if step == SQLITE_DONE {
                    break
                } else {
                    throw DatabaseError.stepFailed(String(cString: sqlite3_errmsg(db)))
                }
            }
            messages.append(contentsOf: page)
            if page.count < size { break }
        }
        return messages
    }

    public func loadMessages(forThread threadId: String, limit: Int = 100, before: Double? = nil) throws -> [MessageRecord] {
        guard let db = db else { throw DatabaseError.openFailed("Database connection closed") }
        let sql = before == nil
            ? "SELECT id, thread_id, role, kind, content, created_at, model, active_leaf_id, metadata_json FROM messages WHERE thread_id = ?1 ORDER BY created_at ASC LIMIT ?2;"
            : "SELECT id, thread_id, role, kind, content, created_at, model, active_leaf_id, metadata_json FROM messages WHERE thread_id = ?1 AND created_at < ?3 ORDER BY created_at ASC LIMIT ?2;"

        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }

        sqlite3_bind_text(stmt, 1, (threadId as NSString).utf8String, -1, SQLITE_TRANSIENT)
        sqlite3_bind_int(stmt, 2, Int32(limit))
        if let before = before {
            sqlite3_bind_double(stmt, 3, before)
        }

        return try readMessageRows(stmt)
    }

    /// The newest `limit` messages of a thread, oldest first, and whether older
    /// ones exist (`BF-2705`).  `loadMessages(forThread:limit:)` pages from the
    /// start of a thread, so on a long thread it returns the oldest page and
    /// drops the latest messages; a window opens on the end of a conversation.
    public func loadRecentMessages(forThread threadId: String, limit: Int = 100) throws -> (messages: [MessageRecord], hasMore: Bool) {
        try loadMessagePage(forThread: threadId, limit: limit, before: nil)
    }

    /// The newest `limit` messages for each of several threads, read with a
    /// single window-function query instead of one page query per thread.
    /// Threads with no stored messages map to an empty page.
    func loadRecentMessages(
        forThreads threadIds: [String], limit: Int = 100
    ) throws -> [String: (messages: [MessageRecord], hasMore: Bool)] {
        guard let db else { throw DatabaseError.openFailed("Database connection closed") }
        let ids = threadIds.filter { !$0.utf8.contains(0) }
        guard !ids.isEmpty else { return [:] }
        let pageSize = min(max(limit, 0), Int(Int32.max) - 1)
        let placeholders = ids.map { _ in "?" }.joined(separator: ",")
        let sql = """
        SELECT id, thread_id, role, kind, content, created_at, model, active_leaf_id, metadata_json
        FROM (
            SELECT id, thread_id, role, kind, content, created_at, model, active_leaf_id, metadata_json,
                   ROW_NUMBER() OVER (PARTITION BY thread_id ORDER BY created_at DESC, id DESC) AS rn
            FROM messages
            WHERE thread_id IN (\(placeholders))
        )
        WHERE rn <= ?
        ORDER BY thread_id, created_at DESC, id DESC;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }
        for (index, id) in ids.enumerated() {
            sqlite3_bind_text(stmt, Int32(index + 1), (id as NSString).utf8String, -1, SQLITE_TRANSIENT)
        }
        // One row past the page per thread says whether older messages exist.
        sqlite3_bind_int(stmt, Int32(ids.count + 1), Int32(pageSize + 1))
        let rows = try readMessageRows(stmt)
        var pages: [String: (messages: [MessageRecord], hasMore: Bool)] = [:]
        for id in ids { pages[id] = ([], false) }
        var grouped: [String: [MessageRecord]] = [:]
        for row in rows { grouped[row.threadId, default: []].append(row) }
        for (id, newestFirst) in grouped {
            let hasMore = newestFirst.count > pageSize
            let kept = hasMore ? Array(newestFirst.dropLast()) : newestFirst
            pages[id] = (Array(kept.reversed()), hasMore)
        }
        return pages
    }

    /// The `limit` messages immediately before a cursor in this thread.
    /// A missing or foreign cursor returns an empty page.
    func loadOlderMessages(forThread threadId: String, before messageId: String, limit: Int = 100) throws -> (messages: [MessageRecord], hasMore: Bool) {
        guard !threadId.utf8.contains(0), !messageId.utf8.contains(0) else { return ([], false) }
        return try loadMessagePage(forThread: threadId, limit: limit, before: messageId)
    }

    /// An oldest-first page centred on a message in this thread.  At either
    /// edge, fill spare room from the other side.  The anchor, neighbours and
    /// older-page flag are read from the same SQLite snapshot.
    func loadMessages(
        forThread threadId: String,
        around messageId: String,
        limit: Int,
        maximumLimit: Int = 100
    ) throws -> (messages: [MessageRecord], hasMore: Bool) {
        guard !threadId.utf8.contains(0), !messageId.utf8.contains(0) else { return ([], false) }
        guard let db else { throw DatabaseError.openFailed("Database connection closed") }
        let pageSize = min(max(limit, 1), maximumLimit)
        let sql = """
        WITH anchor AS (
            SELECT id, created_at FROM messages WHERE thread_id = ?1 AND id = ?2
        ), older AS (
            SELECT id, created_at FROM messages
            WHERE thread_id = ?1 AND (created_at, id) < (SELECT created_at, id FROM anchor)
            ORDER BY created_at DESC, id DESC LIMIT ?3
        ), newer AS (
            SELECT id, created_at FROM messages
            WHERE thread_id = ?1 AND (created_at, id) > (SELECT created_at, id FROM anchor)
            ORDER BY created_at, id LIMIT (?3 - 1)
        ), bounds AS (
            SELECT count(*) AS availableOlder,
                   min(count(*), max((?3 - 1) / 2, ?3 - 1 - (SELECT count(*) FROM newer))) AS takeOlder
            FROM older
        ), page AS (
            SELECT id FROM anchor
            UNION ALL
            SELECT id FROM (
                SELECT id FROM older ORDER BY created_at DESC, id DESC LIMIT (SELECT takeOlder FROM bounds)
            )
            UNION ALL
            SELECT id FROM (
                SELECT id FROM newer ORDER BY created_at, id LIMIT (?3 - 1 - (SELECT takeOlder FROM bounds))
            )
        )
        SELECT m.id, m.thread_id, m.role, m.kind, m.content, m.created_at, m.model, m.active_leaf_id, m.metadata_json,
               bounds.availableOlder > bounds.takeOlder
        FROM page JOIN messages m ON m.id = page.id CROSS JOIN bounds
        ORDER BY m.created_at, m.id;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, (threadId as NSString).utf8String, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 2, (messageId as NSString).utf8String, -1, SQLITE_TRANSIENT)
        sqlite3_bind_int(stmt, 3, Int32(pageSize))

        var hasMore = false
        let messages = try readMessageRows(stmt) {
            hasMore = sqlite3_column_int(stmt, 9) != 0
        }
        return (messages, hasMore)
    }

    /// A conversation listed by a persisted bot or room, or owned by a bot
    /// as a task. An orphaned thread has no paged phone history.
    private func hasCompanionConversation(_ threadId: String) throws -> Bool {
        guard !threadId.isEmpty, !threadId.utf8.contains(0) else { return false }
        guard let db else { throw DatabaseError.openFailed("Database connection closed") }
        let sql = """
            SELECT 1 FROM bots WHERE thread_id = ?1
            UNION ALL SELECT 1 FROM rooms WHERE thread_id = ?1
            UNION ALL SELECT 1 FROM native_rooms JOIN threads ON threads.id = native_rooms.thread_id
                WHERE native_rooms.thread_id = ?1 AND threads.bot_id IS NULL
            UNION ALL SELECT 1 FROM threads JOIN bots ON threads.bot_id = bots.id WHERE threads.id = ?1
            LIMIT 1;
            """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, (threadId as NSString).utf8String, -1, SQLITE_TRANSIENT)
        switch sqlite3_step(stmt) {
        case SQLITE_ROW: return true
        case SQLITE_DONE: return false
        default: throw DatabaseError.stepFailed(String(cString: sqlite3_errmsg(db)))
        }
    }


    enum MessagePagePosition: Sendable {
        case latest
        case before(String)
        case around(String)
    }

    enum CompanionMessagePage: Sendable {
        case noConversation
        case noMessage
        case page((messages: [MessageRecord], hasMore: Bool))
    }

    func loadCompanionMessagePage(
        forThread threadId: String, limit: Int, position: MessagePagePosition
    ) throws -> CompanionMessagePage {
        // Check ownership and read the page in the same database actor turn.
        guard try hasCompanionConversation(threadId) else { return .noConversation }
        switch position {
        case .latest:
            return .page(try loadRecentMessages(forThread: threadId, limit: limit))
        case .before(let id):
            // Desktop scrollback treats an absent cursor as empty. The phone
            // needs to distinguish that from a known cursor with no older rows.
            let anchor = try loadMessages(forThread: threadId, around: id, limit: 1)
            guard !anchor.messages.isEmpty else { return .noMessage }
            return .page(try loadOlderMessages(forThread: threadId, before: id, limit: limit))
        case .around(let id):
            // Around always includes its anchor, even when limit is zero.
            let page = try loadMessages(forThread: threadId, around: id, limit: limit, maximumLimit: 200)
            return page.messages.isEmpty ? .noMessage : .page(page)
        }
    }

    func companionTranscriptExportSnapshot(
        threadId: String, includeMessages: Bool, expectedOwner: MacComposerDestination? = nil,
        maximumRecords: Int? = nil, maximumBytes: Int? = nil
    ) throws -> NativeConversationTranscriptExport.Snapshot? {
        // Keep the owner and every page on the same SQLite snapshot, including
        // when a second connection is updating the fleet.
        try execute(sql: "BEGIN DEFERRED TRANSACTION;")
        defer { try? execute(sql: "ROLLBACK;") }
        let owners = try companionConversationOwners(threadIDs: [threadId], forExport: true)
        guard let owner = owners[Data(threadId.utf8)] else { return nil }
        switch expectedOwner {
        case .bot(let id):
            guard owner.botId?.utf8.elementsEqual(id.utf8) == true else { return nil }
        case .room(let id):
            guard owner.groupId?.utf8.elementsEqual(id.utf8) == true else { return nil }
        case nil:
            break
        }
        return .init(
            conversation: .init(name: owner.exportTitle ?? owner.name, botName: owner.botId.map { _ in owner.name }),
            records: includeMessages ? try loadAllMessages(
                forThread: threadId, maximumRecords: maximumRecords, maximumBytes: maximumBytes
            ) : []
        )
    }

    func messageAttachment(
        threadId: String, messageId: String, filename: String,
        documentPrompt: String? = nil, progress: ConversationAttachmentProgressHandler? = nil
    ) async throws -> (data: Data, mime: String)? {
        guard databasePath != ":memory:", ConversationAttachment.mime(for: filename) != nil,
              threadId.utf8.count <= 256, ConversationImage.isRouteID(threadId),
              messageId.utf8.count <= 256, ConversationImage.isRouteID(messageId),
              let original = try messageAttachmentSnapshot(threadId: threadId, messageId: messageId),
              original.message.content.utf8.count <= 256 * 1_024,
              let message = NativeDesktopFleetSource.message(from: original.message) else { return nil }
        if let documentPrompt {
            guard message.role == .user, message.text?.utf8.elementsEqual(documentPrompt.utf8) == true,
                  DocumentFeedbackAttachment.referenced(in: documentPrompt).contains(where: {
                      $0.name.utf8.elementsEqual(filename.utf8)
                  }) else { return nil }
        }
        try Task.checkCancellation()
        let directory = URL(fileURLWithPath: databasePath).deletingLastPathComponent()
            .appendingPathComponent("attachments", isDirectory: true)
        let store = NativeMacChatAttachmentStore(directory: directory)
        guard let file = try await store.messageFile(
            named: filename, threadId: threadId, referencedBy: message,
            documentPreview: documentPrompt != nil, progress: progress
        ) else { return nil }
        try Task.checkCancellation()
        guard let current = try messageAttachmentSnapshot(threadId: threadId, messageId: messageId),
              current.owner == original.owner,
              current.message.content.utf8.elementsEqual(original.message.content.utf8),
              current.message.metadataJSON.map({ Data($0.utf8) }) == original.message.metadataJSON.map({ Data($0.utf8) }),
              current.message.role == original.message.role, current.message.createdAt == original.message.createdAt else { return nil }
        return file
    }

    private func messageAttachmentSnapshot(threadId: String, messageId: String) throws -> (owner: [Data?], message: MessageRecord)? {
        // A second SQLite connection must not mix a saved message with a
        // conversation owner from a different snapshot.
        try execute(sql: "BEGIN DEFERRED TRANSACTION;")
        defer { try? execute(sql: "ROLLBACK;") }
        let owners = try companionConversationOwners(threadIDs: [threadId], forExport: true)
        guard let owner = owners[Data(threadId.utf8)], let thread = try loadThread(id: threadId),
              thread.id.utf8.elementsEqual(threadId.utf8), let message = try loadMessage(id: messageId),
              message.id.utf8.elementsEqual(messageId.utf8), message.threadId.utf8.elementsEqual(threadId.utf8),
              message.kind == "text", ["user", "assistant", "bot"].contains(message.role) else { return nil }
        return ([owner.botId.map { Data($0.utf8) }, owner.groupId.map { Data($0.utf8) }], message)
    }

    private func loadMessagePage(
        forThread threadId: String,
        limit: Int,
        before messageId: String?
    ) throws -> (messages: [MessageRecord], hasMore: Bool) {
        guard let db else { throw DatabaseError.openFailed("Database connection closed") }
        let pageSize = min(max(limit, 0), Int(Int32.max) - 1)
        // Use the same key for both the cursor and the sort.  With no matching
        // cursor in this thread, the subquery returns null and selects no rows.
        let cursorPredicate = """
        AND (created_at, id) < (
            SELECT created_at, id FROM messages WHERE thread_id = ?1 AND id = ?3
        )
        """
        let sql = """
        SELECT id, thread_id, role, kind, content, created_at, model, active_leaf_id, metadata_json
        FROM messages
        WHERE thread_id = ?1
        \(messageId == nil ? "" : cursorPredicate)
        ORDER BY created_at DESC, id DESC
        LIMIT ?2;
        """

        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }

        sqlite3_bind_text(stmt, 1, (threadId as NSString).utf8String, -1, SQLITE_TRANSIENT)
        // One row past the page says whether older messages exist.
        sqlite3_bind_int(stmt, 2, Int32(pageSize + 1))
        if let messageId {
            sqlite3_bind_text(stmt, 3, (messageId as NSString).utf8String, -1, SQLITE_TRANSIENT)
        }

        var newestFirst = try readMessageRows(stmt)
        let hasMore = newestFirst.count > pageSize
        if hasMore { newestFirst.removeLast() }
        return (Array(newestFirst.reversed()), hasMore)
    }

    /// Every row of a prepared `messages` SELECT whose columns are, in order,
    /// id, thread_id, role, kind, content, created_at, model, active_leaf_id
    /// and metadata_json.
    private func readMessageRows(_ stmt: OpaquePointer?, readExtraColumns: () -> Void = {}) throws -> [MessageRecord] {
        var results: [MessageRecord] = []
        var step = sqlite3_step(stmt)
        while step == SQLITE_ROW {
            results.append(messageRecord(from: stmt))
            readExtraColumns()
            step = sqlite3_step(stmt)
        }
        guard step == SQLITE_DONE else {
            let message = db.map { String(cString: sqlite3_errmsg($0)) } ?? "Database connection closed"
            throw DatabaseError.stepFailed(message)
        }
        return results
    }

    /// One row of a prepared `messages` SELECT whose columns are, in order,
    /// id, thread_id, role, kind, content, created_at, model, active_leaf_id
    /// and metadata_json.  `offset` skips leading columns a caller added,
    /// such as the row's own order in the table.
    private func messageRecord(from stmt: OpaquePointer?, offset: Int = 0) -> MessageRecord {
        func column(_ index: Int) -> Int32 { Int32(offset + index) }
        let id = String(cString: sqlite3_column_text(stmt, column(0)))
        let threadId = String(cString: sqlite3_column_text(stmt, column(1)))
        let role = String(cString: sqlite3_column_text(stmt, column(2)))
        let kind = String(cString: sqlite3_column_text(stmt, column(3)))
        let content = String(cString: sqlite3_column_text(stmt, column(4)))
        let createdAt = sqlite3_column_double(stmt, column(5))
        let model = sqlite3_column_type(stmt, column(6)) != SQLITE_NULL ? String(cString: sqlite3_column_text(stmt, column(6))) : nil
        let activeLeafId = sqlite3_column_type(stmt, column(7)) != SQLITE_NULL ? String(cString: sqlite3_column_text(stmt, column(7))) : nil
        let metadataJSON = sqlite3_column_type(stmt, column(8)) != SQLITE_NULL ? String(cString: sqlite3_column_text(stmt, column(8))) : nil
        return MessageRecord(
            id: id,
            threadId: threadId,
            role: role,
            kind: kind,
            content: content,
            createdAt: createdAt,
            model: model,
            activeLeafId: activeLeafId,
            metadataJSON: metadataJSON
        )
    }

    // MARK: - Full-Text Search (FTS5)

    /// Full-text search across transcripts using SQLite3 FTS5 with BM25 ranking and highlighted snippets.
    public func search(query: String, inThread threadId: String? = nil, limit: Int = 50) throws -> [DatabaseSearchResult] {
        try searchMeasuringLatency(query: query, inThread: threadId, limit: limit).results
    }

    struct CompanionSearchOwner: Sendable {
        let botId: String?
        let groupId: String?
        let name: String
        var exportTitle: String? = nil
        var taskTitle: String? = nil
    }

    typealias CompanionSearchHit = (message: Message, threadId: String, snippet: String, owner: CompanionSearchOwner)
    private typealias ReadableSearchMatch = (record: MessageRecord, message: Message, snippet: String)

    /// Keep the original ranked window for existing clients. The phone uses its
    /// openable rows, with bounded lookahead when filtering consumes that page.
    func companionSearch(
        query: String, inThread threadId: String?, limit: Int, snippetStart: String, snippetEnd: String
    ) throws -> (results: [DatabaseSearchResult], hits: [CompanionSearchHit]) {
        try Task.checkCancellation()
        let search = try performSearch(
            query: query, inThread: threadId, limit: limit, snippetStart: snippetStart, snippetEnd: snippetEnd
        )
        let readable = try readableSearchMatches(
            search.matches, query: query, snippetStart: snippetStart, snippetEnd: snippetEnd
        )
        let results = readable.map { record, message, snippet in
            DatabaseSearchResult(
                id: record.id, threadId: record.threadId,
                snippet: snippet.replacingOccurrences(of: snippetStart, with: "<b>")
                    .replacingOccurrences(of: snippetEnd, with: "</b>"),
                content: message.text ?? "", createdAt: record.createdAt
            )
        }
        let hits = try companionSearchHits(readable)
        if hits.count == limit || search.matches.count < limit { return (results, hits) }

        // Global legacy search sorts by rank alone. Restart with a row ID
        // tiebreaker before using a cursor so ties cannot skip a result.
        var cursor: TranscriptSearchCursor?
        var scanned = 0
        var phoneHits: [CompanionSearchHit] = []
        let scanLimit = limit + 128
        while phoneHits.count < limit, scanned < scanLimit {
            try Task.checkCancellation()
            let batchSize = min(max(limit, 32), scanLimit - scanned)
            let page = try performSearch(
                query: query, inThread: threadId, limit: batchSize, snippetStart: snippetStart,
                snippetEnd: snippetEnd, after: cursor, stableOrder: true
            )
            let readable = try readableSearchMatches(
                page.matches, query: query, snippetStart: snippetStart, snippetEnd: snippetEnd
            )
            let pageHits = try companionSearchHits(readable)
            phoneHits.append(contentsOf: pageHits.prefix(limit - phoneHits.count))
            scanned += page.matches.count
            guard page.matches.count == batchSize, let next = page.last else { break }
            cursor = next
        }
        return (results, phoneHits)
    }

    private func readableSearchMatches(
        _ matches: [(record: MessageRecord, snippet: String)], query: String, snippetStart: String, snippetEnd: String
    ) throws -> [ReadableSearchMatch] {
        let candidates = matches.compactMap { record, snippet
            -> (record: MessageRecord, message: Message, snippet: String?)? in
            guard let message = NativeDesktopFleetSource.message(from: record),
                  message.text?.isEmpty == false else { return nil }
            return (record, message, message.text?.utf8.elementsEqual(record.content.utf8) == true ? snippet : nil)
        }
        // Imported rows can index a whole JSON envelope. Recheck its visible text
        // so the phone cannot display or match metadata that is not in the chat.
        let legacyText = candidates.enumerated().compactMap { index, candidate -> (index: Int, text: String)? in
            guard candidate.snippet == nil, let text = candidate.message.text else { return nil }
            return (index, text)
        }
        let visibleSnippets = try visibleTranscriptSnippets(
            query: query, candidates: legacyText, snippetStart: snippetStart, snippetEnd: snippetEnd
        )
        return candidates.enumerated().compactMap { index, candidate -> ReadableSearchMatch? in
            guard let snippet = candidate.snippet ?? visibleSnippets[index] else { return nil }
            return (candidate.record, candidate.message, snippet)
        }
    }

    private func companionSearchHits(_ matches: [ReadableSearchMatch]) throws -> [CompanionSearchHit] {
        guard !matches.isEmpty else { return [] }
        let threads = Dictionary(
            matches.map { (Data($0.record.threadId.utf8), $0.record.threadId) },
            uniquingKeysWith: { first, _ in first }
        )
        let owners = try companionConversationOwners(threadIDs: Array(threads.values))
        return matches.compactMap { record, message, snippet in
            guard NativeCompanionServer.isValidIdentifier(record.threadId),
                  record.threadId.utf8.count <= CompanionFieldLimits.searchThreadId, !record.id.isEmpty,
                  !record.id.utf8.contains(0), record.id.utf8.count <= CompanionFieldLimits.messageId,
                  let owner = owners[Data(record.threadId.utf8)] else { return nil }
            return (message, record.threadId, snippet, owner)
        }
    }

    private func companionConversationOwners(
        threadIDs: [String], forExport: Bool = false
    ) throws -> [Data: CompanionSearchOwner] {
        guard let db else { throw DatabaseError.openFailed("Database connection closed") }
        let slots = threadIDs.indices.map { "?\($0 + 1)" }.joined(separator: ", ")
        let sql = """
        WITH owners AS (
            SELECT thread_id, id, name, raw_json AS payload, 'bot' AS kind, 1 AS unique_id
            FROM bots WHERE thread_id IN (\(slots))
            UNION ALL
            SELECT thread_id, id, name, raw_json, 'room',
                NOT EXISTS (SELECT 1 FROM native_rooms WHERE native_rooms.id = rooms.id)
            FROM rooms WHERE thread_id IN (\(slots))
            UNION ALL
            SELECT thread_id, id, '', settings_json, 'nativeRoom',
                NOT EXISTS (SELECT 1 FROM rooms WHERE rooms.id = native_rooms.id)
            FROM native_rooms WHERE thread_id IN (\(slots))
            UNION ALL
            SELECT threads.id, bots.id, bots.name, bots.raw_json, 'retainedBot', 1
            FROM threads JOIN bots ON threads.bot_id = bots.id
            WHERE threads.id IN (\(slots)) AND (bots.thread_id IS NULL OR bots.thread_id <> threads.id)
        )
        SELECT owners.*, threads.id IS NOT NULL, threads.bot_id, threads.title
        FROM owners LEFT JOIN threads ON threads.id = owners.thread_id;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }
        for (index, threadID) in threadIDs.enumerated() {
            sqlite3_bind_text(stmt, Int32(index + 1), (threadID as NSString).utf8String, -1, SQLITE_TRANSIENT)
        }

        // A duplicate claim is ambiguous even if one of its records is invalid.
        var seen = Set<Data>()
        var owners: [Data: CompanionSearchOwner] = [:]
        let decoder = JSONDecoder()
        var step = sqlite3_step(stmt)
        while step == SQLITE_ROW {
            let threadID = String(cString: sqlite3_column_text(stmt, 0))
            let key = Data(threadID.utf8)
            let id = String(cString: sqlite3_column_text(stmt, 1))
            let name = String(cString: sqlite3_column_text(stmt, 2))
            let payload = Data(String(cString: sqlite3_column_text(stmt, 3)).utf8)
            let kind = String(cString: sqlite3_column_text(stmt, 4))
            let uniqueID = sqlite3_column_int(stmt, 5) != 0
            let hasThread = sqlite3_column_int(stmt, 6) != 0
            let threadBotID = sqlite3_column_text(stmt, 7).map { String(cString: $0) }
            let storedTitle = sqlite3_column_text(stmt, 8).flatMap { column -> String? in
                let title = String(cString: column)
                return title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : title
            }
            step = sqlite3_step(stmt)
            guard seen.insert(key).inserted else {
                owners.removeValue(forKey: key)
                continue
            }
            guard uniqueID, !id.isEmpty else { continue }
            switch kind {
            case "bot", "retainedBot":
                guard (!hasThread || threadBotID?.utf8.elementsEqual(id.utf8) == true),
                      let bot = try? decoder.decode(Bot.self, from: payload),
                      bot.id.utf8.elementsEqual(id.utf8),
                      kind == "retainedBot" || bot.threadId.utf8.elementsEqual(threadID.utf8) else { continue }
                let title = Self.exportTaskTitle(threadID, tasks: bot.tasks)
                let retainedTitle = kind == "retainedBot"
                    && storedTitle?.utf8.elementsEqual(threadID.utf8) != true ? storedTitle : nil
                let taskTitle = title ?? retainedTitle
                owners[key] = CompanionSearchOwner(
                    botId: id, groupId: nil, name: name,
                    exportTitle: forExport ? taskTitle : nil, taskTitle: taskTitle
                )
            case "room":
                guard threadBotID == nil, let room = try? decoder.decode(Room.self, from: payload),
                      room.id.utf8.elementsEqual(id.utf8),
                      room.threadId.utf8.elementsEqual(threadID.utf8) else { continue }
                owners[key] = CompanionSearchOwner(
                    botId: nil, groupId: id, name: name,
                    exportTitle: forExport ? Self.exportTaskTitle(threadID, tasks: room.tasks) : nil
                )
            case "nativeRoom":
                guard hasThread, threadBotID == nil,
                      let settings = try? decoder.decode(NativeRoomSettings.self, from: payload) else { continue }
                owners[key] = CompanionSearchOwner(
                    botId: nil, groupId: id, name: settings.name, exportTitle: forExport ? storedTitle : nil
                )
            default:
                continue
            }
        }
        guard step == SQLITE_DONE else {
            throw DatabaseError.stepFailed(String(cString: sqlite3_errmsg(db)))
        }
        return owners
    }

    private static func exportTaskTitle(_ threadID: String, tasks: [BotTask]?) -> String? {
        tasks?.first {
            $0.threadId.utf8.elementsEqual(threadID.utf8) &&
                !$0.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }?.title
    }

    struct TranscriptSearchCursor: Sendable {
        fileprivate let rank: Double
        fileprivate let rowID: Int64
    }

    func searchTranscript(
        query: String,
        inThread threadId: String,
        limit: Int,
        after cursor: TranscriptSearchCursor?,
        snippetStart: String,
        snippetEnd: String
    ) throws -> (matches: [(record: MessageRecord, snippet: String)], next: TranscriptSearchCursor?) {
        try Task.checkCancellation()
        guard !threadId.isEmpty, limit > 0 else { return ([], nil) }
        let batchLimit = min(limit, 100)
        guard let db else { throw DatabaseError.openFailed("Database connection closed") }
        sqlite3_progress_handler(db, 1_000, { _ in Task<Never, Never>.isCancelled ? 1 : 0 }, nil)
        defer { sqlite3_progress_handler(db, 0, nil, nil) }
        do {
            let result = try performSearch(
                query: query, inThread: threadId, limit: batchLimit,
                snippetStart: snippetStart, snippetEnd: snippetEnd, after: cursor
            )
            try Task.checkCancellation()
            return (result.matches, result.matches.count == batchLimit ? result.last : nil)
        } catch {
            try Task.checkCancellation()
            throw error
        }
    }

    /// Runs the same FTS5 search as `search(query:inThread:limit:)` and reports
    /// how long the query itself took.
    ///
    /// The duration is measured inside the actor, around the prepared
    /// statement.  A caller that times the `await` from outside also measures
    /// the actor hop and its own instrumentation, which says more about the
    /// caller's scheduler than about the search.
    func searchMeasuringLatency(
        query: String,
        inThread threadId: String? = nil,
        limit: Int = 50
    ) throws -> (results: [DatabaseSearchResult], durationMs: Double) {
        let search = try performSearch(query: query, inThread: threadId, limit: limit, snippetStart: "<b>", snippetEnd: "</b>")
        let results = search.matches.map { record, snippet in
            DatabaseSearchResult(
                id: record.id, threadId: record.threadId, snippet: snippet,
                content: record.content, createdAt: record.createdAt
            )
        }
        return (results, search.durationMs)
    }

    private static let transcriptTokenizer = "porter unicode61"
    private static let transcriptSnippetTokens = 32

    private static func transcriptMatchQuery(_ query: String) -> String? {
        let cleanQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanQuery.isEmpty, !cleanQuery.utf8.contains(0) else { return nil }
        return cleanQuery
            .components(separatedBy: .whitespaces)
            .filter { !$0.isEmpty }
            .map { "\"\($0.replacingOccurrences(of: "\"", with: "\"\""))\"*" }
            .joined(separator: " ")
    }

    private func loadVisibleTranscriptIndex() throws -> OpaquePointer {
        if let visibleTranscriptIndex { return visibleTranscriptIndex }
        var handle: OpaquePointer?
        guard sqlite3_open(":memory:", &handle) == SQLITE_OK, let handle else {
            sqlite3_close(handle)
            throw DatabaseError.openFailed("Could not open the temporary transcript index")
        }
        let create = "CREATE VIRTUAL TABLE visible_text USING fts5(content, tokenize = '\(Self.transcriptTokenizer)')"
        guard sqlite3_exec(handle, create, nil, nil, nil) == SQLITE_OK else {
            let error = DatabaseError.executionFailed(String(cString: sqlite3_errmsg(handle)))
            sqlite3_close(handle)
            throw error
        }
        self.visibleTranscriptIndex = handle
        return handle
    }

    /// Validates a bounded page of legacy candidates against visible text.
    /// Actor isolation and rollback keep the memory index empty between pages.
    func visibleTranscriptSnippets(
        query: String, candidates: [(index: Int, text: String)], snippetStart: String, snippetEnd: String
    ) throws -> [Int: String] {
        guard !candidates.isEmpty, let match = Self.transcriptMatchQuery(query) else { return [:] }
        try Task.checkCancellation()
        let memory = try loadVisibleTranscriptIndex()
        guard sqlite3_exec(memory, "BEGIN", nil, nil, nil) == SQLITE_OK else {
            throw DatabaseError.executionFailed(String(cString: sqlite3_errmsg(memory)))
        }
        defer {
            // Statements finalize before rollback, including on cancellation.
            if sqlite3_exec(memory, "ROLLBACK", nil, nil, nil) != SQLITE_OK {
                sqlite3_close(memory)
                self.visibleTranscriptIndex = nil
            }
        }

        var insert: OpaquePointer?
        defer { sqlite3_finalize(insert) }
        guard sqlite3_prepare_v2(memory, "INSERT INTO visible_text(rowid, content) VALUES (?1, ?2)", -1, &insert, nil) == SQLITE_OK else {
            throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(memory)))
        }
        for (index, text) in candidates {
            try Task.checkCancellation()
            guard let byteCount = Int32(exactly: text.utf8.count),
                  sqlite3_bind_int64(insert, 1, Int64(index)) == SQLITE_OK,
                  text.withCString({ sqlite3_bind_text(insert, 2, $0, byteCount, SQLITE_TRANSIENT) }) == SQLITE_OK,
                  sqlite3_step(insert) == SQLITE_DONE else {
                throw DatabaseError.stepFailed(String(cString: sqlite3_errmsg(memory)))
            }
            sqlite3_reset(insert)
        }

        var select: OpaquePointer?
        defer { sqlite3_finalize(select) }
        let sql = """
        SELECT rowid, snippet(visible_text, 0, ?2, ?3, '…', \(Self.transcriptSnippetTokens))
        FROM visible_text WHERE visible_text MATCH ?1
        """
        guard sqlite3_prepare_v2(memory, sql, -1, &select, nil) == SQLITE_OK else {
            throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(memory)))
        }
        sqlite3_bind_text(select, 1, (match as NSString).utf8String, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(select, 2, (snippetStart as NSString).utf8String, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(select, 3, (snippetEnd as NSString).utf8String, -1, SQLITE_TRANSIENT)
        var snippets: [Int: String] = [:]
        while true {
            try Task.checkCancellation()
            switch sqlite3_step(select) {
            case SQLITE_ROW:
                if let snippet = sqlite3_column_text(select, 1) {
                    let bytes = UnsafeBufferPointer(start: snippet, count: Int(sqlite3_column_bytes(select, 1)))
                    snippets[Int(sqlite3_column_int64(select, 0))] = String(decoding: bytes, as: UTF8.self)
                }
            case SQLITE_DONE:
                return snippets
            default:
                throw DatabaseError.stepFailed(String(cString: sqlite3_errmsg(memory)))
            }
        }
    }

    private func performSearch(
        query: String,
        inThread threadId: String?,
        limit: Int,
        snippetStart: String,
        snippetEnd: String,
        after cursor: TranscriptSearchCursor? = nil,
        stableOrder: Bool = false
    ) throws -> (matches: [(record: MessageRecord, snippet: String)], durationMs: Double, last: TranscriptSearchCursor?) {
        guard let db = db else { throw DatabaseError.openFailed("Database connection closed") }
        guard let formattedQuery = Self.transcriptMatchQuery(query),
              threadId?.utf8.contains(0) != true else { return ([], 0, nil) }

        // Build membership with the ordinary thread index before ranking.
        // Unary plus keeps the rowid list out of the FTS virtual-table
        // constraints, so SQLite can walk the MATCH postings once instead
        // of seeking and evaluating the FTS query for every scoped rowid.
        let scope = threadId.map { _ in "AND (+rowid) IN (SELECT rowid FROM messages WHERE thread_id = ?5)" } ?? ""
        let after = cursor.map { _ in "AND (rank, rowid) > (?6, ?7)" } ?? ""
        let usesCursorOrder = threadId != nil || stableOrder
        let tieBreak = usesCursorOrder ? ", rowid" : ""
        let sql = """
        SELECT m.id, m.thread_id, m.role, m.kind, m.content, m.created_at, m.model, m.active_leaf_id, m.metadata_json, fts.snip, fts.rank, fts.rowid
        FROM (
            SELECT rowid, snippet(messages_fts, 0, ?3, ?4, '…', \(Self.transcriptSnippetTokens)) AS snip, rank
            FROM messages_fts
            WHERE messages_fts MATCH ?1 \(scope) \(after)
            ORDER BY rank\(tieBreak)
            LIMIT ?2
        ) fts
        JOIN messages m ON m.rowid = fts.rowid \(threadId == nil ? "" : "AND m.thread_id = ?5")
        ORDER BY fts.rank\(usesCursorOrder ? ", fts.rowid" : "");
        """

        let queryBegin = DispatchTime.now().uptimeNanoseconds

        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }

        sqlite3_bind_text(stmt, 1, (formattedQuery as NSString).utf8String, -1, SQLITE_TRANSIENT)
        sqlite3_bind_int(stmt, 2, Int32(clamping: limit))
        sqlite3_bind_text(stmt, 3, (snippetStart as NSString).utf8String, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 4, (snippetEnd as NSString).utf8String, -1, SQLITE_TRANSIENT)
        if let threadId {
            sqlite3_bind_text(stmt, 5, (threadId as NSString).utf8String, -1, SQLITE_TRANSIENT)
        }

        if let cursor {
            sqlite3_bind_double(stmt, 6, cursor.rank)
            sqlite3_bind_int64(stmt, 7, cursor.rowID)
        }

        var snippets: [String] = []
        var last: TranscriptSearchCursor?
        let records = try readMessageRows(stmt) {
            snippets.append(String(cString: sqlite3_column_text(stmt, 9)))
            if usesCursorOrder {
                last = TranscriptSearchCursor(rank: sqlite3_column_double(stmt, 10), rowID: sqlite3_column_int64(stmt, 11))
            }
        }

        let queryEnd = DispatchTime.now().uptimeNanoseconds
        let durationMs = Double(queryEnd - queryBegin) / 1_000_000.0
        return (zip(records, snippets).map { (record: $0.0, snippet: $0.1) }, durationMs, last)
    }

    // MARK: - Routine Runs

    public func recordRoutineRun(_ run: RoutineRunRecord) throws {
        guard let db = db else { throw DatabaseError.openFailed("Database connection closed") }
        let sql = """
        INSERT OR REPLACE INTO routine_runs (id, routine_id, bot_id, status, started_at, completed_at, error)
        VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7);
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }

        sqlite3_bind_text(stmt, 1, (run.id as NSString).utf8String, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 2, (run.routineId as NSString).utf8String, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 3, (run.botId as NSString).utf8String, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 4, (run.status as NSString).utf8String, -1, SQLITE_TRANSIENT)
        sqlite3_bind_double(stmt, 5, run.startedAt)

        if let completed = run.completedAt {
            sqlite3_bind_double(stmt, 6, completed)
        } else {
            sqlite3_bind_null(stmt, 6)
        }

        if let err = run.error {
            sqlite3_bind_text(stmt, 7, (err as NSString).utf8String, -1, SQLITE_TRANSIENT)
        } else {
            sqlite3_bind_null(stmt, 7)
        }

        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw DatabaseError.stepFailed(String(cString: sqlite3_errmsg(db)))
        }
    }

    public func loadRoutineRuns(forRoutine routineId: String, limit: Int = 50) throws -> [RoutineRunRecord] {
        guard let db = db else { throw DatabaseError.openFailed("Database connection closed") }
        let sql = "SELECT id, routine_id, bot_id, status, started_at, completed_at, error FROM routine_runs WHERE routine_id = ?1 ORDER BY started_at DESC LIMIT ?2;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }

        sqlite3_bind_text(stmt, 1, (routineId as NSString).utf8String, -1, SQLITE_TRANSIENT)
        sqlite3_bind_int(stmt, 2, Int32(limit))

        var results: [RoutineRunRecord] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let id = String(cString: sqlite3_column_text(stmt, 0))
            let routineId = String(cString: sqlite3_column_text(stmt, 1))
            let botId = String(cString: sqlite3_column_text(stmt, 2))
            let status = String(cString: sqlite3_column_text(stmt, 3))
            let startedAt = sqlite3_column_double(stmt, 4)
            let completedAt = sqlite3_column_type(stmt, 5) != SQLITE_NULL ? sqlite3_column_double(stmt, 5) : nil
            let error = sqlite3_column_type(stmt, 6) != SQLITE_NULL ? String(cString: sqlite3_column_text(stmt, 6)) : nil

            results.append(RoutineRunRecord(
                id: id,
                routineId: routineId,
                botId: botId,
                status: status,
                startedAt: startedAt,
                completedAt: completedAt,
                error: error
            ))
        }
        return results
    }

    // MARK: - Native Event Waits

    public func saveNativeEventWait(_ wait: NativeEventWait) throws {
        guard let db = db else { throw DatabaseError.openFailed("Database connection closed") }
        let encoder = JSONEncoder()
        let encoded: String
        do {
            encoded = String(decoding: try encoder.encode(wait), as: UTF8.self)
        } catch {
            throw DatabaseError.executionFailed("Failed to encode native event wait: \(error.localizedDescription)")
        }
        let sql = """
        INSERT INTO native_event_waits (wait_id, bot_id, status, created_at, deadline_at, revision, snapshot_json)
        VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)
        ON CONFLICT(wait_id) DO UPDATE SET
            bot_id = excluded.bot_id,
            status = excluded.status,
            created_at = excluded.created_at,
            deadline_at = excluded.deadline_at,
            revision = excluded.revision,
            snapshot_json = excluded.snapshot_json;
        """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_text(statement, 1, (wait.id as NSString).utf8String, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(statement, 2, (wait.botId as NSString).utf8String, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(statement, 3, (wait.status.rawValue as NSString).utf8String, -1, SQLITE_TRANSIENT)
        sqlite3_bind_double(statement, 4, wait.createdAt)
        sqlite3_bind_double(statement, 5, wait.deadlineAt)
        sqlite3_bind_int64(statement, 6, Int64(wait.revision))
        sqlite3_bind_text(statement, 7, (encoded as NSString).utf8String, -1, SQLITE_TRANSIENT)
        guard sqlite3_step(statement) == SQLITE_DONE else {
            throw DatabaseError.stepFailed(String(cString: sqlite3_errmsg(db)))
        }
    }

    public func loadNativeEventWaits() throws -> [NativeEventWait] {
        try loadNativeEventWaits(requiringRegisteredBots: false)
    }

    func loadNativeEventWaits(requiringRegisteredBots: Bool) throws -> [NativeEventWait] {
        guard let db = db else { throw DatabaseError.openFailed("Database connection closed") }
        let ownerFilter = requiringRegisteredBots ? "WHERE bot_id IN (SELECT id FROM bots)" : ""
        let sql = "SELECT snapshot_json FROM native_event_waits \(ownerFilter) ORDER BY created_at, wait_id;"
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(statement) }
        var waits: [NativeEventWait] = []
        let decoder = JSONDecoder()
        while true {
            let result = sqlite3_step(statement)
            if result == SQLITE_DONE { break }
            guard result == SQLITE_ROW else {
                throw DatabaseError.stepFailed(String(cString: sqlite3_errmsg(db)))
            }
            guard let text = sqlite3_column_text(statement, 0) else { continue }
            let data = Data(String(cString: text).utf8)
            do {
                waits.append(try decoder.decode(NativeEventWait.self, from: data))
            } catch {
                throw DatabaseError.executionFailed("Failed to decode a native event wait: \(error.localizedDescription)")
            }
        }
        return waits
    }

    public func deleteNativeEventWait(id: String) throws {
        guard let db = db else { throw DatabaseError.openFailed("Database connection closed") }
        let sql = "DELETE FROM native_event_waits WHERE wait_id = ?1;"
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_text(statement, 1, (id as NSString).utf8String, -1, SQLITE_TRANSIENT)
        guard sqlite3_step(statement) == SQLITE_DONE else {
            throw DatabaseError.stepFailed(String(cString: sqlite3_errmsg(db)))
        }
    }

    public func claimNativeEventWaitDispatch(_ wait: NativeEventWait) throws -> Bool {
        try claimNativeEventWaitDispatch(wait, authorization: nil)
    }

    func claimNativeEventWaitDispatch(
        _ wait: NativeEventWait, authorization: NativeMacQueueAuthorization?
    ) throws -> Bool {
        guard wait.status == .dispatching else { return false }
        guard let db = db else { throw DatabaseError.openFailed("Database connection closed") }
        try execute(sql: "BEGIN IMMEDIATE TRANSACTION;")
        do {
            let current = try loadNativeEventWaits().first(where: { $0.id == wait.id })
            guard let current, current.status == .dispatching, current.revision == wait.revision,
                  current.botId == wait.botId, current.threadId == wait.threadId, current.prompt == wait.prompt,
                  current.predicate == wait.predicate, current.revision < UInt64(Int64.max) else {
                try execute(sql: "ROLLBACK;")
                return false
            }
            // The id-only claim ledger outlives bounded visible wait history and is reset only with local app data.
            var claim: OpaquePointer?
            guard sqlite3_prepare_v2(db, "INSERT OR IGNORE INTO native_event_wait_dispatches (wait_id, accepted_at) VALUES (?1, ?2);", -1, &claim, nil) == SQLITE_OK else {
                throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
            }
            defer { sqlite3_finalize(claim) }
            sqlite3_bind_text(claim, 1, (wait.id as NSString).utf8String, -1, SQLITE_TRANSIENT)
            sqlite3_bind_double(claim, 2, Date().timeIntervalSince1970)
            guard sqlite3_step(claim) == SQLITE_DONE else { throw DatabaseError.stepFailed(String(cString: sqlite3_errmsg(db))) }
            guard sqlite3_changes(db) == 1 else {
                try execute(sql: "ROLLBACK;")
                return false
            }
            var accepted = current
            accepted.status = .accepted
            accepted.revision &+= 1
            let encoded = String(decoding: try JSONEncoder().encode(accepted), as: UTF8.self)
            let sql = """
            UPDATE native_event_waits
            SET status = ?1, revision = ?2, snapshot_json = ?3
            WHERE wait_id = ?4 AND status = ?5 AND revision = ?6;
            """
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
                throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
            }
            defer { sqlite3_finalize(statement) }
            sqlite3_bind_text(statement, 1, (accepted.status.rawValue as NSString).utf8String, -1, SQLITE_TRANSIENT)
            sqlite3_bind_int64(statement, 2, Int64(accepted.revision))
            sqlite3_bind_text(statement, 3, (encoded as NSString).utf8String, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(statement, 4, (wait.id as NSString).utf8String, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(statement, 5, (wait.status.rawValue as NSString).utf8String, -1, SQLITE_TRANSIENT)
            sqlite3_bind_int64(statement, 6, Int64(wait.revision))
            guard sqlite3_step(statement) == SQLITE_DONE else { throw DatabaseError.stepFailed(String(cString: sqlite3_errmsg(db))) }
            guard sqlite3_changes(db) == 1 else {
                try execute(sql: "ROLLBACK;")
                return false
            }
            if let authorization {
                try authorization.whileOpen {
                    try Task.checkCancellation()
                    guard current.deadlineAt > Date().timeIntervalSince1970 else { throw CancellationError() }
                    try execute(sql: "COMMIT;")
                }
            } else {
                try execute(sql: "COMMIT;")
            }
            return true
        } catch {
            try? execute(sql: "ROLLBACK;")
            throw error
        }
    }

    public func hasNativeEventWaitDispatchClaim(id: String) throws -> Bool {
        guard let db else { throw DatabaseError.openFailed("Database connection closed") }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT 1 FROM native_event_wait_dispatches WHERE wait_id = ?1;", -1, &statement, nil) == SQLITE_OK else {
            throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_text(statement, 1, (id as NSString).utf8String, -1, SQLITE_TRANSIENT)
        let result = sqlite3_step(statement)
        guard result == SQLITE_ROW || result == SQLITE_DONE else {
            throw DatabaseError.stepFailed(String(cString: sqlite3_errmsg(db)))
        }
        return result == SQLITE_ROW
    }

    public func replaceNativeEventWaitSnapshot(_ waits: [NativeEventWait]) throws {
        try replaceNativeEventWaitSnapshot(waits, requiringRegisteredBots: false)
    }

    func replaceNativeEventWaitSnapshot(_ waits: [NativeEventWait], requiringRegisteredBots: Bool) throws {
        guard waits.count <= 150, Set(waits.map(\.id)).count == waits.count else {
            throw DatabaseError.executionFailed("Native event wait snapshot exceeds the 150 wait storage limit")
        }
        try execute(sql: "BEGIN IMMEDIATE TRANSACTION;")
        do {
            let existing = Dictionary(uniqueKeysWithValues: try loadNativeEventWaits().map { ($0.id, $0) })
            var reconciled: [String: NativeEventWait] = [:]
            let active: [NativeEventWaitStatus] = [.pending, .ready, .dispatching]
            let settled: [NativeEventWaitStatus] = [.held, .completed, .cancelled, .expired]
            let final: [NativeEventWaitStatus] = [.completed, .cancelled, .expired]
            for incoming in waits {
                if let previous = existing[incoming.id] {
                    var resumesUnclaimedAdmission = false
                    if previous.status == .held, previous.admissionHold != nil,
                       incoming.status == .pending, incoming.revision > previous.revision {
                        resumesUnclaimedAdmission = try !hasNativeEventWaitDispatchClaim(id: incoming.id)
                    }
                    if incoming.revision < previous.revision ||
                        (active.contains(incoming.status) && (previous.status == .accepted || settled.contains(previous.status)) && !resumesUnclaimedAdmission) ||
                        (incoming.revision == previous.revision && final.contains(previous.status) && !final.contains(incoming.status)) {
                        reconciled[incoming.id] = previous
                        continue
                    }
                }
                reconciled[incoming.id] = incoming
            }
            for previous in existing.values where previous.status == .accepted && reconciled[previous.id] == nil {
                reconciled[previous.id] = previous
            }
            // Live registry saves can carry a snapshot captured before a bot's
            // deletion committed.  Check ownership under the same SQLite write lock.
            if requiringRegisteredBots {
                reconciled = try reconciled.filter { try containsBot(id: $0.value.botId) }
            }
            guard reconciled.count <= 150 else { throw DatabaseError.executionFailed("Merged native event wait snapshot exceeds the 150 wait storage limit") }
            try execute(sql: "DELETE FROM native_event_waits;")
            for wait in reconciled.values {
                try saveNativeEventWait(wait)
            }
            try execute(sql: "COMMIT;")
        } catch {
            try? execute(sql: "ROLLBACK;")
            throw error
        }
    }

    // MARK: - Webhook Deliveries

    public func recordWebhookDelivery(_ delivery: WebhookDeliveryRecord) throws {
        guard let db = db else { throw DatabaseError.openFailed("Database connection closed") }
        let sql = """
        INSERT OR REPLACE INTO webhook_deliveries (id, webhook_id, bot_id, status_code, delivered_at, payload, response)
        VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7);
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }

        sqlite3_bind_text(stmt, 1, (delivery.id as NSString).utf8String, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 2, (delivery.webhookId as NSString).utf8String, -1, SQLITE_TRANSIENT)
        if let botId = delivery.botId {
            sqlite3_bind_text(stmt, 3, (botId as NSString).utf8String, -1, SQLITE_TRANSIENT)
        } else {
            sqlite3_bind_null(stmt, 3)
        }
        if let code = delivery.statusCode {
            sqlite3_bind_int(stmt, 4, Int32(code))
        } else {
            sqlite3_bind_null(stmt, 4)
        }
        sqlite3_bind_double(stmt, 5, delivery.deliveredAt)
        if let payload = delivery.payload {
            sqlite3_bind_text(stmt, 6, (payload as NSString).utf8String, -1, SQLITE_TRANSIENT)
        } else {
            sqlite3_bind_null(stmt, 6)
        }
        if let response = delivery.response {
            sqlite3_bind_text(stmt, 7, (response as NSString).utf8String, -1, SQLITE_TRANSIENT)
        } else {
            sqlite3_bind_null(stmt, 7)
        }

        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw DatabaseError.stepFailed(String(cString: sqlite3_errmsg(db)))
        }
    }

    // MARK: - Routine Request Receipts

    /// Records a durable commit receipt for a routine request.
    ///
    /// The receipt is the idempotency key that lets a routine request be
    /// confirmed again after a crash without applying its change twice, so it
    /// is keyed on the request id and replaced when the same request is
    /// recorded again.
    public func recordRoutineRequestReceipt(_ receipt: RoutineRequestReceiptRecord) throws {
        guard let db = db else { throw DatabaseError.openFailed("Database connection closed") }
        let sql = """
        INSERT OR REPLACE INTO routine_request_receipts
            (request_id, message_id, bot_id, thread_id, action, fingerprint_version, fingerprint, result_id, applied_at)
        VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9);
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }

        sqlite3_bind_text(stmt, 1, (receipt.requestId as NSString).utf8String, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 2, (receipt.messageId as NSString).utf8String, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 3, (receipt.botId as NSString).utf8String, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 4, (receipt.threadId as NSString).utf8String, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 5, (receipt.action as NSString).utf8String, -1, SQLITE_TRANSIENT)
        sqlite3_bind_int(stmt, 6, Int32(receipt.fingerprintVersion))
        sqlite3_bind_text(stmt, 7, (receipt.fingerprint as NSString).utf8String, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 8, (receipt.resultId as NSString).utf8String, -1, SQLITE_TRANSIENT)
        sqlite3_bind_double(stmt, 9, receipt.appliedAt)

        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw DatabaseError.stepFailed(String(cString: sqlite3_errmsg(db)))
        }
    }

    /// Every routine-request receipt, oldest first.
    public func loadRoutineRequestReceipts() throws -> [RoutineRequestReceiptRecord] {
        guard let db = db else { throw DatabaseError.openFailed("Database connection closed") }
        let sql = """
        SELECT request_id, message_id, bot_id, thread_id, action, fingerprint_version, fingerprint, result_id, applied_at
        FROM routine_request_receipts
        ORDER BY applied_at ASC, request_id ASC;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }

        var receipts: [RoutineRequestReceiptRecord] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            receipts.append(RoutineRequestReceiptRecord(
                requestId: String(cString: sqlite3_column_text(stmt, 0)),
                messageId: String(cString: sqlite3_column_text(stmt, 1)),
                botId: String(cString: sqlite3_column_text(stmt, 2)),
                threadId: String(cString: sqlite3_column_text(stmt, 3)),
                action: String(cString: sqlite3_column_text(stmt, 4)),
                fingerprintVersion: Int(sqlite3_column_int64(stmt, 5)),
                fingerprint: String(cString: sqlite3_column_text(stmt, 6)),
                resultId: String(cString: sqlite3_column_text(stmt, 7)),
                appliedAt: sqlite3_column_double(stmt, 8)
            ))
        }
        return receipts
    }

    /// How many routine-request receipts the store holds.
    public func countRoutineRequestReceipts() throws -> Int {
        try countRows(inTable: "routine_request_receipts")
    }

    public func loadWebhookDeliveries(forWebhook webhookId: String, limit: Int = 50) throws -> [WebhookDeliveryRecord] {
        guard let db = db else { throw DatabaseError.openFailed("Database connection closed") }
        let sql = "SELECT id, webhook_id, bot_id, status_code, delivered_at, payload, response FROM webhook_deliveries WHERE webhook_id = ?1 ORDER BY delivered_at DESC LIMIT ?2;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }

        sqlite3_bind_text(stmt, 1, (webhookId as NSString).utf8String, -1, SQLITE_TRANSIENT)
        sqlite3_bind_int(stmt, 2, Int32(limit))

        var results: [WebhookDeliveryRecord] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let id = String(cString: sqlite3_column_text(stmt, 0))
            let webhookId = String(cString: sqlite3_column_text(stmt, 1))
            let botId = sqlite3_column_type(stmt, 2) != SQLITE_NULL ? String(cString: sqlite3_column_text(stmt, 2)) : nil
            let statusCode = sqlite3_column_type(stmt, 3) != SQLITE_NULL ? Int(sqlite3_column_int(stmt, 3)) : nil
            let deliveredAt = sqlite3_column_double(stmt, 4)
            let payload = sqlite3_column_type(stmt, 5) != SQLITE_NULL ? String(cString: sqlite3_column_text(stmt, 5)) : nil
            let response = sqlite3_column_type(stmt, 6) != SQLITE_NULL ? String(cString: sqlite3_column_text(stmt, 6)) : nil

            results.append(WebhookDeliveryRecord(
                id: id,
                webhookId: webhookId,
                botId: botId,
                statusCode: statusCode,
                deliveredAt: deliveredAt,
                payload: payload,
                response: response
            ))
        }
        return results
    }

    // MARK: - Bot, Routine & Webhook Definition Tables

    public func upsertBot(_ bot: StoredBotRecord) throws {
        guard let db = db else { throw DatabaseError.openFailed("Database connection closed") }
        let sql = """
        INSERT INTO bots (id, name, thread_id, created_at, snoozed_until, raw_json)
        VALUES (?1, ?2, ?3, ?4, ?5, ?6)
        ON CONFLICT(id) DO UPDATE SET
            name = excluded.name,
            thread_id = excluded.thread_id,
            created_at = excluded.created_at,
            snoozed_until = excluded.snoozed_until,
            raw_json = excluded.raw_json;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }

        sqlite3_bind_text(stmt, 1, (bot.id as NSString).utf8String, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 2, (bot.name as NSString).utf8String, -1, SQLITE_TRANSIENT)
        if let threadId = bot.threadId {
            sqlite3_bind_text(stmt, 3, (threadId as NSString).utf8String, -1, SQLITE_TRANSIENT)
        } else {
            sqlite3_bind_null(stmt, 3)
        }
        sqlite3_bind_double(stmt, 4, bot.createdAt)
        if let snoozedUntil = bot.snoozedUntil {
            sqlite3_bind_double(stmt, 5, snoozedUntil)
        } else {
            sqlite3_bind_null(stmt, 5)
        }
        sqlite3_bind_text(stmt, 6, (bot.rawJSON as NSString).utf8String, -1, SQLITE_TRANSIENT)

        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw DatabaseError.stepFailed(String(cString: sqlite3_errmsg(db)))
        }
    }

    /// Writes a room, replacing the one with the same id.
    public func upsertRoom(_ room: StoredRoomRecord) throws {
        guard let db = db else { throw DatabaseError.openFailed("Database connection closed") }
        let sql = """
        INSERT INTO rooms (id, name, thread_id, created_at, raw_json)
        VALUES (?1, ?2, ?3, ?4, ?5)
        ON CONFLICT(id) DO UPDATE SET
            name = excluded.name,
            thread_id = excluded.thread_id,
            created_at = excluded.created_at,
            raw_json = excluded.raw_json;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }

        sqlite3_bind_text(stmt, 1, (room.id as NSString).utf8String, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 2, (room.name as NSString).utf8String, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 3, (room.threadId as NSString).utf8String, -1, SQLITE_TRANSIENT)
        sqlite3_bind_double(stmt, 4, room.createdAt)
        sqlite3_bind_text(stmt, 5, (room.rawJSON as NSString).utf8String, -1, SQLITE_TRANSIENT)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw DatabaseError.stepFailed(String(cString: sqlite3_errmsg(db)))
        }
    }

    /// The stored rooms, oldest first.
    public func loadRooms() throws -> [StoredRoomRecord] {
        guard let db = db else { throw DatabaseError.openFailed("Database connection closed") }
        let sql = "SELECT id, name, thread_id, created_at, raw_json FROM rooms ORDER BY created_at ASC, id ASC;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }

        var results: [StoredRoomRecord] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let id = String(cString: sqlite3_column_text(stmt, 0))
            let name = String(cString: sqlite3_column_text(stmt, 1))
            let threadId = String(cString: sqlite3_column_text(stmt, 2))
            let createdAt = sqlite3_column_double(stmt, 3)
            let rawJSON = String(cString: sqlite3_column_text(stmt, 4))
            results.append(StoredRoomRecord(
                id: id, name: name, threadId: threadId, createdAt: createdAt, rawJSON: rawJSON
            ))
        }
        return results
    }

    /// One room from the new `rooms` store by id, decoded from its stored
    /// JSON, or nil when no such room is stored there.
    public func loadRoom(id: String) throws -> Room? {
        guard let db = db else { throw DatabaseError.openFailed("Database connection closed") }
        let sql = "SELECT raw_json FROM rooms WHERE id = ?1;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, (id as NSString).utf8String, -1, SQLITE_TRANSIENT)

        switch sqlite3_step(stmt) {
        case SQLITE_ROW:
            guard let rawJSON = sqlite3_column_text(stmt, 0) else { return nil }
            return try? JSONDecoder().decode(Room.self, from: Data(String(cString: rawJSON).utf8))
        case SQLITE_DONE:
            return nil
        default:
            throw DatabaseError.stepFailed(String(cString: sqlite3_errmsg(db)))
        }
    }

    func loadLegacyRoom(id: String) throws -> Room? {
        guard !id.isEmpty, !id.utf8.contains(0) else { return nil }
        guard let db else { throw DatabaseError.openFailed("Database connection closed") }
        let sql = """
            SELECT thread_id, raw_json FROM rooms WHERE id = ?1
            AND NOT EXISTS (
                SELECT 1 FROM native_rooms WHERE native_rooms.id = rooms.id OR native_rooms.thread_id = rooms.thread_id
            );
            """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, (id as NSString).utf8String, -1, SQLITE_TRANSIENT)

        switch sqlite3_step(stmt) {
        case SQLITE_ROW:
            guard let threadID = sqlite3_column_text(stmt, 0), let rawJSON = sqlite3_column_text(stmt, 1),
                  let room = try? JSONDecoder().decode(Room.self, from: Data(String(cString: rawJSON).utf8)),
                  room.id.utf8.elementsEqual(id.utf8),
                  room.threadId.utf8.elementsEqual(String(cString: threadID).utf8) else { return nil }
            return room
        case SQLITE_DONE:
            return nil
        default:
            throw DatabaseError.stepFailed(String(cString: sqlite3_errmsg(db)))
        }
    }

    public func loadBots() throws -> [StoredBotRecord] {
        guard let db = db else { throw DatabaseError.openFailed("Database connection closed") }
        let sql = "SELECT id, name, thread_id, created_at, snoozed_until, raw_json FROM bots ORDER BY created_at ASC, id ASC;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }

        var results: [StoredBotRecord] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            results.append(storedBot(from: stmt))
        }
        return results
    }

    func loadBot(id: String) throws -> StoredBotRecord? {
        guard !id.isEmpty, !id.utf8.contains(0) else { return nil }
        guard let db else { throw DatabaseError.openFailed("Database connection closed") }
        let sql = "SELECT id, name, thread_id, created_at, snoozed_until, raw_json FROM bots WHERE id = ?1;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, (id as NSString).utf8String, -1, SQLITE_TRANSIENT)
        switch sqlite3_step(stmt) {
        case SQLITE_ROW: return storedBot(from: stmt)
        case SQLITE_DONE: return nil
        default: throw DatabaseError.stepFailed(String(cString: sqlite3_errmsg(db)))
        }
    }

    #if os(macOS)
    private func localMemoryFiles(for bot: Bot) throws -> NativeBotMemoryFiles {
        guard databasePath.hasPrefix("/"),
              let current = try loadBot(id: bot.id), current.id.utf8.elementsEqual(bot.id.utf8),
              current.threadId?.utf8.elementsEqual(bot.threadId.utf8) == true,
              let saved = try? JSONDecoder().decode(Bot.self, from: Data(current.rawJSON.utf8)),
              saved.id.utf8.elementsEqual(bot.id.utf8), saved.threadId.utf8.elementsEqual(bot.threadId.utf8),
              saved.createdAt == bot.createdAt, saved.hidden != true, saved.off != true else {
            throw NativeBotMemoryError.changed
        }
        try requireWritableDesktopThread(botId: bot.id, threadId: bot.threadId)
        return NativeBotMemoryFiles(dataDirectory: URL(fileURLWithPath: databasePath).deletingLastPathComponent(),
                                    botID: bot.id, threadID: bot.threadId)
    }

    public func readBotMemory(for bot: Bot) throws -> NativeBotMemorySnapshot {
        try localMemoryFiles(for: bot).read()
    }

    public func saveBotMemory(for bot: Bot, original: NativeBotMemorySnapshot, text: String) throws -> NativeBotMemorySnapshot {
        try localMemoryFiles(for: bot).save(original: original, text: text)
    }

    public func readBotMemoryTopic(for bot: Bot, snapshot: NativeBotMemorySnapshot, topic: NativeBotMemoryTopic) throws -> String {
        try localMemoryFiles(for: bot).readTopic(snapshot: snapshot, topic: topic)
    }
    #endif

    /// Resolve the exact native thread and read the bot's stored archive
    /// stamp before accepting an attachment or dispatching a turn.
    func requireWritableDesktopThread(botId: String, threadId: String) throws {
        let notOwned = NativeDesktopChatError.threadNotOwned(threadId: threadId)
        guard !threadId.isEmpty, !botId.isEmpty, !threadId.utf8.contains(0), !botId.utf8.contains(0),
              let thread = try loadThread(id: threadId), thread.id.utf8.elementsEqual(threadId.utf8),
              thread.botId?.utf8.elementsEqual(botId.utf8) == true else {
            throw notOwned
        }
        guard let record = try loadBot(id: botId) else { return }
        guard record.id.utf8.elementsEqual(botId.utf8),
              let metadata = try? JSONDecoder().decode(DesktopThreadArchiveMetadata.self, from: Data(record.rawJSON.utf8)),
              metadata.id?.utf8.elementsEqual(botId.utf8) != false else {
            throw notOwned
        }
        if let storedMain = record.threadId, let declaredMain = metadata.threadId,
           !storedMain.utf8.elementsEqual(declaredMain.utf8) {
            throw notOwned
        }
        if let mainThreadId = metadata.threadId ?? record.threadId {
            guard !mainThreadId.isEmpty, !mainThreadId.utf8.contains(0) else { throw notOwned }
            if !mainThreadId.utf8.elementsEqual(threadId.utf8), let main = try loadThread(id: mainThreadId),
               main.botId?.utf8.elementsEqual(botId.utf8) != true {
                throw notOwned
            }
        }
        let tasks = metadata.tasks ?? []
        guard tasks.allSatisfy({ !$0.threadId.isEmpty && !$0.threadId.utf8.contains(0) }) else { throw notOwned }
        if metadata.hidden == true || tasks.contains(where: { $0.threadId.utf8.elementsEqual(threadId.utf8) && $0.archivedAt != nil }) {
            throw NativeDesktopChatError.threadArchived(threadId: threadId)
        }
    }

    /// Old rows can omit bot and task display metadata. The thread and bot
    /// table still establish ownership, and an identity present in JSON must
    /// agree with them.
    private struct DesktopThreadArchiveMetadata: Decodable {
        struct Task: Decodable {
            let threadId: String
            let archivedAt: Double?
        }

        private enum CodingKeys: String, CodingKey { case id, threadId, tasks, hidden }

        let hidden: Bool?
        let id: String?
        let threadId: String?
        let tasks: [Task]?

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            id = container.contains(.id) ? try container.decode(String.self, forKey: .id) : nil
            threadId = try container.decodeIfPresent(String.self, forKey: .threadId)
            hidden = try container.decodeIfPresent(Bool.self, forKey: .hidden)
            tasks = try container.decodeIfPresent([Task].self, forKey: .tasks)
        }
    }

    private func storedBot(from stmt: OpaquePointer?) -> StoredBotRecord {
        let id = String(cString: sqlite3_column_text(stmt, 0))
        let name = String(cString: sqlite3_column_text(stmt, 1))
        let threadId = sqlite3_column_type(stmt, 2) != SQLITE_NULL ? String(cString: sqlite3_column_text(stmt, 2)) : nil
        let createdAt = sqlite3_column_double(stmt, 3)
        let snoozedUntil = sqlite3_column_type(stmt, 4) != SQLITE_NULL ? sqlite3_column_double(stmt, 4) : nil
        let rawJSON = String(cString: sqlite3_column_text(stmt, 5))
        return StoredBotRecord(
            id: id, name: name, threadId: threadId, createdAt: createdAt, snoozedUntil: snoozedUntil, rawJSON: rawJSON
        )
    }

    public func upsertRoutine(_ routine: StoredRoutineRecord) throws {
        guard let db = db else { throw DatabaseError.openFailed("Database connection closed") }
        let sql = """
        INSERT INTO routines (id, name, bot_id, schedule, enabled, created_at, updated_at, raw_json)
        VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)
        ON CONFLICT(id) DO UPDATE SET
            name = excluded.name,
            bot_id = excluded.bot_id,
            schedule = excluded.schedule,
            enabled = excluded.enabled,
            created_at = excluded.created_at,
            updated_at = excluded.updated_at,
            raw_json = excluded.raw_json;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }

        sqlite3_bind_text(stmt, 1, (routine.id as NSString).utf8String, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 2, (routine.name as NSString).utf8String, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 3, (routine.botId as NSString).utf8String, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 4, (routine.schedule as NSString).utf8String, -1, SQLITE_TRANSIENT)
        sqlite3_bind_int(stmt, 5, routine.enabled ? 1 : 0)
        sqlite3_bind_double(stmt, 6, routine.createdAt)
        sqlite3_bind_double(stmt, 7, routine.updatedAt)
        sqlite3_bind_text(stmt, 8, (routine.rawJSON as NSString).utf8String, -1, SQLITE_TRANSIENT)

        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw DatabaseError.stepFailed(String(cString: sqlite3_errmsg(db)))
        }
    }

    public func loadRoutines() throws -> [StoredRoutineRecord] {
        guard let db = db else { throw DatabaseError.openFailed("Database connection closed") }
        let sql = "SELECT id, name, bot_id, schedule, enabled, created_at, updated_at, raw_json FROM routines ORDER BY created_at ASC, id ASC;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }

        var results: [StoredRoutineRecord] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let id = String(cString: sqlite3_column_text(stmt, 0))
            let name = String(cString: sqlite3_column_text(stmt, 1))
            let botId = String(cString: sqlite3_column_text(stmt, 2))
            let schedule = String(cString: sqlite3_column_text(stmt, 3))
            let enabled = sqlite3_column_int(stmt, 4) != 0
            let createdAt = sqlite3_column_double(stmt, 5)
            let updatedAt = sqlite3_column_double(stmt, 6)
            let rawJSON = String(cString: sqlite3_column_text(stmt, 7))
            results.append(StoredRoutineRecord(
                id: id,
                name: name,
                botId: botId,
                schedule: schedule,
                enabled: enabled,
                createdAt: createdAt,
                updatedAt: updatedAt,
                rawJSON: rawJSON
            ))
        }
        return results
    }

    public func upsertWebhook(_ webhook: StoredWebhookRecord) throws {
        guard let db = db else { throw DatabaseError.openFailed("Database connection closed") }
        let sql = """
        INSERT INTO webhooks (id, endpoint_id, name, bot_id, enabled, created_at, updated_at, raw_json)
        VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)
        ON CONFLICT(id) DO UPDATE SET
            endpoint_id = excluded.endpoint_id,
            name = excluded.name,
            bot_id = excluded.bot_id,
            enabled = excluded.enabled,
            created_at = excluded.created_at,
            updated_at = excluded.updated_at,
            raw_json = excluded.raw_json;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }

        sqlite3_bind_text(stmt, 1, (webhook.id as NSString).utf8String, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 2, (webhook.endpointId as NSString).utf8String, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 3, (webhook.name as NSString).utf8String, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 4, (webhook.botId as NSString).utf8String, -1, SQLITE_TRANSIENT)
        sqlite3_bind_int(stmt, 5, webhook.enabled ? 1 : 0)
        sqlite3_bind_double(stmt, 6, webhook.createdAt)
        sqlite3_bind_double(stmt, 7, webhook.updatedAt)
        sqlite3_bind_text(stmt, 8, (webhook.rawJSON as NSString).utf8String, -1, SQLITE_TRANSIENT)

        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw DatabaseError.stepFailed(String(cString: sqlite3_errmsg(db)))
        }
    }

    public func loadSavedWebhookSummaries() throws -> [MacSavedWebhookSummary] {
        guard let db else { throw DatabaseError.openFailed("Database connection closed") }
        let sql = "SELECT id, name, bot_id, enabled FROM webhooks ORDER BY created_at ASC, id ASC;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }

        var rows: [MacSavedWebhookSummary] = []
        var step = sqlite3_step(stmt)
        while step == SQLITE_ROW {
            rows.append(MacSavedWebhookSummary(
                id: String(cString: sqlite3_column_text(stmt, 0)),
                name: String(cString: sqlite3_column_text(stmt, 1)),
                botId: String(cString: sqlite3_column_text(stmt, 2)),
                savedEnabled: sqlite3_column_int(stmt, 3) != 0
            ))
            step = sqlite3_step(stmt)
        }
        guard step == SQLITE_DONE else { throw DatabaseError.stepFailed(String(cString: sqlite3_errmsg(db))) }
        return rows
    }

    public func loadWebhooks() throws -> [StoredWebhookRecord] {
        guard let db = db else { throw DatabaseError.openFailed("Database connection closed") }
        let sql = "SELECT id, endpoint_id, name, bot_id, enabled, created_at, updated_at, raw_json FROM webhooks ORDER BY created_at ASC, id ASC;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }

        var results: [StoredWebhookRecord] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let id = String(cString: sqlite3_column_text(stmt, 0))
            let endpointId = String(cString: sqlite3_column_text(stmt, 1))
            let name = String(cString: sqlite3_column_text(stmt, 2))
            let botId = String(cString: sqlite3_column_text(stmt, 3))
            let enabled = sqlite3_column_int(stmt, 4) != 0
            let createdAt = sqlite3_column_double(stmt, 5)
            let updatedAt = sqlite3_column_double(stmt, 6)
            let rawJSON = String(cString: sqlite3_column_text(stmt, 7))
            results.append(StoredWebhookRecord(
                id: id,
                endpointId: endpointId,
                name: name,
                botId: botId,
                enabled: enabled,
                createdAt: createdAt,
                updatedAt: updatedAt,
                rawJSON: rawJSON
            ))
        }
        return results
    }

    // MARK: - Contract Aliases, Batch Import & Parity Queries

    public func save(_ message: MessageRecord) throws {
        try insertMessage(message)
    }

    public func loadThread(id: String) throws -> ThreadRecord? {
        guard let db = db else { throw DatabaseError.openFailed("Database connection closed") }
        let sql = "SELECT id, title, bot_id, created_at, updated_at FROM threads WHERE id = ?1 LIMIT 1;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }

        sqlite3_bind_text(stmt, 1, (id as NSString).utf8String, -1, SQLITE_TRANSIENT)
        switch sqlite3_step(stmt) {
        case SQLITE_ROW: break
        case SQLITE_DONE: return nil
        default: throw DatabaseError.stepFailed(String(cString: sqlite3_errmsg(db)))
        }

        let threadId = String(cString: sqlite3_column_text(stmt, 0))
        let title = String(cString: sqlite3_column_text(stmt, 1))
        let botId = sqlite3_column_type(stmt, 2) != SQLITE_NULL ? String(cString: sqlite3_column_text(stmt, 2)) : nil
        let createdAt = sqlite3_column_double(stmt, 3)
        let updatedAt = sqlite3_column_double(stmt, 4)
        return ThreadRecord(id: threadId, title: title, botId: botId, createdAt: createdAt, updatedAt: updatedAt)
    }

    /// Inserts or updates a batch of messages inside a single transaction.
    /// When `skipIdentical` is true, rows already in `messages` with identical fields
    /// are ignored (`WHERE` guard on `DO UPDATE`) so an idempotent rerun writes 0 rows
    /// and returns `0`.
    @discardableResult
    public func insertMessagesBatch(_ messages: [MessageRecord], skipIdentical: Bool = true) throws -> Int {
        guard let db = db else { throw DatabaseError.openFailed("Database connection closed") }
        guard !messages.isEmpty else { return 0 }

        try execute(sql: "BEGIN IMMEDIATE TRANSACTION;")
        do {
            let sql = skipIdentical
                ? """
                INSERT INTO messages (id, thread_id, role, kind, content, created_at, model, active_leaf_id, metadata_json)
                VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9)
                ON CONFLICT(id) DO UPDATE SET
                    thread_id = excluded.thread_id,
                    role = excluded.role,
                    kind = excluded.kind,
                    content = excluded.content,
                    created_at = excluded.created_at,
                    model = excluded.model,
                    active_leaf_id = excluded.active_leaf_id,
                    metadata_json = excluded.metadata_json
                WHERE messages.thread_id = excluded.thread_id
                   AND (messages.role IS NOT excluded.role
                   OR messages.kind IS NOT excluded.kind
                   OR messages.content IS NOT excluded.content
                   OR messages.created_at IS NOT excluded.created_at
                   OR messages.model IS NOT excluded.model
                   OR messages.active_leaf_id IS NOT excluded.active_leaf_id
                   OR messages.metadata_json IS NOT excluded.metadata_json);
                """
                : """
                INSERT INTO messages (id, thread_id, role, kind, content, created_at, model, active_leaf_id, metadata_json)
                VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9)
                ON CONFLICT(id) DO UPDATE SET
                    thread_id = excluded.thread_id,
                    role = excluded.role,
                    kind = excluded.kind,
                    content = excluded.content,
                    created_at = excluded.created_at,
                    model = excluded.model,
                    active_leaf_id = excluded.active_leaf_id,
                    metadata_json = excluded.metadata_json
                WHERE messages.thread_id = excluded.thread_id;
                """

            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
                throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
            }
            defer { sqlite3_finalize(stmt) }

            // The ownership probe is prepared once for the whole batch.  A
            // resumed or idempotent import skips every row it already wrote,
            // so one statement per row would double the statement traffic of
            // the import for no reason.
            var ownershipStmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, "SELECT thread_id FROM messages WHERE id = ?1 LIMIT 1;", -1, &ownershipStmt, nil) == SQLITE_OK else {
                throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
            }
            guard let preparedOwnershipStmt = ownershipStmt else {
                throw DatabaseError.prepareFailed("Ownership statement was not prepared")
            }
            defer { sqlite3_finalize(ownershipStmt) }

            var changedCount = 0
            for message in messages {
                sqlite3_reset(stmt)
                sqlite3_clear_bindings(stmt)

                sqlite3_bind_text(stmt, 1, (message.id as NSString).utf8String, -1, SQLITE_TRANSIENT)
                sqlite3_bind_text(stmt, 2, (message.threadId as NSString).utf8String, -1, SQLITE_TRANSIENT)
                sqlite3_bind_text(stmt, 3, (message.role as NSString).utf8String, -1, SQLITE_TRANSIENT)
                sqlite3_bind_text(stmt, 4, (message.kind as NSString).utf8String, -1, SQLITE_TRANSIENT)
                sqlite3_bind_text(stmt, 5, (message.content as NSString).utf8String, -1, SQLITE_TRANSIENT)
                sqlite3_bind_double(stmt, 6, message.createdAt)

                if let model = message.model {
                    sqlite3_bind_text(stmt, 7, (model as NSString).utf8String, -1, SQLITE_TRANSIENT)
                } else {
                    sqlite3_bind_null(stmt, 7)
                }

                if let leaf = message.activeLeafId {
                    sqlite3_bind_text(stmt, 8, (leaf as NSString).utf8String, -1, SQLITE_TRANSIENT)
                } else {
                    sqlite3_bind_null(stmt, 8)
                }

                if let metadata = message.metadataJSON {
                    sqlite3_bind_text(stmt, 9, (metadata as NSString).utf8String, -1, SQLITE_TRANSIENT)
                } else {
                    sqlite3_bind_null(stmt, 9)
                }

                guard sqlite3_step(stmt) == SQLITE_DONE else {
                    throw DatabaseError.stepFailed(String(cString: sqlite3_errmsg(db)))
                }
                let rowChanges = Int(sqlite3_changes(db))
                changedCount += rowChanges
                // A row that changed nothing was either already identical,
                // which is the idempotent skip this batch asked for, or it is
                // owned by another thread, which is refused.
                if rowChanges == 0 {
                    try throwIfOwnedByAnotherThread(message, using: preparedOwnershipStmt)
                }
            }

            try execute(sql: "COMMIT;")
            return changedCount
        } catch {
            try? execute(sql: "ROLLBACK;")
            throw error
        }
    }

    /// Throws when a message id is already owned by a different thread.
    ///
    /// `messages` is keyed on `id` while the legacy Node store keys a message
    /// on `(thread_id, id)`, so the same message id can exist in two threads
    /// in the source.  Writing the second one here would either drop a
    /// message or move it out of the thread that owns it, so it is refused
    /// with the two thread ids named.
    private func throwIfOwnedByAnotherThread(_ message: MessageRecord) throws {
        guard let db = db else { throw DatabaseError.openFailed("Database connection closed") }
        let sql = "SELECT thread_id FROM messages WHERE id = ?1 LIMIT 1;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }
        guard let preparedOwnershipStmt = stmt else {
            throw DatabaseError.prepareFailed("Ownership statement was not prepared")
        }
        try throwIfOwnedByAnotherThread(message, using: preparedOwnershipStmt)
    }

    /// Throws when a message id is already owned by a different thread.
    ///
    /// The probe reuses a statement the caller prepared once, so a batch that
    /// skips thousands of identical rows runs one prepared statement rather
    /// than one per row.
    private func throwIfOwnedByAnotherThread(_ message: MessageRecord, using ownershipStmt: OpaquePointer) throws {
        guard let existingThreadId = try threadIdOwningMessage(id: message.id, using: ownershipStmt),
              existingThreadId != message.threadId else {
            return
        }
        throw DatabaseError.messageThreadConflict(
            id: message.id,
            existingThreadId: existingThreadId,
            incomingThreadId: message.threadId
        )
    }

    /// The thread that currently holds a message id, if any.
    ///
    /// The statement is reused across calls, so it is reset and rebound before
    /// every probe.
    private func threadIdOwningMessage(id: String, using stmt: OpaquePointer) throws -> String? {
        sqlite3_reset(stmt)
        sqlite3_clear_bindings(stmt)
        sqlite3_bind_text(stmt, 1, (id as NSString).utf8String, -1, SQLITE_TRANSIENT)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        guard let cText = sqlite3_column_text(stmt, 0) else { return nil }
        return String(cString: cText)
    }

    /// The store's schema version, which SQLite bumps whenever the schema changes.
    ///
    /// Comparing it across two opens proves that the second open ran no DDL
    /// at all, which is what keeps a healthy store's launch path read-only.
    public func schemaVersion() throws -> Int {
        guard let value = try queryString(sql: "PRAGMA schema_version;") else { return 0 }
        return Int(value) ?? 0
    }

    /// How long the store waits for a lock held by another writer, in
    /// milliseconds.
    ///
    /// The connection sets a busy timeout so a concurrent writer turns an
    /// ordinary open into a wait instead of an immediate SQLITE_BUSY.
    public func busyTimeoutMilliseconds() throws -> Int {
        guard let value = try queryString(sql: "PRAGMA busy_timeout;") else { return 0 }
        return Int(value) ?? 0
    }

    /// The SQL text of every trigger this store carries, sorted by name.
    ///
    /// A test uses it to prove that the FTS triggers exist and carry the
    /// current bodies.
    public func triggerDefinitions() throws -> [String: String] {
        guard let db = db else { throw DatabaseError.openFailed("Database connection closed") }
        let sql = "SELECT name, COALESCE(sql, '') FROM sqlite_master WHERE type = 'trigger' ORDER BY name;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }

        var definitions: [String: String] = [:]
        while sqlite3_step(stmt) == SQLITE_ROW {
            definitions[String(cString: sqlite3_column_text(stmt, 0))] = String(cString: sqlite3_column_text(stmt, 1))
        }
        return definitions
    }

    public func countRows(inTable table: String) throws -> Int {
        guard let db = db else { throw DatabaseError.openFailed("Database connection closed") }
        let allowedTables: Set<String> = [
            "threads", "messages", "messages_fts",
            "routine_runs", "routine_request_receipts", "webhook_deliveries",
            "native_event_waits", "native_event_wait_dispatches", "bots", "routines", "webhooks"
        ]
        guard allowedTables.contains(table) else {
            throw DatabaseError.executionFailed("Disallowed table name in countRows: \(table)")
        }
        let sql = "SELECT COUNT(*) FROM \(table);"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else { return 0 }
        return Int(sqlite3_column_int64(stmt, 0))
    }

    public func countOrphanedMessages() throws -> Int {
        guard let db = db else { throw DatabaseError.openFailed("Database connection closed") }
        let sql = """
        SELECT COUNT(*)
        FROM messages m
        LEFT JOIN threads t ON m.thread_id = t.id
        WHERE t.id IS NULL;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else { return 0 }
        return Int(sqlite3_column_int64(stmt, 0))
    }

    public func messageCountsByThread() throws -> [String: Int] {
        guard let db = db else { throw DatabaseError.openFailed("Database connection closed") }
        let sql = "SELECT thread_id, COUNT(*) FROM messages GROUP BY thread_id;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }

        var counts: [String: Int] = [:]
        while sqlite3_step(stmt) == SQLITE_ROW {
            let threadId = String(cString: sqlite3_column_text(stmt, 0))
            let count = Int(sqlite3_column_int64(stmt, 1))
            counts[threadId] = count
        }
        return counts
    }

    public func streamMessageDigestElements(onRow: (String, String, String) -> Void) throws {
        guard let db = db else { throw DatabaseError.openFailed("Database connection closed") }
        let sql = "SELECT thread_id, id, content FROM messages ORDER BY thread_id ASC, id ASC;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }

        while sqlite3_step(stmt) == SQLITE_ROW {
            let threadId = String(cString: sqlite3_column_text(stmt, 0))
            let id = String(cString: sqlite3_column_text(stmt, 1))
            let content = String(cString: sqlite3_column_text(stmt, 2))
            onRow(threadId, id, content)
        }
    }

    /// Runs `PRAGMA wal_checkpoint(TRUNCATE)` so the `-wal` file is truncated back to 0 bytes
    /// once concurrent readers close, returning the resulting `-wal` file size in bytes.
    @discardableResult
    public func checkpointWALTruncate() throws -> UInt64 {
        try execute(sql: "PRAGMA wal_checkpoint(TRUNCATE);")
        return try currentWALSizeBytes()
    }

    /// A host releases its owner lease only after this checked checkpoint and explicit close succeed.
    public func checkpointAndClose() throws {
        guard let handle = db else { return }
        var logFrames: Int32 = 0
        var checkpointed: Int32 = 0
        guard sqlite3_wal_checkpoint_v2(handle, nil, SQLITE_CHECKPOINT_TRUNCATE, &logFrames, &checkpointed) == SQLITE_OK else {
            throw DatabaseError.executionFailed("Native host checkpoint did not complete")
        }
        guard sqlite3_close(handle) == SQLITE_OK else {
            throw DatabaseError.executionFailed("Native host database still has unfinished statements")
        }
        db = nil
    }

    /// Runs `PRAGMA wal_checkpoint(PASSIVE)` and returns the resulting `-wal`
    /// file size in bytes.
    ///
    /// A passive checkpoint copies the frames into the database without
    /// truncating the write-ahead log, so the returned size is the log's
    /// high-water mark.  A truncating checkpoint empties the file before it
    /// is measured, which is why the performance harness measures the log
    /// this way: the budget is about how much log a write burst produced,
    /// not about how much log is left after a checkpoint.
    @discardableResult
    public func checkpointWALPassive() throws -> UInt64 {
        try execute(sql: "PRAGMA wal_checkpoint(PASSIVE);")
        return try currentWALSizeBytes()
    }

    /// The current size of the `-wal` file in bytes, or 0 when there is none.
    public func currentWALSizeBytes() throws -> UInt64 {
        guard databasePath != ":memory:" else { return 0 }
        let walPath = databasePath + "-wal"
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: walPath),
              let size = attrs[.size] as? NSNumber else {
            return 0
        }
        return size.uint64Value
    }
}

extension DatabaseService {
    private static let unfinishedNativeMacSend = "state IN ('waiting', 'claimed', 'blocked', 'committed', 'interrupted')"

    func acquireNativeMacQueueLease() throws -> NativeMacQueueLease? {
        guard databasePath != ":memory:" else { return nil }
        return try NativeMacQueueLease(databaseURL: URL(fileURLWithPath: databasePath))
    }

    private func hasUnfinishedNativeMacSends(botId: String, threadId: String? = nil) throws -> Bool {
        let scope = threadId == nil ? "bot_id = ?" : "bot_id = ? AND thread_id = ?"
        let ids = [botId] + (threadId.map { [$0] } ?? [])
        return try withBoundTextStatement("""
            SELECT 1 FROM native_mac_send_queue
            WHERE \(scope) AND \(Self.unfinishedNativeMacSend) LIMIT 1;
            """, ids) { statement in
            switch sqlite3_step(statement) {
            case SQLITE_ROW: return true
            case SQLITE_DONE: return false
            default: throw DatabaseError.stepFailed("Could not check the Mac message queue")
            }
        }
    }

    func nativeMacQueueAttachmentStore() -> NativeMacChatAttachmentStore? {
        guard databasePath != ":memory:" else { return nil }
        let directory = URL(fileURLWithPath: databasePath).deletingLastPathComponent()
        return NativeMacChatAttachmentStore(directory: directory.appendingPathComponent("attachments", isDirectory: true))
    }

    func enqueueNativeMacSend(
        submissionID: UUID, botId: String, threadId: String, text: String,
        prompt: String, attachmentCount: Int, digest: String, authorization: NativeMacQueueAuthorization? = nil
    ) throws -> (row: NativeMacQueueRecord, inserted: Bool) {
        try nativeMacQueueTransaction(authorization: authorization) {
            let id = NativeMacQueuedSend.messageID(for: submissionID)
            if let prior = try loadNativeMacQueue(id: id) { return (prior, false) }
            try requireWritableDesktopThread(botId: botId, threadId: threadId)
            guard try containsBot(id: botId), try loadMessage(id: id) == nil else { throw NativeMacQueueError.conflict }
            let capacity = try nativeMacQueueCapacity()
            guard capacity.count < Int64(NativeMacSendQueue.countLimit),
                  capacity.bytes + Int64(prompt.utf8.count) <= Int64(NativeMacSendQueue.byteLimit) else {
                throw NativeMacQueueError.full
            }
            let at = Date().timeIntervalSince1970 * 1000
            _ = try changeNativeMacQueue("""
                INSERT INTO native_mac_send_queue
                    (id, submission_id, bot_id, thread_id, draft, prompt, digest, attachment_count, enqueued_at, state)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, 'waiting');
                """, [id, submissionID.uuidString, botId, threadId, text, prompt, digest, String(attachmentCount), String(at)])
            guard let saved = try loadNativeMacQueue(id: id) else { throw DatabaseError.notFound }
            return (saved, true)
        }
    }

    func loadNativeMacQueue(id: String) throws -> NativeMacQueueRecord? {
        try readNativeMacQueue(where: "id = ?", values: [id]).first
    }

    func editNativeMacSend(
        _ expected: NativeMacQueueRecord, text: String, prompt: String, authorization: NativeMacQueueAuthorization
    ) throws -> Bool {
        try nativeMacQueueTransaction(authorization: authorization) {
            let shown = expected.entry
            guard let current = try loadNativeMacQueue(id: shown.id),
                  current.entry.matchesWaiting(shown),
                  current.prompt.utf8.elementsEqual(expected.prompt.utf8), current.digest == expected.digest,
                  shown.revision < Int64.max, try loadMessage(id: shown.id) == nil else { return false }
            try requireWritableDesktopThread(botId: shown.botId, threadId: shown.threadId)
            let capacity = try nativeMacQueueCapacity(excluding: shown.id)
            guard capacity.bytes + Int64(prompt.utf8.count) <= Int64(NativeMacSendQueue.byteLimit) else {
                throw NativeMacQueueError.full
            }
            return try changeNativeMacQueue("""
                UPDATE native_mac_send_queue SET draft = ?, prompt = ?, revision = revision + 1
                WHERE id = ? AND state = 'waiting' AND revision = ?
                    AND CAST(draft AS BLOB) = CAST(? AS BLOB) AND CAST(prompt AS BLOB) = CAST(? AS BLOB);
                """, [text, prompt, shown.id, String(shown.revision), shown.text, expected.prompt]) == 1
        }
    }

    private func nativeMacQueueCapacity(excluding id: String = "") throws -> (count: Int64, bytes: Int64) {
        try withBoundTextStatement("""
            SELECT COUNT(*), COALESCE(SUM(length(CAST(prompt AS BLOB))), 0)
            FROM native_mac_send_queue WHERE \(Self.unfinishedNativeMacSend) AND id <> ?;
            """, [id]) { statement in
            guard sqlite3_step(statement) == SQLITE_ROW else {
                throw DatabaseError.stepFailed("Could not check the Mac message queue")
            }
            return (sqlite3_column_int64(statement, 0), sqlite3_column_int64(statement, 1))
        }
    }

    func pendingNativeMacQueue() throws -> [NativeMacQueueRecord] {
        try readNativeMacQueue(where: Self.unfinishedNativeMacSend).map { record in
            let entry = record.entry
            guard entry.state == .committed || entry.state == .interrupted,
                  let receipt = try loadMessage(id: entry.id),
                  receipt.threadId.utf8.elementsEqual(entry.threadId.utf8), receipt.role == "user", receipt.kind == "text"
            else { return record }
            let reviewEntry = NativeMacQueuedSend(
                id: entry.id, submissionID: entry.submissionID, botId: entry.botId, threadId: entry.threadId,
                text: ChatAttachments.split(receipt.content).display, attachmentCount: entry.attachmentCount,
                at: entry.at, state: entry.state, failureMessage: entry.failureMessage, revision: entry.revision
            )
            return NativeMacQueueRecord(entry: reviewEntry, prompt: record.prompt, digest: record.digest, outcome: record.outcome)
        }
    }

    func recoverNativeMacQueue() throws -> [NativeMacQueueRecord] {
        try nativeMacQueueTransaction {
            // An uncertain claim is never automatically attempted on restart.
            _ = try changeNativeMacQueue("""
                UPDATE native_mac_send_queue SET state = 'blocked', failure = ?
                WHERE state = 'claimed';
                """, ["This Mac stopped while starting this message.\u{00A0} Retry or remove it from the queue."])
            _ = try changeNativeMacQueue("""
                UPDATE native_mac_send_queue SET state = 'interrupted', failure = ?
                WHERE state = 'committed';
                """, [NativeMacQueuedSend.interruptedCopy])
            return try pendingNativeMacQueue()
        }
    }

    func claimNativeMacSend(botId: String) throws -> NativeMacQueueRecord? {
        try nativeMacQueueTransaction {
            guard let next = try readNativeMacQueue(
                where: "bot_id = ? AND \(Self.unfinishedNativeMacSend)", values: [botId], limitOne: true
            ).first, next.entry.state == .waiting else { return nil }
            guard next.entry.revision < Int64.max else { throw NativeMacQueueError.conflict }
            let claimed = try changeNativeMacQueue(
                "UPDATE native_mac_send_queue SET state = 'claimed', revision = revision + 1 WHERE id = ? AND state = 'waiting';",
                [next.entry.id]
            )
            guard claimed == 1 else { throw NativeMacQueueError.conflict }
            return try loadNativeMacQueue(id: next.entry.id)
        }
    }

    func finishUncommittedNativeMacSend(id: String, failure: String?) throws {
        if let failure {
            _ = try changeNativeMacQueue(
                "UPDATE native_mac_send_queue SET state = 'blocked', failure = ? WHERE id = ? AND state = 'claimed';",
                [failure, id]
            )
        } else {
            _ = try changeNativeMacQueue(
                "UPDATE native_mac_send_queue SET state = 'waiting' WHERE id = ? AND state = 'claimed';", [id]
            )
        }
    }

    func settleNativeMacSend(id: String, outcome: NativeMacQueueOutcome) throws {
        let changed = try changeNativeMacQueue("""
            UPDATE native_mac_send_queue SET state = 'settled', outcome = ? WHERE id = ? AND state = 'committed';
            """, [outcome.rawValue, id])
        if changed == 1 { return }
        guard try loadNativeMacQueue(id: id)?.outcome == outcome else { throw NativeMacQueueError.conflict }
    }

    func acknowledgeNativeMacSend(botId: String, threadId: String, id: String, allowStalled: Bool) throws -> Bool {
        try nativeMacQueueTransaction {
            guard let record = try loadNativeMacQueue(id: id),
                  record.entry.botId.utf8.elementsEqual(botId.utf8), record.entry.threadId.utf8.elementsEqual(threadId.utf8),
                  record.entry.state == .interrupted || (allowStalled && record.entry.state == .committed)
            else { return false }
            return try changeNativeMacQueue("""
                UPDATE native_mac_send_queue
                SET state = 'settled', outcome = 'interrupted', failure = NULL
                WHERE id = ? AND state = ?;
                """, [id, record.entry.state.rawValue]) == 1
        }
    }

    func cancelNativeMacSend(
        botId: String, threadId: String, id: String, allowStalled: Bool = false
    ) throws -> NativeMacQueueRecord? {
        try nativeMacQueueTransaction {
            guard let record = try loadNativeMacQueue(id: id),
                  record.entry.botId.utf8.elementsEqual(botId.utf8), record.entry.threadId.utf8.elementsEqual(threadId.utf8),
                  record.entry.state == .waiting || record.entry.state == .blocked
                    || (allowStalled && record.entry.state == .claimed),
                  try loadMessage(id: id) == nil else { return nil }
            if allowStalled, try !isNativeMacQueueHead(botId: botId, id: id) { return nil }
            let changed = try changeNativeMacQueue("""
                UPDATE native_mac_send_queue SET state = 'cancelled', draft = '', prompt = '', failure = NULL
                WHERE id = ? AND state = ?;
                """, [id, record.entry.state.rawValue])
            return changed == 1 ? record : nil
        }
    }

    func retryNativeMacSend(botId: String, threadId: String, id: String, allowStalled: Bool = false) throws -> Bool {
        try nativeMacQueueTransaction {
            guard let record = try loadNativeMacQueue(id: id),
                  record.entry.botId.utf8.elementsEqual(botId.utf8), record.entry.threadId.utf8.elementsEqual(threadId.utf8),
                  try loadMessage(id: id) == nil else { return false }
            let state = record.entry.state
            let retryable = state == .blocked || (allowStalled && (state == .waiting || state == .claimed))
            guard retryable, record.entry.revision < Int64.max else { return false }
            if allowStalled, try !isNativeMacQueueHead(botId: botId, id: id) { return false }
            try requireWritableDesktopThread(botId: botId, threadId: threadId)
            return try changeNativeMacQueue("""
                UPDATE native_mac_send_queue SET state = 'waiting', failure = NULL, revision = revision + 1
                WHERE id = ? AND state = ?;
                """, [id, state.rawValue]) == 1
        }
    }

    private func isNativeMacQueueHead(botId: String, id: String) throws -> Bool {
        try readNativeMacQueue(
            where: "bot_id = ? AND \(Self.unfinishedNativeMacSend)", values: [botId], limitOne: true
        ).first?.entry.id.utf8.elementsEqual(id.utf8) == true
    }

    private func nativeMacQueueTransaction<Value>(
        authorization: NativeMacQueueAuthorization? = nil, _ operation: () throws -> Value
    ) throws -> Value {
        try Task.checkCancellation()
        try execute(sql: "BEGIN IMMEDIATE TRANSACTION;")
        do {
            let value = try operation()
            func commit() throws {
                try Task.checkCancellation()
                try execute(sql: "COMMIT;")
            }
            if let authorization { try authorization.whileOpen(commit) } else { try commit() }
            return value
        } catch {
            try? execute(sql: "ROLLBACK;")
            throw error
        }
    }

    private func readNativeMacQueue(
        where predicate: String, values: [String] = [], limitOne: Bool = false
    ) throws -> [NativeMacQueueRecord] {
        try withBoundTextStatement("""
            SELECT id, submission_id, bot_id, thread_id, draft, prompt, digest, attachment_count,
                enqueued_at, state, failure, outcome, revision
            FROM native_mac_send_queue WHERE \(predicate) ORDER BY sequence\(limitOne ? " LIMIT 1" : "");
            """, values) { statement in
            var rows: [NativeMacQueueRecord] = []
            var result = sqlite3_step(statement)
            while result == SQLITE_ROW {
                func text(_ column: Int32) -> String { String(cString: sqlite3_column_text(statement, column)) }
                guard let submissionID = UUID(uuidString: text(1)),
                      let state = NativeMacQueuedSend.State(rawValue: text(9)),
                      sqlite3_column_type(statement, 12) == SQLITE_INTEGER,
                      sqlite3_column_int64(statement, 12) >= 0 else {
                    throw DatabaseError.stepFailed("The Mac message queue contains an unreadable entry")
                }
                let entry = NativeMacQueuedSend(
                    id: text(0), submissionID: submissionID, botId: text(2), threadId: text(3), text: text(4),
                    attachmentCount: Int(sqlite3_column_int64(statement, 7)), at: sqlite3_column_double(statement, 8),
                    state: state, failureMessage: sqlite3_column_text(statement, 10).map { String(cString: $0) },
                    revision: sqlite3_column_int64(statement, 12)
                )
                let outcome = sqlite3_column_text(statement, 11).flatMap {
                    NativeMacQueueOutcome(rawValue: String(cString: $0))
                }
                rows.append(NativeMacQueueRecord(entry: entry, prompt: text(5), digest: text(6), outcome: outcome))
                result = sqlite3_step(statement)
            }
            guard result == SQLITE_DONE else { throw DatabaseError.stepFailed("Could not read the Mac message queue") }
            return rows
        }
    }

    private func changeNativeMacQueue(_ sql: String, _ values: [String]) throws -> Int32 {
        try withBoundTextStatement(sql, values) { statement in
            guard let db, sqlite3_step(statement) == SQLITE_DONE else {
                throw DatabaseError.stepFailed("Could not update the Mac message queue")
            }
            return sqlite3_changes(db)
        }
    }

    private func withBoundTextStatement<Value>(
        _ sql: String, _ values: [String], run: (OpaquePointer) throws -> Value
    ) throws -> Value {
        guard let db else { throw DatabaseError.openFailed("Database connection closed") }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(statement) }
        for (index, value) in values.enumerated() {
            guard sqlite3_bind_text(statement, Int32(index + 1), (value as NSString).utf8String, -1, SQLITE_TRANSIENT) == SQLITE_OK
            else { throw DatabaseError.executionFailed("Could not bind a database statement value") }
        }
        return try run(statement)
    }
}
