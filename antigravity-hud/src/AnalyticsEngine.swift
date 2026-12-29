import Foundation
import SQLite3

private let SQLITE_TRANSIENT_ANALYTICS = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// Persistent, SQLite-backed analytics engine for Antigravity HUD & Mobile Remote.
///
/// Key design properties:
/// 1. Persists parsed per-conversation, per-day, and per-day-hour metrics in
///    `~/Library/Application Support/AntigravityHUD/analytics.db` (WAL mode) on the MacBook.
///    Historical stats survive HUD restarts, Antigravity chat pruning, and transient DB locks.
/// 2. Retries reads against Antigravity's live `conversation_summaries.db` (handling WAL
///    checkpoints / `SQLITE_BUSY`) and NEVER drops persisted data or returns all-zeros when
///    the live DB is temporarily locked.
/// 3. Uses a UTF-8 safe byte scanner that accurately separates:
///    - `userMessages` (your actual prompts)
///    - `assistantMessages` (visible agent replies & `ask_question` prompts, NOT hidden tool turns)
///    - `agentTurns` (all LLM planner turns, including internal tool-calling turns)
///    - `toolSteps` (tool executions)
///    - `inputTokens`, `outputTokens`, `cacheReadTokens` (summed across every LLM turn)
actor AnalyticsEngine {
    static let shared = AnalyticsEngine()

    private static let currentParserVersion: Int = 3
    private static let currentSchemaVersion: Int = 2

    private struct DayTally {
        var userMessages: Int = 0
        var assistantMessages: Int = 0
        var agentTurns: Int = 0
        var toolSteps: Int = 0
        var inputTokens: Int64 = 0
        var outputTokens: Int64 = 0
        var cacheReadTokens: Int64 = 0

        var totalMessages: Int { userMessages + assistantMessages }
        var totalTokens: Int64 { inputTokens + outputTokens + cacheReadTokens }
    }

    private struct HourTally {
        var userMessages: Int = 0
        var assistantMessages: Int = 0

        var totalMessages: Int { userMessages + assistantMessages }
    }

    private struct ParsedTranscript {
        let mtime: TimeInterval
        let fileSize: Int64
        let createdAt: Date?
        let lastEventAt: Date?
        let byDay: [String: DayTally]              // "YYYY-MM-DD" -> DayTally
        let byDayHour: [String: [Int: HourTally]]  // "YYYY-MM-DD" -> (hour 0..23 -> HourTally)
        let totalUserMessages: Int
        let totalAssistantMessages: Int
        let totalAgentTurns: Int
        let totalToolSteps: Int
        let totalInputTokens: Int64
        let totalOutputTokens: Int64
        let totalCacheReadTokens: Int64
    }

    private struct SourceConversationRow {
        let id: String
        let title: String
        let projectName: String
        let projectId: String
        let stepCount: Int
        let lastModified: Date?
        let lastUserInput: Date?
        let dataDir: String
    }

    private struct StoredConversation {
        let id: String
        var title: String
        var projectName: String
        var projectId: String
        var dataDir: String
        var stepCount: Int
        var createdAt: Date?
        var lastModifiedAt: Date?
        var lastUserInputAt: Date?
        var transcriptMtime: TimeInterval?
        var transcriptSize: Int64?
        var parserVersion: Int
        var totalUserMessages: Int
        var totalAssistantMessages: Int
        var totalAgentTurns: Int
        var totalToolSteps: Int
        var totalInputTokens: Int64
        var totalOutputTokens: Int64
        var totalCacheReadTokens: Int64
    }

    private struct CachedPayload {
        let generatedAt: Date
        let payload: [String: Any]
    }

    private struct SyncSummary {
        var syncedAt: Date
        var failedDataDirs: [String]
        var updatedConversations: Int
        var totalTrackedConversations: Int
    }

    private var storeDB: OpaquePointer?
    private var responseCache: [Int: CachedPayload] = [:]
    private var lastSyncAt: Date = .distantPast
    private var lastSuccessfulSyncAt: Date?
    private var lastSyncWarning: String?
    private var backgroundSyncTask: Task<Void, Never>?

    let storeDBPath: String = {
        let appSupport = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/AntigravityHUD", isDirectory: true)
        try? FileManager.default.createDirectory(at: appSupport, withIntermediateDirectories: true)
        return appSupport.appendingPathComponent("analytics.db").path
    }()

    /// Every client profile's conversation store plus the headless CLI store, which analytics
    /// counts too but the live HUD ignores.
    private var candidateDataDirs: [String] {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        var dirs = AntigravityProfiles.shared.dataRoots()
        let cliDir = "\(home)/.gemini/antigravity-cli"
        if !dirs.contains(cliDir) { dirs.append(cliDir) }
        return dirs
    }

    private init() {}

    // MARK: - Lifecycle

    /// Starts periodic background syncing into the MacBook persistent `analytics.db` store.
    func startBackgroundSync() {
        guard backgroundSyncTask == nil else { return }
        ensureStoreInitialized()
        backgroundSyncTask = Task(priority: .utility) { [weak self] in
            guard let self else { return }
            // Initial warm-up sync right after launch
            await self.syncFromSources(force: true)
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 60_000_000_000) // every 60s
                guard !Task.isCancelled else { break }
                await self.syncFromSources(force: false)
            }
        }
    }

    func stop() {
        backgroundSyncTask?.cancel()
        backgroundSyncTask = nil
        if let db = storeDB {
            sqlite3_close(db)
            storeDB = nil
        }
    }

    // MARK: - Public API

    func buildAnalyticsPayload(days requestedDays: Int, forceRefresh: Bool = false) async -> [String: Any] {
        let rangeDays = Self.normalizedRangeDays(requestedDays)
        ensureStoreInitialized()

        let now = Date()
        if !forceRefresh,
           let cached = responseCache[rangeDays],
           now.timeIntervalSince(cached.generatedAt) < 8.0 {
            return cached.payload
        }

        // Sync fresh events from Antigravity's live DB & transcripts into our persistent MacBook DB
        if forceRefresh || now.timeIntervalSince(lastSyncAt) >= 5.0 {
            await syncFromSources(force: forceRefresh)
        }

        let payload = buildPayloadFromPersistentStore(rangeDays: rangeDays, now: Date())

        // Never overwrite a valid cached payload with an empty degraded payload
        let periodTotal = ((payload["period"] as? [String: Any])?["totalMessages"] as? Int) ?? 0
        let storageDegraded = ((payload["storage"] as? [String: Any])?["isDegraded"] as? Bool) ?? false
        if storageDegraded && periodTotal == 0, let previous = responseCache[rangeDays] {
            return previous.payload
        }

        responseCache[rangeDays] = CachedPayload(generatedAt: Date(), payload: payload)
        return payload
    }

    /// Exports daily analytics as CSV text for saving/sharing on MacBook.
    func exportDailyCSV(days requestedDays: Int) async -> String {
        let payload = await buildAnalyticsPayload(days: requestedDays, forceRefresh: true)
        let daily = (payload["daily"] as? [[String: Any]]) ?? []
        var lines: [String] = [
            "date,weekday,new_chats,active_chats,user_messages,agent_messages,total_messages,agent_turns,tool_steps,total_tokens"
        ]
        for row in daily {
            let date = row["date"] as? String ?? ""
            let wd = row["weekday"] as? String ?? ""
            let newChats = row["newChats"] as? Int ?? 0
            let activeChats = row["activeChats"] as? Int ?? 0
            let userMsgs = row["userMessages"] as? Int ?? 0
            let agentMsgs = row["assistantMessages"] as? Int ?? 0
            let totalMsgs = row["totalMessages"] as? Int ?? 0
            let agentTurns = row["agentTurns"] as? Int ?? 0
            let steps = row["toolSteps"] as? Int ?? 0
            let tokens = row["totalTokens"] as? Int64 ?? Int64(row["totalTokens"] as? Int ?? 0)
            lines.append("\(date),\(wd),\(newChats),\(activeChats),\(userMsgs),\(agentMsgs),\(totalMsgs),\(agentTurns),\(steps),\(tokens)")
        }
        return lines.joined(separator: "\n") + "\n"
    }

    // MARK: - Persistent MacBook SQLite Store Setup

    private func ensureStoreInitialized() {
        if storeDB != nil { return }

        let parentDir = (storeDBPath as NSString).deletingLastPathComponent
        try? FileManager.default.createDirectory(atPath: parentDir, withIntermediateDirectories: true)

        var db: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        guard sqlite3_open_v2(storeDBPath, &db, flags, nil) == SQLITE_OK, let db else {
            if let db { sqlite3_close(db) }
            return
        }

        sqlite3_busy_timeout(db, 5000)
        execSQL(db, "PRAGMA journal_mode = WAL;")
        execSQL(db, "PRAGMA synchronous = NORMAL;")
        execSQL(db, "PRAGMA temp_store = MEMORY;")

        let schemaSQL = """
        CREATE TABLE IF NOT EXISTS analytics_meta (
            key TEXT PRIMARY KEY,
            value TEXT NOT NULL
        );
        CREATE TABLE IF NOT EXISTS conversations (
            conversation_id TEXT PRIMARY KEY,
            title TEXT NOT NULL DEFAULT '',
            project_name TEXT NOT NULL DEFAULT 'Global',
            project_id TEXT NOT NULL DEFAULT '',
            data_dir TEXT NOT NULL DEFAULT '',
            step_count INTEGER NOT NULL DEFAULT 0,
            created_at REAL,
            last_modified_at REAL,
            last_user_input_at REAL,
            transcript_mtime REAL,
            transcript_size INTEGER,
            parser_version INTEGER NOT NULL DEFAULT 0,
            total_user_messages INTEGER NOT NULL DEFAULT 0,
            total_assistant_messages INTEGER NOT NULL DEFAULT 0,
            total_agent_turns INTEGER NOT NULL DEFAULT 0,
            total_tool_steps INTEGER NOT NULL DEFAULT 0,
            total_input_tokens INTEGER NOT NULL DEFAULT 0,
            total_output_tokens INTEGER NOT NULL DEFAULT 0,
            total_cache_read_tokens INTEGER NOT NULL DEFAULT 0,
            updated_at REAL NOT NULL DEFAULT 0
        );
        CREATE TABLE IF NOT EXISTS conversation_daily (
            conversation_id TEXT NOT NULL,
            day_key TEXT NOT NULL,
            user_messages INTEGER NOT NULL DEFAULT 0,
            assistant_messages INTEGER NOT NULL DEFAULT 0,
            agent_turns INTEGER NOT NULL DEFAULT 0,
            tool_steps INTEGER NOT NULL DEFAULT 0,
            input_tokens INTEGER NOT NULL DEFAULT 0,
            output_tokens INTEGER NOT NULL DEFAULT 0,
            cache_read_tokens INTEGER NOT NULL DEFAULT 0,
            PRIMARY KEY (conversation_id, day_key)
        );
        CREATE INDEX IF NOT EXISTS idx_conv_daily_day ON conversation_daily(day_key);
        CREATE TABLE IF NOT EXISTS conversation_hourly (
            conversation_id TEXT NOT NULL,
            day_key TEXT NOT NULL,
            hour INTEGER NOT NULL,
            user_messages INTEGER NOT NULL DEFAULT 0,
            assistant_messages INTEGER NOT NULL DEFAULT 0,
            PRIMARY KEY (conversation_id, day_key, hour)
        );
        CREATE INDEX IF NOT EXISTS idx_conv_hourly_day ON conversation_hourly(day_key);
        """
        execSQL(db, schemaSQL)
        setMeta(db, key: "schema_version", value: "\(Self.currentSchemaVersion)")

        if let lastSyncStr = getMeta(db, key: "last_successful_sync_at"),
           let epoch = Double(lastSyncStr), epoch > 0 {
            lastSuccessfulSyncAt = Date(timeIntervalSince1970: epoch)
        }

        self.storeDB = db
    }

    @discardableResult
    private func execSQL(_ db: OpaquePointer, _ sql: String) -> Bool {
        sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK
    }

    private func setMeta(_ db: OpaquePointer, key: String, value: String) {
        let sql = "INSERT INTO analytics_meta(key, value) VALUES(?, ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, (key as NSString).utf8String, -1, SQLITE_TRANSIENT_ANALYTICS)
        sqlite3_bind_text(stmt, 2, (value as NSString).utf8String, -1, SQLITE_TRANSIENT_ANALYTICS)
        _ = sqlite3_step(stmt)
    }

    private func getMeta(_ db: OpaquePointer, key: String) -> String? {
        let sql = "SELECT value FROM analytics_meta WHERE key = ? LIMIT 1;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return nil }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, (key as NSString).utf8String, -1, SQLITE_TRANSIENT_ANALYTICS)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return Self.columnString(stmt, 0)
    }

    // MARK: - Sync From Antigravity Live Sources -> Persistent MacBook DB

    @discardableResult
    private func syncFromSources(force: Bool) async -> SyncSummary {
        ensureStoreInitialized()
        guard let db = storeDB else {
            return SyncSummary(syncedAt: Date(), failedDataDirs: candidateDataDirs, updatedConversations: 0, totalTrackedConversations: 0)
        }

        let (sourceRows, failedDirs) = await loadSourceConversationRowsWithRetry()
        let existingMap = loadExistingConversationIndex(from: db)

        let calendar = Calendar.current
        let dayFormatter = Self.makeDayKeyFormatter()
        let fm = FileManager.default
        let now = Date()
        let nowEpoch = now.timeIntervalSince1970

        var updatedCount = 0

        if !sourceRows.isEmpty {
            _ = execSQL(db, "BEGIN IMMEDIATE;")

            let upsertConvSQL = """
            INSERT INTO conversations (
                conversation_id, title, project_name, project_id, data_dir, step_count,
                created_at, last_modified_at, last_user_input_at,
                transcript_mtime, transcript_size, parser_version,
                total_user_messages, total_assistant_messages, total_agent_turns, total_tool_steps,
                total_input_tokens, total_output_tokens, total_cache_read_tokens, updated_at
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(conversation_id) DO UPDATE SET
                title = excluded.title,
                project_name = excluded.project_name,
                project_id = excluded.project_id,
                data_dir = excluded.data_dir,
                step_count = excluded.step_count,
                created_at = COALESCE(excluded.created_at, conversations.created_at),
                last_modified_at = COALESCE(excluded.last_modified_at, conversations.last_modified_at),
                last_user_input_at = COALESCE(excluded.last_user_input_at, conversations.last_user_input_at),
                transcript_mtime = excluded.transcript_mtime,
                transcript_size = excluded.transcript_size,
                parser_version = excluded.parser_version,
                total_user_messages = excluded.total_user_messages,
                total_assistant_messages = excluded.total_assistant_messages,
                total_agent_turns = excluded.total_agent_turns,
                total_tool_steps = excluded.total_tool_steps,
                total_input_tokens = excluded.total_input_tokens,
                total_output_tokens = excluded.total_output_tokens,
                total_cache_read_tokens = excluded.total_cache_read_tokens,
                updated_at = excluded.updated_at;
            """
            let updateMetaOnlySQL = """
            UPDATE conversations
            SET title = ?, project_name = ?, project_id = ?, data_dir = ?, step_count = ?,
                last_modified_at = COALESCE(?, last_modified_at),
                last_user_input_at = COALESCE(?, last_user_input_at),
                updated_at = ?
            WHERE conversation_id = ?;
            """
            let deleteDailySQL = "DELETE FROM conversation_daily WHERE conversation_id = ?;"
            let insertDailySQL = """
            INSERT INTO conversation_daily (
                conversation_id, day_key, user_messages, assistant_messages,
                agent_turns, tool_steps, input_tokens, output_tokens, cache_read_tokens
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?);
            """
            let deleteHourlySQL = "DELETE FROM conversation_hourly WHERE conversation_id = ?;"
            let insertHourlySQL = """
            INSERT INTO conversation_hourly (
                conversation_id, day_key, hour, user_messages, assistant_messages
            ) VALUES (?, ?, ?, ?, ?);
            """

            var upsertConvStmt: OpaquePointer?
            var updateMetaStmt: OpaquePointer?
            var deleteDailyStmt: OpaquePointer?
            var insertDailyStmt: OpaquePointer?
            var deleteHourlyStmt: OpaquePointer?
            var insertHourlyStmt: OpaquePointer?

            sqlite3_prepare_v2(db, upsertConvSQL, -1, &upsertConvStmt, nil)
            sqlite3_prepare_v2(db, updateMetaOnlySQL, -1, &updateMetaStmt, nil)
            sqlite3_prepare_v2(db, deleteDailySQL, -1, &deleteDailyStmt, nil)
            sqlite3_prepare_v2(db, insertDailySQL, -1, &insertDailyStmt, nil)
            sqlite3_prepare_v2(db, deleteHourlySQL, -1, &deleteHourlyStmt, nil)
            sqlite3_prepare_v2(db, insertHourlySQL, -1, &insertHourlyStmt, nil)

            defer {
                if let s = upsertConvStmt { sqlite3_finalize(s) }
                if let s = updateMetaStmt { sqlite3_finalize(s) }
                if let s = deleteDailyStmt { sqlite3_finalize(s) }
                if let s = insertDailyStmt { sqlite3_finalize(s) }
                if let s = deleteHourlyStmt { sqlite3_finalize(s) }
                if let s = insertHourlyStmt { sqlite3_finalize(s) }
            }

            for row in sourceRows {
                let existing = existingMap[row.id]
                let isClaudeRow = row.id.hasPrefix("cc:")
                let transcriptPath = isClaudeRow
                    ? row.dataDir
                    : "\(row.dataDir)/brain/\(row.id)/.system_generated/logs/transcript.jsonl"

                var fileMtime: TimeInterval?
                var fileSize: Int64?
                if let attrs = try? fm.attributesOfItem(atPath: transcriptPath),
                   let modDate = attrs[.modificationDate] as? Date,
                   let sizeNum = attrs[.size] as? NSNumber {
                    fileMtime = modDate.timeIntervalSince1970
                    fileSize = sizeNum.int64Value
                }

                let hasTranscriptOnDisk = (fileMtime != nil && fileSize != nil)

                // Check if transcript is already freshly parsed with current parser version
                let transcriptUnchanged: Bool = {
                    guard let existing else { return false }
                    if existing.parserVersion != Self.currentParserVersion { return false }
                    if hasTranscriptOnDisk {
                        return existing.transcriptMtime == fileMtime && existing.transcriptSize == fileSize
                    } else {
                        // No transcript on disk: if already persisted (either previously parsed or fallback),
                        // only re-estimate if stepCount changed and we never had a real transcript
                        if existing.transcriptMtime != nil {
                            // Keep historical parsed transcript metrics even if Antigravity pruned the file!
                            return true
                        }
                        return existing.stepCount == row.stepCount
                    }
                }()

                if transcriptUnchanged, let existing {
                    let metaChanged = existing.title != row.title
                        || existing.projectName != row.projectName
                        || existing.projectId != row.projectId
                        || existing.stepCount != row.stepCount
                        || (row.lastModified != nil && existing.lastModifiedAt != row.lastModified)
                    if metaChanged, let stmt = updateMetaStmt {
                        sqlite3_reset(stmt)
                        sqlite3_clear_bindings(stmt)
                        sqlite3_bind_text(stmt, 1, (row.title as NSString).utf8String, -1, SQLITE_TRANSIENT_ANALYTICS)
                        sqlite3_bind_text(stmt, 2, (row.projectName as NSString).utf8String, -1, SQLITE_TRANSIENT_ANALYTICS)
                        sqlite3_bind_text(stmt, 3, (row.projectId as NSString).utf8String, -1, SQLITE_TRANSIENT_ANALYTICS)
                        sqlite3_bind_text(stmt, 4, (row.dataDir as NSString).utf8String, -1, SQLITE_TRANSIENT_ANALYTICS)
                        sqlite3_bind_int(stmt, 5, Int32(row.stepCount))
                        Self.bindOptionalDouble(stmt, 6, row.lastModified?.timeIntervalSince1970)
                        Self.bindOptionalDouble(stmt, 7, row.lastUserInput?.timeIntervalSince1970)
                        sqlite3_bind_double(stmt, 8, nowEpoch)
                        sqlite3_bind_text(stmt, 9, (row.id as NSString).utf8String, -1, SQLITE_TRANSIENT_ANALYTICS)
                        _ = sqlite3_step(stmt)
                        updatedCount += 1
                    }
                    continue
                }

                // Parse transcript if present on disk; otherwise build realistic fallback
                let parsed: ParsedTranscript? = hasTranscriptOnDisk
                    ? (isClaudeRow
                        ? parseClaudeTranscriptFile(
                            path: transcriptPath,
                            mtime: fileMtime!,
                            fileSize: fileSize!,
                            calendar: calendar,
                            dayFormatter: dayFormatter
                        )
                        : parseTranscriptFile(
                            path: transcriptPath,
                            mtime: fileMtime!,
                            fileSize: fileSize!,
                            calendar: calendar,
                            dayFormatter: dayFormatter
                        ))
                    : nil

                let resolvedCreatedAt: Date? = parsed?.createdAt ?? existing?.createdAt ?? row.lastUserInput ?? row.lastModified
                let resolvedLastMod: Date? = {
                    let candidates = [parsed?.lastEventAt, row.lastModified, existing?.lastModifiedAt, resolvedCreatedAt].compactMap { $0 }
                    return candidates.max()
                }()

                var dayTallies: [String: DayTally]
                var dayHourTallies: [String: [Int: HourTally]]
                let totalUser: Int
                let totalAssistant: Int
                let totalTurns: Int
                let totalTools: Int
                let totalIn: Int64
                let totalOut: Int64
                let totalCache: Int64

                if let parsed, (!parsed.byDay.isEmpty || parsed.totalUserMessages > 0 || parsed.totalAssistantMessages > 0 || parsed.totalAgentTurns > 0) {
                    dayTallies = parsed.byDay
                    dayHourTallies = parsed.byDayHour
                    totalUser = parsed.totalUserMessages
                    totalAssistant = parsed.totalAssistantMessages
                    totalTurns = parsed.totalAgentTurns
                    totalTools = parsed.totalToolSteps
                    totalIn = parsed.totalInputTokens
                    totalOut = parsed.totalOutputTokens
                    totalCache = parsed.totalCacheReadTokens
                } else if let fallbackDate = resolvedCreatedAt {
                    // Realistic fallback for older chats without transcript.jsonl
                    let dk = dayFormatter.string(from: fallbackDate)
                    let estUser = max(1, min(row.stepCount / 8, 12))
                    let estAssistant = estUser
                    let estTools = max(0, row.stepCount - estUser - estAssistant)
                    var t = DayTally()
                    t.userMessages = estUser
                    t.assistantMessages = estAssistant
                    t.agentTurns = max(estAssistant, estTools)
                    t.toolSteps = estTools
                    dayTallies = [dk: t]

                    let h = calendar.component(.hour, from: fallbackDate)
                    dayHourTallies = [dk: [h: HourTally(userMessages: estUser, assistantMessages: estAssistant)]]

                    totalUser = estUser
                    totalAssistant = estAssistant
                    totalTurns = t.agentTurns
                    totalTools = estTools
                    totalIn = 0
                    totalOut = 0
                    totalCache = 0
                } else {
                    dayTallies = [:]
                    dayHourTallies = [:]
                    totalUser = 0
                    totalAssistant = 0
                    totalTurns = 0
                    totalTools = max(0, row.stepCount)
                    totalIn = 0
                    totalOut = 0
                    totalCache = 0
                }

                if let stmt = upsertConvStmt {
                    sqlite3_reset(stmt)
                    sqlite3_clear_bindings(stmt)
                    sqlite3_bind_text(stmt, 1, (row.id as NSString).utf8String, -1, SQLITE_TRANSIENT_ANALYTICS)
                    sqlite3_bind_text(stmt, 2, (row.title as NSString).utf8String, -1, SQLITE_TRANSIENT_ANALYTICS)
                    sqlite3_bind_text(stmt, 3, (row.projectName as NSString).utf8String, -1, SQLITE_TRANSIENT_ANALYTICS)
                    sqlite3_bind_text(stmt, 4, (row.projectId as NSString).utf8String, -1, SQLITE_TRANSIENT_ANALYTICS)
                    sqlite3_bind_text(stmt, 5, (row.dataDir as NSString).utf8String, -1, SQLITE_TRANSIENT_ANALYTICS)
                    sqlite3_bind_int(stmt, 6, Int32(row.stepCount))
                    Self.bindOptionalDouble(stmt, 7, resolvedCreatedAt?.timeIntervalSince1970)
                    Self.bindOptionalDouble(stmt, 8, resolvedLastMod?.timeIntervalSince1970)
                    Self.bindOptionalDouble(stmt, 9, row.lastUserInput?.timeIntervalSince1970)
                    Self.bindOptionalDouble(stmt, 10, parsed?.mtime)
                    Self.bindOptionalInt64(stmt, 11, parsed?.fileSize)
                    sqlite3_bind_int(stmt, 12, Int32(Self.currentParserVersion))
                    sqlite3_bind_int(stmt, 13, Int32(totalUser))
                    sqlite3_bind_int(stmt, 14, Int32(totalAssistant))
                    sqlite3_bind_int(stmt, 15, Int32(totalTurns))
                    sqlite3_bind_int(stmt, 16, Int32(totalTools))
                    sqlite3_bind_int64(stmt, 17, totalIn)
                    sqlite3_bind_int64(stmt, 18, totalOut)
                    sqlite3_bind_int64(stmt, 19, totalCache)
                    sqlite3_bind_double(stmt, 20, nowEpoch)
                    _ = sqlite3_step(stmt)
                }

                // Replace daily rows for this conversation
                if let delStmt = deleteDailyStmt {
                    sqlite3_reset(delStmt)
                    sqlite3_clear_bindings(delStmt)
                    sqlite3_bind_text(delStmt, 1, (row.id as NSString).utf8String, -1, SQLITE_TRANSIENT_ANALYTICS)
                    _ = sqlite3_step(delStmt)
                }
                if let insStmt = insertDailyStmt {
                    for (dk, tally) in dayTallies {
                        sqlite3_reset(insStmt)
                        sqlite3_clear_bindings(insStmt)
                        sqlite3_bind_text(insStmt, 1, (row.id as NSString).utf8String, -1, SQLITE_TRANSIENT_ANALYTICS)
                        sqlite3_bind_text(insStmt, 2, (dk as NSString).utf8String, -1, SQLITE_TRANSIENT_ANALYTICS)
                        sqlite3_bind_int(insStmt, 3, Int32(tally.userMessages))
                        sqlite3_bind_int(insStmt, 4, Int32(tally.assistantMessages))
                        sqlite3_bind_int(insStmt, 5, Int32(tally.agentTurns))
                        sqlite3_bind_int(insStmt, 6, Int32(tally.toolSteps))
                        sqlite3_bind_int64(insStmt, 7, tally.inputTokens)
                        sqlite3_bind_int64(insStmt, 8, tally.outputTokens)
                        sqlite3_bind_int64(insStmt, 9, tally.cacheReadTokens)
                        _ = sqlite3_step(insStmt)
                    }
                }

                // Replace hourly rows for this conversation
                if let delHStmt = deleteHourlyStmt {
                    sqlite3_reset(delHStmt)
                    sqlite3_clear_bindings(delHStmt)
                    sqlite3_bind_text(delHStmt, 1, (row.id as NSString).utf8String, -1, SQLITE_TRANSIENT_ANALYTICS)
                    _ = sqlite3_step(delHStmt)
                }
                if let insHStmt = insertHourlyStmt {
                    for (dk, hourMap) in dayHourTallies {
                        for (hr, hTally) in hourMap where hTally.totalMessages > 0 {
                            sqlite3_reset(insHStmt)
                            sqlite3_clear_bindings(insHStmt)
                            sqlite3_bind_text(insHStmt, 1, (row.id as NSString).utf8String, -1, SQLITE_TRANSIENT_ANALYTICS)
                            sqlite3_bind_text(insHStmt, 2, (dk as NSString).utf8String, -1, SQLITE_TRANSIENT_ANALYTICS)
                            sqlite3_bind_int(insHStmt, 3, Int32(hr))
                            sqlite3_bind_int(insHStmt, 4, Int32(hTally.userMessages))
                            sqlite3_bind_int(insHStmt, 5, Int32(hTally.assistantMessages))
                            _ = sqlite3_step(insHStmt)
                        }
                    }
                }

                updatedCount += 1
            }

            setMeta(db, key: "last_sync_at", value: String(format: "%.3f", nowEpoch))
            if failedDirs.isEmpty {
                setMeta(db, key: "last_successful_sync_at", value: String(format: "%.3f", nowEpoch))
            }
            _ = execSQL(db, "COMMIT;")
            if updatedCount > 0 {
                _ = execSQL(db, "PRAGMA wal_checkpoint(PASSIVE);")
            }
        }

        lastSyncAt = now
        if failedDirs.isEmpty {
            lastSuccessfulSyncAt = now
            lastSyncWarning = nil
        } else {
            let names = failedDirs.map { ($0 as NSString).lastPathComponent }.joined(separator: ", ")
            lastSyncWarning = "Live DB busy (\(names)); serving persisted MacBook analytics"
        }

        if updatedCount > 0 {
            responseCache.removeAll()
        }

        let trackedCount = countStoredConversations(in: db)
        return SyncSummary(
            syncedAt: now,
            failedDataDirs: failedDirs,
            updatedConversations: updatedCount,
            totalTrackedConversations: trackedCount
        )
    }

    // MARK: - Build Payload From Persistent MacBook DB

    private func buildPayloadFromPersistentStore(rangeDays: Int, now: Date) -> [String: Any] {
        guard let db = storeDB else {
            return emptyPayload(rangeDays: rangeDays, now: now, warning: "MacBook analytics store unavailable")
        }

        let calendar = Calendar.current
        let todayStart = calendar.startOfDay(for: now)
        let dayFormatter = Self.makeDayKeyFormatter()
        let dayLabelFormatter = Self.makeDayLabelFormatter()
        let isoFormatter = Self.makeISOFormatter()

        var rangeDayKeys: [String] = []
        var rangeDates: [Date] = []
        rangeDayKeys.reserveCapacity(rangeDays)
        rangeDates.reserveCapacity(rangeDays)
        for offset in stride(from: -(rangeDays - 1), through: 0, by: 1) {
            if let d = calendar.date(byAdding: .day, value: offset, to: todayStart) {
                rangeDates.append(d)
                rangeDayKeys.append(dayFormatter.string(from: d))
            }
        }
        let rangeDaySet = Set(rangeDayKeys)
        let oldestRangeKey = rangeDayKeys.first ?? dayFormatter.string(from: todayStart)
        let todayKey = dayFormatter.string(from: todayStart)
        let yesterdayDate = calendar.date(byAdding: .day, value: -1, to: todayStart) ?? todayStart
        let yesterdayKey = dayFormatter.string(from: yesterdayDate)

        // 1. Load all stored conversations
        let conversations = loadAllStoredConversations(from: db)
        var convById: [String: StoredConversation] = [:]
        convById.reserveCapacity(conversations.count)
        for c in conversations {
            convById[c.id] = c
        }

        // 2. Load all distinct active days (for streaks & all-time trackedDays)
        var allTimeActiveDaySet = loadAllActiveDayKeys(from: db)

        // 3. Load daily tallies for conversations within [min(oldestRangeKey, yesterdayKey) ... todayKey]
        let queryStartKey = min(oldestRangeKey, yesterdayKey)
        var convDayTallies: [String: [String: DayTally]] = [:]
        loadDailyTallies(from: db, sinceDayKey: queryStartKey, into: &convDayTallies)

        // 4. Load exact hourly tallies for the selected range (and all-time fallback if period is empty)
        var periodHourlyUser = Array(repeating: 0, count: 24)
        var periodHourlyAssistant = Array(repeating: 0, count: 24)
        loadHourlyTallies(from: db, sinceDayKey: oldestRangeKey, allowedDays: rangeDaySet, userOut: &periodHourlyUser, assistantOut: &periodHourlyAssistant)

        var allTimeHourlyUser = Array(repeating: 0, count: 24)
        var allTimeHourlyAssistant = Array(repeating: 0, count: 24)
        let hasPeriodHourly = periodHourlyUser.reduce(0, +) + periodHourlyAssistant.reduce(0, +) > 0
        if !hasPeriodHourly {
            loadHourlyTallies(from: db, sinceDayKey: nil, allowedDays: nil, userOut: &allTimeHourlyUser, assistantOut: &allTimeHourlyAssistant)
        }

        // Trackers
        var dailyNewChats: [String: Int] = [:]
        var dailyActiveChats: [String: Int] = [:]
        var dailyTallies: [String: DayTally] = [:]

        var todayNewChats = 0
        var todayActiveChats = 0
        var todayTally = DayTally()
        var yesterdayNewChats = 0
        var yesterdayUserMessages = 0
        var yesterdayAssistantMessages = 0

        var periodNewChats = 0
        var periodActiveChats = 0
        var periodTally = DayTally()
        var periodActiveDaySet = Set<String>()

        var allTimeProjects = Set<String>()
        var allTimeSteps = 0
        var allTimeUserMessages = 0
        var allTimeAssistantMessages = 0
        var allTimeAgentTurns = 0
        var allTimeTokens: Int64 = 0

        struct ProjectAcc {
            let id: String
            let name: String
            var newChats: Int = 0
            var activeChats: Int = 0
            var userMessages: Int = 0
            var assistantMessages: Int = 0
            var agentTurns: Int = 0
            var toolSteps: Int = 0
            var inputTokens: Int64 = 0
            var outputTokens: Int64 = 0
            var cacheReadTokens: Int64 = 0
            var totalMessages: Int { userMessages + assistantMessages }
            var totalTokens: Int64 { inputTokens + outputTokens + cacheReadTokens }
        }

        var todayProjects: [String: ProjectAcc] = [:]
        var periodProjects: [String: ProjectAcc] = [:]

        struct TopChatCandidate {
            let id: String
            let title: String
            let projectName: String
            let messages: Int
            let userMessages: Int
            let assistantMessages: Int
            let steps: Int
            let lastModifiedAt: Date
        }
        var topChatCandidates: [TopChatCandidate] = []

        var weekdayUserMessages = Array(repeating: 0, count: 7)
        var weekdayAssistantMessages = Array(repeating: 0, count: 7)
        var weekdayNewChats = Array(repeating: 0, count: 7)
        var weekdayOccurrences = Array(repeating: 0, count: 7)
        for d in rangeDates {
            let idx = Self.mondayBasedWeekdayIndex(for: d, calendar: calendar)
            weekdayOccurrences[idx] += 1
        }

        for conv in conversations {
            let normalizedProject = conv.projectName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? "Global"
                : conv.projectName
            let projectKey = normalizedProject.lowercased()
            let stableProjectId = "proj:\(projectKey)"

            allTimeProjects.insert(projectKey)
            allTimeSteps += max(conv.totalToolSteps, conv.stepCount)
            allTimeUserMessages += conv.totalUserMessages
            allTimeAssistantMessages += conv.totalAssistantMessages
            allTimeAgentTurns += conv.totalAgentTurns
            allTimeTokens += conv.totalInputTokens + conv.totalOutputTokens + conv.totalCacheReadTokens

            let createdDate: Date? = conv.createdAt ?? conv.lastUserInputAt ?? conv.lastModifiedAt
            let createdKey: String? = createdDate.map { dayFormatter.string(from: $0) }
            if let ck = createdKey {
                allTimeActiveDaySet.insert(ck)
            }
            let lastModDate: Date = conv.lastModifiedAt ?? createdDate ?? Date.distantPast

            let isCreatedToday = (createdKey == todayKey)
            let isCreatedYesterday = (createdKey == yesterdayKey)
            let isCreatedInRange = createdKey.map { rangeDaySet.contains($0) } ?? false

            if isCreatedToday { todayNewChats += 1 }
            if isCreatedYesterday { yesterdayNewChats += 1 }
            if let ck = createdKey, isCreatedInRange {
                dailyNewChats[ck, default: 0] += 1
                periodNewChats += 1
                if let cd = createdDate {
                    let wIdx = Self.mondayBasedWeekdayIndex(for: cd, calendar: calendar)
                    weekdayNewChats[wIdx] += 1
                }
            }

            let perDayMap = convDayTallies[conv.id] ?? [:]

            if let yt = perDayMap[yesterdayKey] {
                yesterdayUserMessages += yt.userMessages
                yesterdayAssistantMessages += yt.assistantMessages
            }

            // Today activity
            let todayConvTally = perDayMap[todayKey]
            let isActiveToday = isCreatedToday || (todayConvTally != nil)
            if isActiveToday {
                todayActiveChats += 1
                if let t = todayConvTally {
                    todayTally.userMessages += t.userMessages
                    todayTally.assistantMessages += t.assistantMessages
                    todayTally.agentTurns += t.agentTurns
                    todayTally.toolSteps += t.toolSteps
                    todayTally.inputTokens += t.inputTokens
                    todayTally.outputTokens += t.outputTokens
                    todayTally.cacheReadTokens += t.cacheReadTokens
                }
                var acc = todayProjects[projectKey] ?? ProjectAcc(id: stableProjectId, name: normalizedProject)
                if isCreatedToday { acc.newChats += 1 }
                acc.activeChats += 1
                if let t = todayConvTally {
                    acc.userMessages += t.userMessages
                    acc.assistantMessages += t.assistantMessages
                    acc.agentTurns += t.agentTurns
                    acc.toolSteps += t.toolSteps
                    acc.inputTokens += t.inputTokens
                    acc.outputTokens += t.outputTokens
                    acc.cacheReadTokens += t.cacheReadTokens
                }
                todayProjects[projectKey] = acc
            }

            // Period activity
            var convPeriodTally = DayTally()
            var hasPeriodActivity = isCreatedInRange
            for (dk, t) in perDayMap where rangeDaySet.contains(dk) {
                hasPeriodActivity = true
                periodActiveDaySet.insert(dk)
                dailyActiveChats[dk, default: 0] += 1

                var dt = dailyTallies[dk] ?? DayTally()
                dt.userMessages += t.userMessages
                dt.assistantMessages += t.assistantMessages
                dt.agentTurns += t.agentTurns
                dt.toolSteps += t.toolSteps
                dt.inputTokens += t.inputTokens
                dt.outputTokens += t.outputTokens
                dt.cacheReadTokens += t.cacheReadTokens
                dailyTallies[dk] = dt

                convPeriodTally.userMessages += t.userMessages
                convPeriodTally.assistantMessages += t.assistantMessages
                convPeriodTally.agentTurns += t.agentTurns
                convPeriodTally.toolSteps += t.toolSteps
                convPeriodTally.inputTokens += t.inputTokens
                convPeriodTally.outputTokens += t.outputTokens
                convPeriodTally.cacheReadTokens += t.cacheReadTokens
            }

            if hasPeriodActivity {
                periodActiveChats += 1
                periodTally.userMessages += convPeriodTally.userMessages
                periodTally.assistantMessages += convPeriodTally.assistantMessages
                periodTally.agentTurns += convPeriodTally.agentTurns
                periodTally.toolSteps += convPeriodTally.toolSteps
                periodTally.inputTokens += convPeriodTally.inputTokens
                periodTally.outputTokens += convPeriodTally.outputTokens
                periodTally.cacheReadTokens += convPeriodTally.cacheReadTokens

                var acc = periodProjects[projectKey] ?? ProjectAcc(id: stableProjectId, name: normalizedProject)
                if isCreatedInRange { acc.newChats += 1 }
                acc.activeChats += 1
                acc.userMessages += convPeriodTally.userMessages
                acc.assistantMessages += convPeriodTally.assistantMessages
                acc.agentTurns += convPeriodTally.agentTurns
                acc.toolSteps += convPeriodTally.toolSteps
                acc.inputTokens += convPeriodTally.inputTokens
                acc.outputTokens += convPeriodTally.outputTokens
                acc.cacheReadTokens += convPeriodTally.cacheReadTokens
                periodProjects[projectKey] = acc

                if convPeriodTally.totalMessages > 0 {
                    topChatCandidates.append(TopChatCandidate(
                        id: conv.id,
                        title: conv.title,
                        projectName: normalizedProject,
                        messages: convPeriodTally.totalMessages,
                        userMessages: convPeriodTally.userMessages,
                        assistantMessages: convPeriodTally.assistantMessages,
                        steps: max(convPeriodTally.toolSteps, conv.stepCount),
                        lastModifiedAt: lastModDate
                    ))
                }
            }
        }

        // Daily array & weekday sums
        let weekdayShortNames = ["Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun"]
        var dailyArray: [[String: Any]] = []
        dailyArray.reserveCapacity(rangeDays)
        for i in 0..<rangeDates.count {
            let d = rangeDates[i]
            let dk = rangeDayKeys[i]
            let t = dailyTallies[dk] ?? DayTally()
            let wIdx = Self.mondayBasedWeekdayIndex(for: d, calendar: calendar)
            weekdayUserMessages[wIdx] += t.userMessages
            weekdayAssistantMessages[wIdx] += t.assistantMessages

            dailyArray.append([
                "date": dk,
                "weekday": weekdayShortNames[wIdx],
                "dayLabel": dayLabelFormatter.string(from: d),
                "newChats": dailyNewChats[dk] ?? 0,
                "activeChats": dailyActiveChats[dk] ?? 0,
                "userMessages": t.userMessages,
                "assistantMessages": t.assistantMessages,
                "totalMessages": t.totalMessages,
                "agentTurns": t.agentTurns,
                "toolSteps": t.toolSteps,
                "totalTokens": t.totalTokens
            ])
        }

        // Weekday distribution (Mon..Sun)
        var weekdayArray: [[String: Any]] = []
        var busiestWeekdayIdx = 0
        var busiestWeekdayVal = 0
        for i in 0..<7 {
            let totalW = weekdayUserMessages[i] + weekdayAssistantMessages[i]
            let occ = max(1, weekdayOccurrences[i])
            let avg = Double(totalW) / Double(occ)
            if totalW > busiestWeekdayVal {
                busiestWeekdayVal = totalW
                busiestWeekdayIdx = i
            }
            weekdayArray.append([
                "weekdayIndex": i + 1,
                "label": weekdayShortNames[i],
                "avgMessages": (avg * 10).rounded() / 10,
                "totalMessages": totalW,
                "userMessages": weekdayUserMessages[i],
                "assistantMessages": weekdayAssistantMessages[i],
                "newChats": weekdayNewChats[i]
            ])
        }

        // Hourly distribution (exact for selected period, falling back to all-time only if empty)
        let hourlyUserSrc = hasPeriodHourly ? periodHourlyUser : allTimeHourlyUser
        let hourlyAssistantSrc = hasPeriodHourly ? periodHourlyAssistant : allTimeHourlyAssistant
        var peakHour = 0
        var peakHourVal = 0
        var hourlyArray: [[String: Any]] = []
        for h in 0..<24 {
            let u = hourlyUserSrc[h]
            let a = hourlyAssistantSrc[h]
            let tot = u + a
            if tot > peakHourVal {
                peakHourVal = tot
                peakHour = h
            }
            hourlyArray.append([
                "hour": h,
                "messages": tot,
                "userMessages": u,
                "assistantMessages": a
            ])
        }

        // Streaks across all tracked days
        let (currentStreak, longestStreak) = Self.computeStreaks(
            activeDayKeys: allTimeActiveDaySet,
            todayStart: todayStart,
            calendar: calendar,
            dayFormatter: dayFormatter
        )

        func serializeProjects(_ map: [String: ProjectAcc], totalMsgs: Int) -> [[String: Any]] {
            let sorted = map.values.sorted {
                if $0.totalMessages != $1.totalMessages { return $0.totalMessages > $1.totalMessages }
                if $0.newChats != $1.newChats { return $0.newChats > $1.newChats }
                return $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
            }
            let denom = max(1, totalMsgs)
            return sorted.prefix(12).map { p in
                let share = (Double(p.totalMessages) / Double(denom) * 1000).rounded() / 10
                return [
                    "id": p.id,
                    "name": p.name,
                    "newChats": p.newChats,
                    "activeChats": p.activeChats,
                    "totalMessages": p.totalMessages,
                    "userMessages": p.userMessages,
                    "assistantMessages": p.assistantMessages,
                    "toolSteps": p.toolSteps,
                    "totalTokens": p.totalTokens,
                    "sharePercent": share
                ]
            }
        }

        let todayProjectsArr = serializeProjects(todayProjects, totalMsgs: todayTally.totalMessages)
        let periodProjectsArr = serializeProjects(periodProjects, totalMsgs: periodTally.totalMessages)

        let topChatsArr: [[String: Any]] = topChatCandidates
            .sorted {
                if $0.messages != $1.messages { return $0.messages > $1.messages }
                return $0.lastModifiedAt > $1.lastModifiedAt
            }
            .prefix(5)
            .map { c in
                [
                    "id": c.id,
                    "title": c.title,
                    "projectName": c.projectName,
                    "messages": c.messages,
                    "userMessages": c.userMessages,
                    "assistantMessages": c.assistantMessages,
                    "steps": c.steps,
                    "lastModifiedAt": isoFormatter.string(from: c.lastModifiedAt)
                ]
            }

        let yesterdayTotalMessages = yesterdayUserMessages + yesterdayAssistantMessages
        let avgMsgsPerDay = ((Double(periodTally.totalMessages) / Double(rangeDays)) * 10).rounded() / 10
        let avgUserMsgsPerDay = ((Double(periodTally.userMessages) / Double(rangeDays)) * 10).rounded() / 10
        let avgAssistantMsgsPerDay = ((Double(periodTally.assistantMessages) / Double(rangeDays)) * 10).rounded() / 10
        let avgChatsPerDay = ((Double(periodNewChats) / Double(rangeDays)) * 10).rounded() / 10
        let avgMsgsPerChat = periodActiveChats > 0
            ? ((Double(periodTally.totalMessages) / Double(periodActiveChats)) * 10).rounded() / 10
            : 0.0
        let avgUserPerChat = periodActiveChats > 0
            ? ((Double(periodTally.userMessages) / Double(periodActiveChats)) * 10).rounded() / 10
            : 0.0
        let avgAssistantPerChat = periodActiveChats > 0
            ? ((Double(periodTally.assistantMessages) / Double(periodActiveChats)) * 10).rounded() / 10
            : 0.0
        let agentToUserRatio = periodTally.userMessages > 0
            ? ((Double(periodTally.assistantMessages) / Double(periodTally.userMessages)) * 100).rounded() / 100
            : 0.0

        let dbSizeBytes: Int64 = {
            let fm = FileManager.default
            var total: Int64 = 0
            for path in [storeDBPath, "\(storeDBPath)-wal"] {
                if let attrs = try? fm.attributesOfItem(atPath: path),
                   let sz = attrs[.size] as? NSNumber {
                    total += sz.int64Value
                }
            }
            return total
        }()

        var storageDict: [String: Any] = [
            "persistedOnMac": true,
            "dbPath": storeDBPath,
            "dbSizeBytes": dbSizeBytes,
            "trackedConversations": conversations.count,
            "trackedDays": allTimeActiveDaySet.count,
            "lastSyncedAt": isoFormatter.string(from: lastSuccessfulSyncAt ?? now),
            "isDegraded": (lastSyncWarning != nil)
        ]
        if let warn = lastSyncWarning {
            storageDict["warning"] = warn
        }

        return [
            "ok": true,
            "generatedAt": isoFormatter.string(from: now),
            "rangeDays": rangeDays,
            "today": [
                "date": todayKey,
                "newChats": todayNewChats,
                "activeChats": todayActiveChats,
                "totalMessages": todayTally.totalMessages,
                "userMessages": todayTally.userMessages,
                "assistantMessages": todayTally.assistantMessages,
                "agentTurns": todayTally.agentTurns,
                "toolSteps": todayTally.toolSteps,
                "inputTokens": todayTally.inputTokens,
                "outputTokens": todayTally.outputTokens,
                "cacheReadTokens": todayTally.cacheReadTokens,
                "deltaChatsVsYesterday": todayNewChats - yesterdayNewChats,
                "deltaMessagesVsYesterday": todayTally.totalMessages - yesterdayTotalMessages,
                "deltaUserMessagesVsYesterday": todayTally.userMessages - yesterdayUserMessages,
                "deltaAssistantMessagesVsYesterday": todayTally.assistantMessages - yesterdayAssistantMessages,
                "projects": todayProjectsArr
            ],
            "period": [
                "newChats": periodNewChats,
                "activeChats": periodActiveChats,
                "totalMessages": periodTally.totalMessages,
                "userMessages": periodTally.userMessages,
                "assistantMessages": periodTally.assistantMessages,
                "agentTurns": periodTally.agentTurns,
                "toolSteps": periodTally.toolSteps,
                "inputTokens": periodTally.inputTokens,
                "outputTokens": periodTally.outputTokens,
                "cacheReadTokens": periodTally.cacheReadTokens,
                "avgMessagesPerDay": avgMsgsPerDay,
                "avgUserMessagesPerDay": avgUserMsgsPerDay,
                "avgAssistantMessagesPerDay": avgAssistantMsgsPerDay,
                "avgChatsPerDay": avgChatsPerDay,
                "avgMessagesPerChat": avgMsgsPerChat,
                "avgUserMessagesPerChat": avgUserPerChat,
                "avgAssistantMessagesPerChat": avgAssistantPerChat,
                "agentToUserRatio": agentToUserRatio,
                "activeDays": periodActiveDaySet.count
            ],
            "allTime": [
                "totalChats": conversations.count,
                "totalProjects": allTimeProjects.count,
                "totalSteps": allTimeSteps,
                "totalUserMessages": allTimeUserMessages,
                "totalAssistantMessages": allTimeAssistantMessages,
                "totalMessages": allTimeUserMessages + allTimeAssistantMessages,
                "totalAgentTurns": allTimeAgentTurns,
                "totalTokens": allTimeTokens,
                "trackedDays": allTimeActiveDaySet.count,
                "currentStreakDays": currentStreak,
                "longestStreakDays": longestStreak,
                "peakHour": peakHour,
                "peakHourHasData": (peakHourVal > 0),
                "busiestWeekday": busiestWeekdayVal > 0 ? weekdayShortNames[busiestWeekdayIdx] : "",
                "busiestWeekdayHasData": (busiestWeekdayVal > 0)
            ],
            "daily": dailyArray,
            "weekdayDistribution": weekdayArray,
            "hourlyDistribution": hourlyArray,
            "projects": periodProjectsArr,
            "topChats": topChatsArr,
            "storage": storageDict
        ]
    }

    private func emptyPayload(rangeDays: Int, now: Date, warning: String) -> [String: Any] {
        let iso = Self.makeISOFormatter().string(from: now)
        let todayKey = Self.makeDayKeyFormatter().string(from: now)
        return [
            "ok": false,
            "error": warning,
            "generatedAt": iso,
            "rangeDays": rangeDays,
            "today": [
                "date": todayKey,
                "newChats": 0, "activeChats": 0,
                "totalMessages": 0, "userMessages": 0, "assistantMessages": 0, "agentTurns": 0,
                "toolSteps": 0, "inputTokens": Int64(0), "outputTokens": Int64(0), "cacheReadTokens": Int64(0),
                "deltaChatsVsYesterday": 0, "deltaMessagesVsYesterday": 0,
                "deltaUserMessagesVsYesterday": 0, "deltaAssistantMessagesVsYesterday": 0,
                "projects": []
            ],
            "period": [
                "newChats": 0, "activeChats": 0,
                "totalMessages": 0, "userMessages": 0, "assistantMessages": 0, "agentTurns": 0,
                "toolSteps": 0, "inputTokens": Int64(0), "outputTokens": Int64(0), "cacheReadTokens": Int64(0),
                "avgMessagesPerDay": 0.0, "avgUserMessagesPerDay": 0.0, "avgAssistantMessagesPerDay": 0.0,
                "avgChatsPerDay": 0.0, "avgMessagesPerChat": 0.0, "agentToUserRatio": 0.0,
                "activeDays": 0
            ],
            "allTime": [
                "totalChats": 0, "totalProjects": 0, "totalSteps": 0,
                "totalUserMessages": 0, "totalAssistantMessages": 0, "totalMessages": 0,
                "totalAgentTurns": 0, "totalTokens": Int64(0), "trackedDays": 0,
                "currentStreakDays": 0, "longestStreakDays": 0,
                "peakHour": 0, "peakHourHasData": false,
                "busiestWeekday": "", "busiestWeekdayHasData": false
            ],
            "daily": [],
            "weekdayDistribution": [],
            "hourlyDistribution": [],
            "projects": [],
            "topChats": [],
            "storage": [
                "persistedOnMac": false,
                "dbPath": storeDBPath,
                "dbSizeBytes": Int64(0),
                "trackedConversations": 0,
                "trackedDays": 0,
                "lastSyncedAt": iso,
                "isDegraded": true,
                "warning": warning
            ]
        ]
    }

    // MARK: - Persistent Store Readers

    private func loadExistingConversationIndex(from db: OpaquePointer) -> [String: StoredConversation] {
        var result: [String: StoredConversation] = [:]
        for c in loadAllStoredConversations(from: db) {
            result[c.id] = c
        }
        return result
    }

    private func loadAllStoredConversations(from db: OpaquePointer) -> [StoredConversation] {
        let sql = """
        SELECT conversation_id, title, project_name, project_id, data_dir, step_count,
               created_at, last_modified_at, last_user_input_at,
               transcript_mtime, transcript_size, parser_version,
               total_user_messages, total_assistant_messages, total_agent_turns, total_tool_steps,
               total_input_tokens, total_output_tokens, total_cache_read_tokens
        FROM conversations;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return [] }
        defer { sqlite3_finalize(stmt) }

        var rows: [StoredConversation] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let id = Self.columnString(stmt, 0)
            guard !id.isEmpty else { continue }
            rows.append(StoredConversation(
                id: id,
                title: Self.columnString(stmt, 1),
                projectName: Self.columnString(stmt, 2),
                projectId: Self.columnString(stmt, 3),
                dataDir: Self.columnString(stmt, 4),
                stepCount: Int(sqlite3_column_int(stmt, 5)),
                createdAt: Self.columnOptionalDate(stmt, 6),
                lastModifiedAt: Self.columnOptionalDate(stmt, 7),
                lastUserInputAt: Self.columnOptionalDate(stmt, 8),
                transcriptMtime: Self.columnOptionalDouble(stmt, 9),
                transcriptSize: Self.columnOptionalInt64(stmt, 10),
                parserVersion: Int(sqlite3_column_int(stmt, 11)),
                totalUserMessages: Int(sqlite3_column_int(stmt, 12)),
                totalAssistantMessages: Int(sqlite3_column_int(stmt, 13)),
                totalAgentTurns: Int(sqlite3_column_int(stmt, 14)),
                totalToolSteps: Int(sqlite3_column_int(stmt, 15)),
                totalInputTokens: sqlite3_column_int64(stmt, 16),
                totalOutputTokens: sqlite3_column_int64(stmt, 17),
                totalCacheReadTokens: sqlite3_column_int64(stmt, 18)
            ))
        }
        return rows
    }

    private func loadAllActiveDayKeys(from db: OpaquePointer) -> Set<String> {
        let sql = "SELECT DISTINCT day_key FROM conversation_daily WHERE user_messages > 0 OR assistant_messages > 0 OR tool_steps > 0;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return [] }
        defer { sqlite3_finalize(stmt) }

        var keys = Set<String>()
        while sqlite3_step(stmt) == SQLITE_ROW {
            let dk = Self.columnString(stmt, 0)
            if !dk.isEmpty { keys.insert(dk) }
        }
        return keys
    }

    private func loadDailyTallies(
        from db: OpaquePointer,
        sinceDayKey: String,
        into out: inout [String: [String: DayTally]]
    ) {
        let sql = """
        SELECT conversation_id, day_key, user_messages, assistant_messages,
               agent_turns, tool_steps, input_tokens, output_tokens, cache_read_tokens
        FROM conversation_daily
        WHERE day_key >= ?;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return }
        defer { sqlite3_finalize(stmt) }

        sqlite3_bind_text(stmt, 1, (sinceDayKey as NSString).utf8String, -1, SQLITE_TRANSIENT_ANALYTICS)

        while sqlite3_step(stmt) == SQLITE_ROW {
            let cid = Self.columnString(stmt, 0)
            let dk = Self.columnString(stmt, 1)
            guard !cid.isEmpty, !dk.isEmpty else { continue }
            var t = DayTally()
            t.userMessages = Int(sqlite3_column_int(stmt, 2))
            t.assistantMessages = Int(sqlite3_column_int(stmt, 3))
            t.agentTurns = Int(sqlite3_column_int(stmt, 4))
            t.toolSteps = Int(sqlite3_column_int(stmt, 5))
            t.inputTokens = sqlite3_column_int64(stmt, 6)
            t.outputTokens = sqlite3_column_int64(stmt, 7)
            t.cacheReadTokens = sqlite3_column_int64(stmt, 8)
            out[cid, default: [:]][dk] = t
        }
    }

    private func loadHourlyTallies(
        from db: OpaquePointer,
        sinceDayKey: String?,
        allowedDays: Set<String>?,
        userOut: inout [Int],
        assistantOut: inout [Int]
    ) {
        let sql: String
        if sinceDayKey != nil {
            sql = """
            SELECT day_key, hour, SUM(user_messages), SUM(assistant_messages)
            FROM conversation_hourly
            WHERE day_key >= ?
            GROUP BY day_key, hour;
            """
        } else {
            sql = """
            SELECT '', hour, SUM(user_messages), SUM(assistant_messages)
            FROM conversation_hourly
            GROUP BY hour;
            """
        }

        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return }
        defer { sqlite3_finalize(stmt) }

        if let since = sinceDayKey {
            sqlite3_bind_text(stmt, 1, (since as NSString).utf8String, -1, SQLITE_TRANSIENT_ANALYTICS)
        }

        while sqlite3_step(stmt) == SQLITE_ROW {
            if let allowed = allowedDays {
                let dk = Self.columnString(stmt, 0)
                guard allowed.contains(dk) else { continue }
            }
            let hr = Int(sqlite3_column_int(stmt, 1))
            guard hr >= 0 && hr < 24 else { continue }
            userOut[hr] += Int(sqlite3_column_int(stmt, 2))
            assistantOut[hr] += Int(sqlite3_column_int(stmt, 3))
        }
    }

    private func countStoredConversations(in db: OpaquePointer) -> Int {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT COUNT(*) FROM conversations;", -1, &stmt, nil) == SQLITE_OK, let stmt else { return 0 }
        defer { sqlite3_finalize(stmt) }
        return sqlite3_step(stmt) == SQLITE_ROW ? Int(sqlite3_column_int(stmt, 0)) : 0
    }

    // MARK: - Bulletproof Live Antigravity SQLite Loader (With WAL Lock Retry)

    private func loadSourceConversationRowsWithRetry() async -> (rows: [SourceConversationRow], failedDirs: [String]) {
        var byId: [String: SourceConversationRow] = [:]
        var failedDirs: [String] = []

        for dataDir in candidateDataDirs {
            let dbPath = "\(dataDir)/conversation_summaries.db"
            guard FileManager.default.fileExists(atPath: dbPath) else { continue }

            var loadedForDir: [SourceConversationRow]? = nil
            let backoffNs: [UInt64] = [100_000_000, 250_000_000, 500_000_000]

            for attempt in 0..<4 {
                if let batch = readSingleSourceDB(dbPath: dbPath, dataDir: dataDir) {
                    loadedForDir = batch
                    break
                }
                if attempt < backoffNs.count {
                    try? await Task.sleep(nanoseconds: backoffNs[attempt])
                }
            }

            if let rows = loadedForDir {
                for row in rows {
                    if let existing = byId[row.id] {
                        let existingDate = existing.lastModified ?? .distantPast
                        let newDate = row.lastModified ?? .distantPast
                        if newDate > existingDate {
                            byId[row.id] = row
                        }
                    } else {
                        byId[row.id] = row
                    }
                }
            } else {
                failedDirs.append(dataDir)
            }
        }

        let claudeRows = await MainActor.run {
            ClaudeCodeMonitor.shared.analyticsSourceRows()
        }
        for cc in claudeRows {
            byId[cc.id] = SourceConversationRow(
                id: cc.id,
                title: cc.title,
                projectName: cc.projectName,
                projectId: cc.projectId,
                stepCount: cc.stepCount,
                lastModified: cc.lastModified,
                lastUserInput: cc.lastModified,
                dataDir: cc.transcriptPath
            )
        }

        return (Array(byId.values), failedDirs)
    }

    private func parseClaudeTranscriptFile(
        path: String,
        mtime: TimeInterval,
        fileSize: Int64,
        calendar: Calendar,
        dayFormatter: DateFormatter
    ) -> ParsedTranscript? {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path), options: .mappedIfSafe) else {
            return nil
        }

        let isoBasic = ISO8601DateFormatter()
        isoBasic.formatOptions = [.withInternetDateTime]
        let isoFrac = ISO8601DateFormatter()
        isoFrac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]

        var createdAt: Date?
        var lastEventAt: Date?
        var byDay: [String: DayTally] = [:]
        var byDayHour: [String: [Int: HourTally]] = [:]
        var totalUser = 0
        var totalAssistant = 0
        var totalAgentTurns = 0
        var totalTools = 0
        var totalIn: Int64 = 0
        var totalOut: Int64 = 0
        var totalCache: Int64 = 0

        let content = String(decoding: data, as: UTF8.self)
        for line in content.components(separatedBy: "\n") where line.count > 20 && line.first == "{" {
            guard let lineData = line.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any],
                  let type = obj["type"] as? String else { continue }
            guard type == "user" || type == "assistant" else { continue }

            let eventDate: Date? = {
                if let ts = obj["timestamp"] as? String {
                    return isoFrac.date(from: ts) ?? isoBasic.date(from: ts)
                }
                return nil
            }()
            if let d = eventDate {
                if createdAt == nil || d < createdAt! { createdAt = d }
                if lastEventAt == nil || d > lastEventAt! { lastEventAt = d }
            }
            let dayKey = eventDate.map { dayFormatter.string(from: $0) }
            let hour = eventDate.map { calendar.component(.hour, from: $0) }

            if type == "user", (obj["parent_tool_use_id"] as? String) == nil, (obj["isSidechain"] as? Bool) != true {
                if let msg = obj["message"], ClaudeCodeSessionReader.extractCleanUserText(from: msg) != nil {
                    totalUser += 1
                    if let dk = dayKey {
                        byDay[dk, default: DayTally()].userMessages += 1
                        if let h = hour, h >= 0 && h < 24 {
                            byDayHour[dk, default: [:]][h, default: HourTally()].userMessages += 1
                        }
                    }
                }
            } else if type == "assistant", let msg = obj["message"] as? [String: Any] {
                totalAgentTurns += 1
                let usage = (msg["usage"] as? [String: Any]) ?? (obj["usage"] as? [String: Any]) ?? [:]
                let inTok = (usage["input_tokens"] as? NSNumber)?.int64Value ?? 0
                let cacheCreate = (usage["cache_creation_input_tokens"] as? NSNumber)?.int64Value ?? 0
                let cacheRead = (usage["cache_read_input_tokens"] as? NSNumber)?.int64Value ?? 0
                let outTok = (usage["output_tokens"] as? NSNumber)?.int64Value ?? 0

                let blocks = (msg["content"] as? [[String: Any]]) ?? []
                var hasVisibleText = false
                var turnToolCount = 0
                for b in blocks {
                    let bt = (b["type"] as? String) ?? ""
                    if bt == "text", let t = (b["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty {
                        hasVisibleText = true
                    } else if bt == "tool_use" {
                        turnToolCount += 1
                    }
                }
                let isTopLevel = (obj["parent_tool_use_id"] as? String) == nil && (obj["isSidechain"] as? Bool) != true
                if isTopLevel && hasVisibleText {
                    totalAssistant += 1
                }
                totalTools += turnToolCount
                totalIn += (inTok + cacheCreate)
                totalOut += outTok
                totalCache += cacheRead

                if let dk = dayKey {
                    var dt = byDay[dk, default: DayTally()]
                    dt.agentTurns += 1
                    if isTopLevel && hasVisibleText { dt.assistantMessages += 1 }
                    dt.toolSteps += turnToolCount
                    dt.inputTokens += (inTok + cacheCreate)
                    dt.outputTokens += outTok
                    dt.cacheReadTokens += cacheRead
                    byDay[dk] = dt
                    if isTopLevel && hasVisibleText, let h = hour, h >= 0 && h < 24 {
                        byDayHour[dk, default: [:]][h, default: HourTally()].assistantMessages += 1
                    }
                }
            }
        }

        return ParsedTranscript(
            mtime: mtime,
            fileSize: fileSize,
            createdAt: createdAt,
            lastEventAt: lastEventAt,
            byDay: byDay,
            byDayHour: byDayHour,
            totalUserMessages: totalUser,
            totalAssistantMessages: totalAssistant,
            totalAgentTurns: totalAgentTurns,
            totalToolSteps: totalTools,
            totalInputTokens: totalIn,
            totalOutputTokens: totalOut,
            totalCacheReadTokens: totalCache
        )
    }

    /// Reads all top-level conversations from a single `conversation_summaries.db`.
    /// Returns `nil` if the DB is busy, locked, or interrupted before `SQLITE_DONE`
    /// so the caller retries instead of silently accepting 0 or partial rows.
    private func readSingleSourceDB(dbPath: String, dataDir: String) -> [SourceConversationRow]? {
        var db: OpaquePointer?
        let rcOpen = sqlite3_open_v2(dbPath, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil)
        guard rcOpen == SQLITE_OK, let db else {
            if let db { sqlite3_close(db) }
            return nil
        }
        defer { sqlite3_close(db) }

        sqlite3_busy_timeout(db, 2000)

        let sql = """
        SELECT conversation_id, title, preview, step_count, workspace_uris, project_id,
               last_user_input_time, last_modified_time
        FROM conversation_summaries
        WHERE (parent_conversation_id IS NULL OR parent_conversation_id = '')
          AND nesting_depth = 0;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            return nil
        }
        defer { sqlite3_finalize(stmt) }

        var rows: [SourceConversationRow] = []
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_DONE {
                break
            }
            guard rc == SQLITE_ROW else {
                // SQLITE_BUSY / SQLITE_LOCKED / interrupted during WAL checkpoint -> retry!
                return nil
            }

            let id = Self.columnString(stmt, 0)
            guard !id.isEmpty else { continue }
            let isCliDir = dataDir.hasSuffix("/antigravity-cli")
            let stepCount = Int(sqlite3_column_int(stmt, 3))
            if isCliDir && stepCount <= 0 {
                // Skip 0-turn non-LLM CLI probes such as `agy -p /credits`
                continue
            }
            let rawTitle = Self.columnString(stmt, 1).trimmingCharacters(in: .whitespacesAndNewlines)
            let preview = Self.columnString(stmt, 2).trimmingCharacters(in: .whitespacesAndNewlines)
            let defaultTitle = isCliDir ? "Background CLI Task" : "Chat"
            let title = !rawTitle.isEmpty ? rawTitle : (!preview.isEmpty ? preview : defaultTitle)
            let workspaceUris = Self.columnString(stmt, 4)
            let projectId = Self.columnString(stmt, 5)
            let inputTimeStr = Self.columnString(stmt, 6)
            let modTimeStr = Self.columnString(stmt, 7)

            let parsedProj = Self.parseProjectName(workspaceUris)
            let projectName = (isCliDir && (parsedProj == "Global" || parsedProj == "lifelog-agy-json")) ? "Background CLI" : parsedProj
            let lastUserInput = Self.parseFastSQLiteDate(inputTimeStr)
            let lastModified = Self.parseFastSQLiteDate(modTimeStr)

            rows.append(SourceConversationRow(
                id: id,
                title: title,
                projectName: projectName,
                projectId: projectId,
                stepCount: stepCount,
                lastModified: lastModified,
                lastUserInput: lastUserInput,
                dataDir: dataDir
            ))
        }

        return rows
    }

    // MARK: - Fast, UTF-8 Safe Transcript Scanner (Accurate User vs Agent Messages)

    private func parseTranscriptFile(
        path: String,
        mtime: TimeInterval,
        fileSize: Int64,
        calendar: Calendar,
        dayFormatter: DateFormatter
    ) -> ParsedTranscript? {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path), options: .mappedIfSafe) else {
            return nil
        }

        var createdAt: Date?
        var lastEventAt: Date?
        var byDay: [String: DayTally] = [:]
        var byDayHour: [String: [Int: HourTally]] = [:]
        var totalUser = 0
        var totalAssistant = 0
        var totalAgentTurns = 0
        var totalTools = 0
        var totalIn: Int64 = 0
        var totalOut: Int64 = 0
        var totalCache: Int64 = 0

        let askQuestionNeedle: [UInt8] = Array("\"name\":\"ask_question\"".utf8)

        data.withUnsafeBytes { rawBuf in
            guard let basePtr = rawBuf.bindMemory(to: UInt8.self).baseAddress else { return }
            let count = rawBuf.count
            var lineStart = 0

            while lineStart < count {
                let lineEnd: Int
                if let nlPtr = memchr(basePtr + lineStart, 0x0A, count - lineStart) {
                    lineEnd = UnsafePointer(nlPtr.assumingMemoryBound(to: UInt8.self)) - basePtr
                } else {
                    lineEnd = count
                }

                let lineLen = lineEnd - lineStart
                if lineLen > 24 {
                    // Use 1536 bytes (covers long error fields before created_at AND content header)
                    // and String(decoding:as:) so splitting mid-UTF-8 multi-byte codepoints NEVER returns nil!
                    let headerLen = min(lineLen, 1536)
                    let headerSlice = UnsafeBufferPointer(start: basePtr + lineStart, count: headerLen)
                    let header = String(decoding: headerSlice, as: UTF8.self)

                    if let parsedLine = Self.parseTranscriptHeader(
                        header,
                        fullLinePtr: basePtr + lineStart,
                        fullLineLen: lineLen,
                        askQuestionNeedle: askQuestionNeedle
                    ) {
                        let eventDate = parsedLine.date
                        if let d = eventDate {
                            if createdAt == nil || d < createdAt! { createdAt = d }
                            if lastEventAt == nil || d > lastEventAt! { lastEventAt = d }
                        }

                        let dayKey = eventDate.map { dayFormatter.string(from: $0) }
                        let hour = eventDate.map { calendar.component(.hour, from: $0) }

                        switch parsedLine.kind {
                        case .userMessage:
                            totalUser += 1
                            if let dk = dayKey {
                                byDay[dk, default: DayTally()].userMessages += 1
                                if let h = hour, h >= 0 && h < 24 {
                                    byDayHour[dk, default: [:]][h, default: HourTally()].userMessages += 1
                                }
                            }

                        case .plannerResponse(let isVisibleReply):
                            totalAgentTurns += 1
                            totalIn += parsedLine.inputTokens
                            totalOut += parsedLine.outputTokens
                            totalCache += parsedLine.cacheReadTokens
                            if isVisibleReply {
                                totalAssistant += 1
                            }
                            if let dk = dayKey {
                                var t = byDay[dk] ?? DayTally()
                                t.agentTurns += 1
                                if isVisibleReply {
                                    t.assistantMessages += 1
                                }
                                t.inputTokens += parsedLine.inputTokens
                                t.outputTokens += parsedLine.outputTokens
                                t.cacheReadTokens += parsedLine.cacheReadTokens
                                byDay[dk] = t

                                if isVisibleReply, let h = hour, h >= 0 && h < 24 {
                                    byDayHour[dk, default: [:]][h, default: HourTally()].assistantMessages += 1
                                }
                            }

                        case .toolStep:
                            totalTools += 1
                            if let dk = dayKey {
                                byDay[dk, default: DayTally()].toolSteps += 1
                            }

                        case .other:
                            break
                        }
                    }
                }

                lineStart = lineEnd + 1
            }
        }

        return ParsedTranscript(
            mtime: mtime,
            fileSize: fileSize,
            createdAt: createdAt,
            lastEventAt: lastEventAt,
            byDay: byDay,
            byDayHour: byDayHour,
            totalUserMessages: totalUser,
            totalAssistantMessages: totalAssistant,
            totalAgentTurns: totalAgentTurns,
            totalToolSteps: totalTools,
            totalInputTokens: totalIn,
            totalOutputTokens: totalOut,
            totalCacheReadTokens: totalCache
        )
    }

    private enum LineKind {
        case userMessage
        case plannerResponse(isVisibleReply: Bool)
        case toolStep
        case other
    }

    private struct ParsedLineHeader {
        let kind: LineKind
        let date: Date?
        let inputTokens: Int64
        let outputTokens: Int64
        let cacheReadTokens: Int64
    }

    private static func parseTranscriptHeader(
        _ header: String,
        fullLinePtr: UnsafePointer<UInt8>,
        fullLineLen: Int,
        askQuestionNeedle: [UInt8]
    ) -> ParsedLineHeader? {
        let kind: LineKind
        var isPlanner = false

        if header.contains("\"type\":\"USER_INPUT\"") {
            if header.contains("\"source\":\"SYSTEM\"") {
                kind = .other
            } else if hasNonEmptyJSONStringField(in: header, key: "\"content\":\"") || header.contains("\"media\":[") {
                kind = .userMessage
            } else {
                kind = .other
            }
        } else if header.contains("\"type\":\"PLANNER_RESPONSE\"") {
            isPlanner = true
            let hasContent = hasNonEmptyJSONStringField(in: header, key: "\"content\":\"")
            let hasMedia = header.contains("\"media\":[")
            let hasAskQuestion: Bool
            if hasContent || hasMedia {
                hasAskQuestion = false
            } else {
                hasAskQuestion = askQuestionNeedle.withUnsafeBufferPointer { needleBuf in
                    guard let needleBase = needleBuf.baseAddress else { return false }
                    return memmem(fullLinePtr, fullLineLen, needleBase, needleBuf.count) != nil
                }
            }
            kind = .plannerResponse(isVisibleReply: hasContent || hasMedia || hasAskQuestion)
        } else if header.contains("\"type\":\"GENERIC\"") {
            kind = .toolStep
        } else {
            return nil
        }

        let date = extractISO8601Date(from: header, key: "\"created_at\":\"")
        let inTok: Int64 = isPlanner ? extractInt64(from: header, key: "\"input_tokens\":") : 0
        let outTok: Int64 = isPlanner ? extractInt64(from: header, key: "\"output_tokens\":") : 0
        let cacheTok: Int64 = isPlanner ? extractInt64(from: header, key: "\"cache_read_tokens\":") : 0

        return ParsedLineHeader(
            kind: kind,
            date: date,
            inputTokens: inTok,
            outputTokens: outTok,
            cacheReadTokens: cacheTok
        )
    }

    /// Checks whether a JSON string field like `"content":"..."` exists in `header`
    /// and contains at least one non-whitespace character.
    private static func hasNonEmptyJSONStringField(in text: String, key: String) -> Bool {
        guard let range = text.range(of: key) else { return false }
        var idx = range.upperBound
        while idx < text.endIndex {
            let ch = text[idx]
            if ch == "\"" {
                // Reached closing quote without finding non-whitespace content
                return false
            }
            if ch == "\\" {
                let nextIdx = text.index(after: idx)
                guard nextIdx < text.endIndex else { return true }
                let escaped = text[nextIdx]
                if escaped == "n" || escaped == "r" || escaped == "t" {
                    idx = text.index(after: nextIdx)
                    continue
                }
                // Any other escaped character (quote, unicode, backslash, etc.) is visible content
                return true
            }
            if ch == " " || ch == "\t" || ch == "\n" || ch == "\r" {
                idx = text.index(after: idx)
                continue
            }
            return true
        }
        // Header truncated inside content after only whitespace — treat as non-empty if very long
        return false
    }

    private static func extractInt64(from text: String, key: String) -> Int64 {
        guard let range = text.range(of: key) else { return 0 }
        var idx = range.upperBound
        var val: Int64 = 0
        var hasDigit = false
        while idx < text.endIndex {
            let ch = text[idx]
            if let ascii = ch.asciiValue, ascii >= 48 && ascii <= 57 {
                val = val * 10 + Int64(ascii - 48)
                hasDigit = true
            } else {
                break
            }
            idx = text.index(after: idx)
        }
        return hasDigit ? val : 0
    }

    /// Ultra-fast UTC ISO-8601 parser for `"YYYY-MM-DDTHH:MM:SSZ"` (or with fractional seconds).
    private static func extractISO8601Date(from text: String, key: String) -> Date? {
        guard let range = text.range(of: key) else { return nil }
        let start = range.upperBound
        guard let end = text[start...].firstIndex(of: "\"") else { return nil }
        return parseFastISODate(String(text[start..<end]))
    }

    private static func parseFastSQLiteDate(_ raw: String) -> Date? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 19, !trimmed.hasPrefix("0001-") else { return nil }
        return parseFastISODate(trimmed)
    }

    /// Parses `"YYYY-MM-DDTHH:MM:SS..."` or `"YYYY-MM-DD HH:MM:SS..."` in UTC using `timegm`.
    private static func parseFastISODate(_ str: String) -> Date? {
        let bytes = Array(str.utf8)
        guard bytes.count >= 19 else { return nil }

        func digit(_ i: Int) -> Int? {
            let b = bytes[i]
            return (b >= 48 && b <= 57) ? Int(b - 48) : nil
        }

        guard let y1 = digit(0), let y2 = digit(1), let y3 = digit(2), let y4 = digit(3),
              let m1 = digit(5), let m2 = digit(6),
              let d1 = digit(8), let d2 = digit(9),
              let h1 = digit(11), let h2 = digit(12),
              let mi1 = digit(14), let mi2 = digit(15),
              let s1 = digit(17), let s2 = digit(18) else {
            return nil
        }

        let year = y1 * 1000 + y2 * 100 + y3 * 10 + y4
        let month = m1 * 10 + m2
        let day = d1 * 10 + d2
        let hour = h1 * 10 + h2
        let minute = mi1 * 10 + mi2
        let second = s1 * 10 + s2

        guard year >= 2020 && year <= 2100 && month >= 1 && month <= 12 && day >= 1 && day <= 31 else {
            return nil
        }

        var tmVal = tm()
        tmVal.tm_year = Int32(year - 1900)
        tmVal.tm_mon = Int32(month - 1)
        tmVal.tm_mday = Int32(day)
        tmVal.tm_hour = Int32(hour)
        tmVal.tm_min = Int32(minute)
        tmVal.tm_sec = Int32(second)

        let epoch = timegm(&tmVal)
        guard epoch > 0 else { return nil }
        return Date(timeIntervalSince1970: TimeInterval(epoch))
    }

    // MARK: - Helpers

    private static func normalizedRangeDays(_ raw: Int) -> Int {
        switch raw {
        case ...7: return 7
        case 8...14: return 14
        case 15...30: return 30
        default: return 90
        }
    }

    private static func mondayBasedWeekdayIndex(for date: Date, calendar: Calendar) -> Int {
        let wd = calendar.component(.weekday, from: date)
        return (wd + 5) % 7
    }

    private static func computeStreaks(
        activeDayKeys: Set<String>,
        todayStart: Date,
        calendar: Calendar,
        dayFormatter: DateFormatter
    ) -> (current: Int, longest: Int) {
        guard !activeDayKeys.isEmpty else { return (0, 0) }

        var current = 0
        let todayKey = dayFormatter.string(from: todayStart)
        var probeDate = activeDayKeys.contains(todayKey)
            ? todayStart
            : (calendar.date(byAdding: .day, value: -1, to: todayStart) ?? todayStart)

        while true {
            let key = dayFormatter.string(from: probeDate)
            if activeDayKeys.contains(key) {
                current += 1
                guard let prev = calendar.date(byAdding: .day, value: -1, to: probeDate) else { break }
                probeDate = prev
            } else {
                break
            }
        }

        let sortedDays = activeDayKeys.compactMap { dayFormatter.date(from: $0) }.sorted()
        var longest = 0
        var run = 0
        var prevDay: Date?
        for d in sortedDays {
            if let p = prevDay,
               let nextExpected = calendar.date(byAdding: .day, value: 1, to: p),
               calendar.isDate(d, inSameDayAs: nextExpected) {
                run += 1
            } else {
                run = 1
            }
            if run > longest { longest = run }
            prevDay = d
        }

        return (current, longest)
    }

    private static func parseProjectName(_ rawJson: String) -> String {
        guard !rawJson.isEmpty,
              let data = rawJson.data(using: .utf8),
              let uris = try? JSONSerialization.jsonObject(with: data) as? [String],
              let first = uris.first else {
            return "Global"
        }
        let path: String
        if let url = URL(string: first), url.isFileURL {
            path = url.path
        } else {
            path = first.replacingOccurrences(of: "file://", with: "")
        }
        let name = (path as NSString).lastPathComponent
        return name.isEmpty ? "Workspace" : name
    }

    private static func columnString(_ stmt: OpaquePointer, _ index: Int32) -> String {
        guard let cStr = sqlite3_column_text(stmt, index) else { return "" }
        return String(cString: cStr)
    }

    private static func columnOptionalDouble(_ stmt: OpaquePointer, _ index: Int32) -> Double? {
        guard sqlite3_column_type(stmt, index) != SQLITE_NULL else { return nil }
        return sqlite3_column_double(stmt, index)
    }

    private static func columnOptionalInt64(_ stmt: OpaquePointer, _ index: Int32) -> Int64? {
        guard sqlite3_column_type(stmt, index) != SQLITE_NULL else { return nil }
        return sqlite3_column_int64(stmt, index)
    }

    private static func columnOptionalDate(_ stmt: OpaquePointer, _ index: Int32) -> Date? {
        guard let epoch = columnOptionalDouble(stmt, index), epoch > 0 else { return nil }
        return Date(timeIntervalSince1970: epoch)
    }

    private static func bindOptionalDouble(_ stmt: OpaquePointer, _ index: Int32, _ value: Double?) {
        if let v = value {
            sqlite3_bind_double(stmt, index, v)
        } else {
            sqlite3_bind_null(stmt, index)
        }
    }

    private static func bindOptionalInt64(_ stmt: OpaquePointer, _ index: Int32, _ value: Int64?) {
        if let v = value {
            sqlite3_bind_int64(stmt, index, v)
        } else {
            sqlite3_bind_null(stmt, index)
        }
    }

    private static func makeDayKeyFormatter() -> DateFormatter {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone.current
        f.dateFormat = "yyyy-MM-dd"
        return f
    }

    private static func makeDayLabelFormatter() -> DateFormatter {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone.current
        f.dateFormat = "MMM d"
        return f
    }

    private static func makeISOFormatter() -> ISO8601DateFormatter {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }
}
