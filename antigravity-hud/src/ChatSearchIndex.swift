import Foundation
import SQLite3

/// Full-text chat search across every local agent transcript store on this Mac:
///
/// 1. Live Antigravity: `~/.gemini/antigravity/conversation_summaries.db`
///    (`conversation_summaries` metadata + the `conversations_fts` FTS5 body index).
/// 2. Vault archive: `~/.gemini/antigravity/vault/summaries_archive.db`, the only place where
///    conversations pruned by `trajectorystore.PruneAll` (~500 newest kept) still survive.
/// 3. Claude Code: `~/.claude/projects/<slug>/<session>.jsonl` plus
///    `<slug>/<session>/subagents/*.jsonl`, scanned newest-first inside a hard byte/time budget.
///
/// Everything here is pure Foundation + SQLite and must only ever run off `@MainActor`
/// (LESSONS_LEARNED sections 34 and 49: SQLite and transcript scanning on the main actor cost
/// 1 to 3 second UI stalls). `WatchBridgeServer` hops into `Task.detached` before calling in.
///
/// SQLite is always opened `SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX` with a short busy timeout
/// so a search never takes a lock Antigravity needs.

private let chatSearchSQLiteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

// MARK: - Request & Result Contract

enum ChatSearchEngineFilter: String, Sendable {
    case all
    case antigravity
    case claudeCode

    static func parse(_ raw: String) -> ChatSearchEngineFilter {
        let clean = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch clean {
        case "antigravity", "agy":
            return .antigravity
        case "claude_code", "claude", "claudecode", "cc":
            return .claudeCode
        default:
            return .all
        }
    }

    var includesAntigravity: Bool { self != .claudeCode }
    var includesClaudeCode: Bool { self != .antigravity }
}

enum ChatSearchSourceFilter: String, Sendable {
    case all
    case live
    case vault

    static func parse(_ raw: String) -> ChatSearchSourceFilter {
        let clean = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch clean {
        case "live":
            return .live
        case "vault", "archive":
            return .vault
        default:
            return .all
        }
    }

    var includesLive: Bool { self != .vault }
    var includesVault: Bool { self != .live }
}

struct ChatSearchRequest: Sendable {
    /// Exactly what the phone typed, trimmed.
    let rawQuery: String
    /// Lowercased, whitespace-collapsed form used for phrase matching.
    let phrase: String
    /// Lowercased search terms, longest first, capped so a pasted paragraph cannot explode the scan.
    let tokens: [String]
    let limit: Int
    let engine: ChatSearchEngineFilter
    let source: ChatSearchSourceFilter

    static let maxTokens: Int = 6
    static let maxTokenLength: Int = 48

    init(rawQuery: String, limit: Int, engine: ChatSearchEngineFilter, source: ChatSearchSourceFilter) {
        let trimmed = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        self.rawQuery = String(trimmed.prefix(240))
        let lowered = self.rawQuery.lowercased()
        var collapsed = ""
        var lastWasSpace = false
        for ch in lowered {
            if ch.isWhitespace {
                if !lastWasSpace && !collapsed.isEmpty { collapsed.append(" ") }
                lastWasSpace = true
            } else {
                collapsed.append(ch)
                lastWasSpace = false
            }
        }
        self.phrase = collapsed.trimmingCharacters(in: .whitespaces)
        var parsed: [String] = []
        for piece in self.phrase.split(separator: " ") {
            let token = String(piece.prefix(ChatSearchRequest.maxTokenLength))
            if token.isEmpty { continue }
            if parsed.contains(token) { continue }
            parsed.append(token)
            if parsed.count >= ChatSearchRequest.maxTokens { break }
        }
        self.tokens = parsed.sorted { $0.count > $1.count }
        self.limit = max(1, min(limit, 100))
        self.engine = engine
        self.source = source
    }

    var isEmpty: Bool { tokens.isEmpty }

    var cacheKey: String {
        "\(phrase)\u{1F}\(engine.rawValue)\u{1F}\(source.rawValue)\u{1F}\(limit)"
    }
}

struct ChatSearchHit: Sendable {
    var chatId: String
    var engine: String
    var title: String
    var projectId: String
    var projectName: String
    /// Filled off the main actor, then turned into `projectName` by the canonical
    /// `@MainActor` project resolver so labels match the rest of the bridge.
    var workspacePath: String
    var updatedAt: Date
    var source: String
    var matchedIn: String
    var snippet: String
    var score: Double
    var openable: Bool
}

struct ChatSearchOutcome: Sendable {
    var hits: [ChatSearchHit]
    var truncated: Bool

    static let empty = ChatSearchOutcome(hits: [], truncated: false)
}

// MARK: - Scan Budgets

enum ChatSearchBudget {
    /// Head of a single Claude Code transcript (the opening prompt that defines the chat).
    static let claudeHeadBytesPerFile: Int = 262_144
    /// Tail of a single Claude Code transcript we are willing to read (newest turns matter most).
    static let claudeTailBytesPerFile: Int = 1_048_576
    /// Hard ceiling on bytes read per uncached Claude Code query.
    static let claudeTotalBytes: Int = 50_331_648
    static let claudeMaxFiles: Int = 420
    /// Wall-clock budget for the Claude Code byte scan.
    static let claudeDeadline: TimeInterval = 0.22
    /// Guards against a query term that appears hundreds of times inside tool-result noise.
    static let claudeMatchAttemptsPerFile: Int = 8
    /// A single JSONL record larger than this is skipped instead of JSON-parsed.
    static let claudeMaxRecordBytes: Int = 1_048_576
    static let antigravityMetadataRows: Int = 200
    static let antigravityBodyRows: Int = 150
    static let maxHitsKept: Int = 400
}

// MARK: - Antigravity / Vault Scan Context

struct ChatSearchAntigravityContext: Sendable {
    /// `conversation_summaries.db` for every Antigravity client profile on this Mac.
    var liveSummariesPaths: [String]
    /// `vault/summaries_archive.db`, written by `antigravity_chat_vault.py`.
    var vaultSummariesPath: String
    /// Chats the person deleted on the phone or desktop, never resurfaced by search.
    var excludedIds: Set<String>

    init(liveSummariesPaths: [String], vaultSummariesPath: String, excludedIds: Set<String>) {
        self.liveSummariesPaths = liveSummariesPaths
        self.vaultSummariesPath = vaultSummariesPath
        self.excludedIds = excludedIds
    }
}

// MARK: - Claude Code Scan Context

struct ChatSearchClaudeEntry: Sendable {
    var sessionId: String
    var title: String
    var cwd: String
    var summaryText: String
    var actionText: String
    var lastModifiedAt: Date
}

struct ChatSearchClaudeContext: Sendable {
    var transcriptsRoot: String
    /// Session metadata keyed by raw session UUID, reused from `ClaudeCodeSessionReader`.
    var entries: [String: ChatSearchClaudeEntry]
    var excludedIds: Set<String>

    init(transcriptsRoot: String, entries: [String: ChatSearchClaudeEntry], excludedIds: Set<String>) {
        self.transcriptsRoot = transcriptsRoot
        self.entries = entries
        self.excludedIds = excludedIds
    }
}

// MARK: - Short-Lived Result Cache

/// Keyed by (query, engine, source, limit) so the phone can type with a debounce without
/// rescanning 2 GB of transcripts on every keystroke.
actor ChatSearchIndex {
    static let shared = ChatSearchIndex()

    private struct CacheEntry {
        let storedAt: Date
        let outcome: ChatSearchOutcome
    }

    private var entries: [String: CacheEntry] = [:]
    private var insertionOrder: [String] = []
    private let ttl: TimeInterval = 20.0
    private let maxEntries: Int = 64

    func cachedOutcome(for key: String, now: Date = Date()) -> ChatSearchOutcome? {
        guard let entry = entries[key] else { return nil }
        if now.timeIntervalSince(entry.storedAt) > ttl {
            entries.removeValue(forKey: key)
            insertionOrder.removeAll { $0 == key }
            return nil
        }
        return entry.outcome
    }

    func store(_ outcome: ChatSearchOutcome, for key: String, now: Date = Date()) {
        if entries[key] == nil {
            insertionOrder.append(key)
        }
        entries[key] = CacheEntry(storedAt: now, outcome: outcome)
        while insertionOrder.count > maxEntries {
            let oldest = insertionOrder.removeFirst()
            entries.removeValue(forKey: oldest)
        }
    }

    func purge() {
        entries.removeAll()
        insertionOrder.removeAll()
    }
}

// MARK: - Engine

enum ChatSearchEngine {

    // MARK: Merging & ranking

    /// Collapses hits for the same chat (a chat can match in the live store and the vault),
    /// ranks by blended relevance/recency, and truncates to `limit`.
    static func finalize(
        _ hits: [ChatSearchHit],
        request: ChatSearchRequest,
        scanTruncated: Bool
    ) -> ChatSearchOutcome {
        var best: [String: ChatSearchHit] = [:]
        for hit in hits {
            guard let existing = best[hit.chatId] else {
                best[hit.chatId] = hit
                continue
            }
            if shouldReplace(existing: existing, with: hit) {
                best[hit.chatId] = hit
            }
        }
        let ranked: [ChatSearchHit] = best.values.sorted { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt > rhs.updatedAt }
            return lhs.chatId < rhs.chatId
        }
        let truncated: Bool = scanTruncated || ranked.count > request.limit
        return ChatSearchOutcome(hits: Array(ranked.prefix(request.limit)), truncated: truncated)
    }

    private static func shouldReplace(existing: ChatSearchHit, with candidate: ChatSearchHit) -> Bool {
        // A live hit always wins over the same chat found in the vault snapshot.
        if existing.source == "live" && candidate.source == "vault" { return false }
        if existing.source == "vault" && candidate.source == "live" { return true }
        if candidate.score != existing.score { return candidate.score > existing.score }
        return candidate.snippet.count > existing.snippet.count
    }

    static func score(
        matchedIn: String,
        phraseHit: Bool,
        tokenCoverage: Double,
        relevance: Double,
        updatedAt: Date,
        now: Date,
        isLive: Bool
    ) -> Double {
        var value: Double
        switch matchedIn {
        case "title": value = 10.0
        case "summary": value = 7.0
        default: value = 5.0
        }
        if phraseHit { value += 4.0 }
        value += 3.0 * max(0.0, min(1.0, tokenCoverage))
        value += 4.0 * max(0.0, min(1.0, relevance))
        let ageDays: Double = max(0.0, now.timeIntervalSince(updatedAt) / 86_400.0)
        value += 6.0 * exp(-ageDays / 30.0)
        if isLive { value += 0.5 }
        return (value * 100.0).rounded() / 100.0
    }

    // MARK: Text helpers

    /// Strips markdown fences, control characters and zero-width padding, then collapses runs of
    /// whitespace so a snippet reads as one plain line on the phone.
    static func plainText(_ raw: String) -> String {
        var source = raw.replacingOccurrences(of: "~~~", with: " ")
        source = source.replacingOccurrences(of: "```", with: " ")
        var out = ""
        out.reserveCapacity(source.count)
        var lastWasSpace = true
        for scalar in source.unicodeScalars {
            if scalar == "`" {
                continue
            }
            if scalar.properties.generalCategory == .control || scalar.value == 0x7F {
                if !lastWasSpace && !out.isEmpty { out.append(" ") }
                lastWasSpace = true
                continue
            }
            if scalar.value == 0x200B || scalar.value == 0x200C || scalar.value == 0x200D
                || scalar.value == 0x202F || scalar.value == 0xFEFF {
                continue
            }
            if scalar.properties.isWhitespace {
                if !lastWasSpace && !out.isEmpty { out.append(" ") }
                lastWasSpace = true
                continue
            }
            out.unicodeScalars.append(scalar)
            lastWasSpace = false
        }
        return out.trimmingCharacters(in: .whitespaces)
    }

    static func matchRange(in text: String, request: ChatSearchRequest) -> Range<String.Index>? {
        let options: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]
        if !request.phrase.isEmpty, let hit = text.range(of: request.phrase, options: options) {
            return hit
        }
        for token in request.tokens {
            if let hit = text.range(of: token, options: options) { return hit }
        }
        return nil
    }

    static func containsAllTokens(_ text: String, request: ChatSearchRequest) -> Bool {
        let options: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]
        for token in request.tokens where text.range(of: token, options: options) == nil {
            return false
        }
        return true
    }

    static func tokenCoverage(_ text: String, request: ChatSearchRequest) -> Double {
        guard !request.tokens.isEmpty else { return 0.0 }
        let options: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]
        var found = 0
        for token in request.tokens where text.range(of: token, options: options) != nil {
            found += 1
        }
        return Double(found) / Double(request.tokens.count)
    }

    /// Plain-text window around the match, never longer than 240 characters and never cut inside a
    /// UTF-8 codepoint (every slice here is taken on `String.Index`, so a Cyrillic or emoji
    /// character is always kept whole). See LESSONS_LEARNED section 4.
    static func buildSnippet(from rawText: String, request: ChatSearchRequest) -> String {
        guard !rawText.isEmpty else { return "" }
        var hadPrefix = false
        var hadSuffix = false
        let window: Substring
        if let hit = matchRange(in: rawText, request: request) {
            let lower = rawText.index(hit.lowerBound, offsetBy: -220, limitedBy: rawText.startIndex)
                ?? rawText.startIndex
            let upper = rawText.index(hit.upperBound, offsetBy: 320, limitedBy: rawText.endIndex)
                ?? rawText.endIndex
            hadPrefix = lower > rawText.startIndex
            hadSuffix = upper < rawText.endIndex
            window = rawText[lower..<upper]
        } else {
            let upper = rawText.index(rawText.startIndex, offsetBy: 540, limitedBy: rawText.endIndex)
                ?? rawText.endIndex
            hadSuffix = upper < rawText.endIndex
            window = rawText[rawText.startIndex..<upper]
        }

        var cleaned = plainText(String(window))
        let maxChars = 238
        if cleaned.count > maxChars {
            var start = cleaned.startIndex
            if let hit = matchRange(in: cleaned, request: request) {
                start = cleaned.index(hit.lowerBound, offsetBy: -70, limitedBy: cleaned.startIndex)
                    ?? cleaned.startIndex
            }
            let end = cleaned.index(start, offsetBy: maxChars, limitedBy: cleaned.endIndex) ?? cleaned.endIndex
            if start > cleaned.startIndex { hadPrefix = true }
            if end < cleaned.endIndex { hadSuffix = true }
            cleaned = String(cleaned[start..<end])
        }
        cleaned = cleaned.trimmingCharacters(in: .whitespaces)
        if cleaned.isEmpty { return "" }
        var result = cleaned
        if hadPrefix { result = "…" + result }
        if hadSuffix { result += "…" }
        if result.count > 240 {
            result = String(result.prefix(240))
        }
        return result
    }

    // MARK: Case-folded byte search (Boyer-Moore-Horspool)

    /// ASCII case is folded on compare. Non-ASCII scripts (Cyrillic, CJK) have no per-byte case
    /// mapping, so `caseVariants` hands the scanner every spelling worth matching.
    struct ByteNeedle {
        let bytes: [UInt8]
        let skip: [Int]

        init?(_ text: String) {
            let folded: [UInt8] = Array(text.utf8).map { ChatSearchEngine.foldASCII($0) }
            guard !folded.isEmpty else { return nil }
            var table = [Int](repeating: folded.count, count: 256)
            if folded.count > 1 {
                for index in 0..<(folded.count - 1) {
                    table[Int(folded[index])] = folded.count - 1 - index
                }
            }
            self.bytes = folded
            self.skip = table
        }
    }

    static func foldASCII(_ byte: UInt8) -> UInt8 {
        (byte >= 65 && byte <= 90) ? byte + 32 : byte
    }

    static func caseVariants(of token: String) -> [String] {
        var variants: [String] = [token]
        let upper = token.uppercased()
        if upper != token { variants.append(upper) }
        let capitalized = token.prefix(1).uppercased() + token.dropFirst()
        if capitalized != token && capitalized != upper { variants.append(capitalized) }
        return variants
    }

    static func needles(for token: String) -> [ByteNeedle] {
        let isASCII = token.utf8.allSatisfy { $0 < 0x80 }
        if isASCII {
            return ByteNeedle(token).map { [$0] } ?? []
        }
        return caseVariants(of: token).compactMap { ByteNeedle($0) }
    }

    static func findBytes(
        _ haystack: UnsafeRawBufferPointer,
        needle: ByteNeedle,
        from startIndex: Int
    ) -> Int? {
        let total = haystack.count
        let length = needle.bytes.count
        guard length > 0, total >= length, startIndex >= 0 else { return nil }
        var cursor = startIndex
        while cursor + length <= total {
            var offset = length - 1
            while offset >= 0 && foldASCII(haystack[cursor + offset]) == needle.bytes[offset] {
                offset -= 1
            }
            if offset < 0 { return cursor }
            let lastByte = foldASCII(haystack[cursor + length - 1])
            cursor += needle.skip[Int(lastByte)]
        }
        return nil
    }

    static func findAnyNeedle(
        _ haystack: UnsafeRawBufferPointer,
        needles list: [ByteNeedle],
        from startIndex: Int
    ) -> Int? {
        var best: Int? = nil
        for needle in list {
            guard let found = findBytes(haystack, needle: needle, from: startIndex) else { continue }
            if best == nil || found < (best ?? 0) { best = found }
        }
        return best
    }

    // MARK: UTC timestamp parsing

    /// Parses the two shapes Antigravity writes into `last_modified_time`:
    /// `2026-12-30 03:30:03.232637+00:00` and `2026-12-30T03:30:03Z`. Always UTC.
    static func parseUTCTimestamp(_ raw: String) -> Date? {
        let bytes = Array(raw.utf8)
        guard bytes.count >= 19 else { return nil }
        func digits(_ start: Int, _ count: Int) -> Int? {
            var value = 0
            for index in start..<(start + count) {
                guard index < bytes.count else { return nil }
                let byte = bytes[index]
                guard byte >= 48 && byte <= 57 else { return nil }
                value = value * 10 + Int(byte - 48)
            }
            return value
        }
        guard let year = digits(0, 4),
              let month = digits(5, 2),
              let day = digits(8, 2),
              let hour = digits(11, 2),
              let minute = digits(14, 2),
              let second = digits(17, 2) else { return nil }
        var parts = tm()
        parts.tm_year = Int32(year - 1900)
        parts.tm_mon = Int32(month - 1)
        parts.tm_mday = Int32(day)
        parts.tm_hour = Int32(hour)
        parts.tm_min = Int32(minute)
        parts.tm_sec = Int32(second)
        let seconds = timegm(&parts)
        guard seconds > 0 else { return nil }
        return Date(timeIntervalSince1970: TimeInterval(seconds))
    }

    static func firstWorkspacePath(fromJSON raw: String) -> String {
        guard !raw.isEmpty, let data = raw.data(using: .utf8) else { return "" }
        guard let uris = try? JSONSerialization.jsonObject(with: data) as? [String],
              let first = uris.first, !first.isEmpty else { return "" }
        if let url = URL(string: first), url.isFileURL { return url.path }
        return first.replacingOccurrences(of: "file://", with: "")
    }
}

// MARK: - Antigravity + Vault SQLite Scan

extension ChatSearchEngine {

    static func scanAntigravity(
        request: ChatSearchRequest,
        context: ChatSearchAntigravityContext,
        now: Date = Date()
    ) -> ChatSearchOutcome {
        guard !request.isEmpty, request.engine.includesAntigravity else { return .empty }

        var collected: [ChatSearchHit] = []
        var truncated = false

        // One read-only handle plus one prepared statement on the newest live store, reused to
        // answer "is this chat still openable?" for every vault hit. Re-preparing it per row cost
        // about 280 ms on a 77 MB archive.
        var liveProbeDB: OpaquePointer? = nil
        var liveProbeStmt: OpaquePointer? = nil
        if request.source.includesVault, let primary = context.liveSummariesPaths.first {
            liveProbeDB = openReadOnlySummaries(primary)
            if let liveProbeDB {
                let probeSQL = "SELECT 1 FROM conversation_summaries WHERE conversation_id = ?1 LIMIT 1;"
                if sqlite3_prepare_v2(liveProbeDB, probeSQL, -1, &liveProbeStmt, nil) != SQLITE_OK {
                    if let liveProbeStmt { sqlite3_finalize(liveProbeStmt) }
                    liveProbeStmt = nil
                }
            }
        }
        defer {
            if let liveProbeStmt { sqlite3_finalize(liveProbeStmt) }
            if let liveProbeDB { sqlite3_close(liveProbeDB) }
        }

        if request.source.includesLive {
            for path in context.liveSummariesPaths {
                let result = collectFromSummaries(
                    path: path,
                    sourceLabel: "live",
                    request: request,
                    context: context,
                    now: now,
                    liveProbeStmt: nil
                )
                collected.append(contentsOf: result.hits)
                truncated = truncated || result.truncated
            }
        }

        if request.source.includesVault && !context.vaultSummariesPath.isEmpty {
            let result = collectFromSummaries(
                path: context.vaultSummariesPath,
                sourceLabel: "vault",
                request: request,
                context: context,
                now: now,
                liveProbeStmt: liveProbeStmt
            )
            collected.append(contentsOf: result.hits)
            truncated = truncated || result.truncated
        }

        return ChatSearchOutcome(hits: collected, truncated: truncated)
    }

    private static func openReadOnlySummaries(_ path: String) -> OpaquePointer? {
        guard FileManager.default.fileExists(atPath: path) else { return nil }
        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX
        guard sqlite3_open_v2(path, &handle, flags, nil) == SQLITE_OK, let handle else {
            if let handle { sqlite3_close(handle) }
            return nil
        }
        sqlite3_busy_timeout(handle, 120)
        return handle
    }

    private static func columnText(_ stmt: OpaquePointer, _ index: Int32) -> String {
        guard let raw = sqlite3_column_text(stmt, index) else { return "" }
        return String(cString: raw)
    }

    /// Escapes `%` and `_` so a literal query never turns into a LIKE wildcard scan.
    private static func likePattern(_ token: String) -> String {
        var escaped = ""
        for ch in token {
            if ch == "%" || ch == "_" || ch == "\\" { escaped.append("\\") }
            escaped.append(ch)
        }
        return "%\(escaped)%"
    }

    /// FTS5 expression restricted to the message-body columns, with prefix matching on the
    /// shortest (usually still-being-typed) term. Terms are quoted, so punctuation is safe.
    static func ftsBodyExpression(for request: ChatSearchRequest) -> String? {
        var terms: [String] = []
        let ordered: [String] = request.tokens.sorted { $0.count > $1.count }
        for (index, token) in ordered.enumerated() {
            var sanitized = ""
            for scalar in token.unicodeScalars where CharacterSet.alphanumerics.contains(scalar) {
                sanitized.unicodeScalars.append(scalar)
            }
            if sanitized.isEmpty { continue }
            let isShortest = (index == ordered.count - 1)
            terms.append(isShortest ? "\"\(sanitized)\"*" : "\"\(sanitized)\"")
        }
        guard !terms.isEmpty else { return nil }
        let joined = terms.joined(separator: " AND ")
        return "{user_body agent_body} : (\(joined))"
    }

    private static func collectFromSummaries(
        path: String,
        sourceLabel: String,
        request: ChatSearchRequest,
        context: ChatSearchAntigravityContext,
        now: Date,
        liveProbeStmt: OpaquePointer?
    ) -> (hits: [ChatSearchHit], truncated: Bool) {
        guard let db = openReadOnlySummaries(path) else { return ([], false) }
        defer { sqlite3_close(db) }

        var hits: [ChatSearchHit] = []
        var truncated = false
        var seen = Set<String>()

        let metadata = scanSummaryMetadata(
            db: db,
            sourceLabel: sourceLabel,
            request: request,
            context: context,
            now: now,
            liveProbeStmt: liveProbeStmt
        )
        for hit in metadata.hits where !seen.contains(hit.chatId) {
            seen.insert(hit.chatId)
            hits.append(hit)
        }
        truncated = truncated || metadata.truncated

        let bodies = scanSummaryBodies(
            db: db,
            sourceLabel: sourceLabel,
            request: request,
            context: context,
            now: now,
            liveProbeStmt: liveProbeStmt,
            alreadySeen: seen
        )
        hits.append(contentsOf: bodies.hits)
        truncated = truncated || bodies.truncated

        return (hits, truncated)
    }

    /// Title and preview matches straight off `conversation_summaries`. A full LIKE pass over
    /// ~2,800 rows costs about 5 ms, so every archived and pruned chat title stays searchable.
    private static func scanSummaryMetadata(
        db: OpaquePointer,
        sourceLabel: String,
        request: ChatSearchRequest,
        context: ChatSearchAntigravityContext,
        now: Date,
        liveProbeStmt: OpaquePointer?
    ) -> (hits: [ChatSearchHit], truncated: Bool) {
        var conditions: [String] = []
        for index in 0..<request.tokens.count {
            conditions.append("haystack LIKE ?\(index + 1) ESCAPE '\\'")
        }
        guard !conditions.isEmpty else { return ([], false) }
        let sql = """
        SELECT conversation_id, title, preview, workspace_uris, project_id, last_modified_time
        FROM (
            SELECT conversation_id, title, preview, workspace_uris, project_id, last_modified_time,
                   lower(title || ' ' || preview) AS haystack
            FROM conversation_summaries
            WHERE (parent_conversation_id IS NULL OR parent_conversation_id = '')
              AND nesting_depth = 0
        )
        WHERE \(conditions.joined(separator: " AND "))
        ORDER BY last_modified_time DESC
        LIMIT \(ChatSearchBudget.antigravityMetadataRows);
        """

        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            if let stmt { sqlite3_finalize(stmt) }
            return ([], true)
        }
        defer { sqlite3_finalize(stmt) }
        for (index, token) in request.tokens.enumerated() {
            let pattern = likePattern(token)
            sqlite3_bind_text(stmt, Int32(index + 1), pattern, -1, chatSearchSQLiteTransient)
        }

        var hits: [ChatSearchHit] = []
        var rowCount = 0
        while sqlite3_step(stmt) == SQLITE_ROW {
            rowCount += 1
            let chatId = columnText(stmt, 0)
            if chatId.isEmpty || context.excludedIds.contains(chatId) { continue }
            let title = columnText(stmt, 1)
            let preview = columnText(stmt, 2)
            let workspaceUris = columnText(stmt, 3)
            let projectId = columnText(stmt, 4)
            let updatedAt = parseUTCTimestamp(columnText(stmt, 5)) ?? Date(timeIntervalSince1970: 0)

            let titleMatched = containsAllTokens(title, request: request)
            let matchedIn = titleMatched ? "title" : "summary"
            let haystack = titleMatched ? title : preview
            let phraseHit = !request.phrase.isEmpty
                && haystack.range(of: request.phrase, options: [.caseInsensitive, .diacriticInsensitive]) != nil
            let snippetSource = matchedIn == "title" ? (preview.isEmpty ? title : preview) : preview
            let resolvedTitle = title.isEmpty ? (preview.isEmpty ? "Chat" : String(preview.prefix(80))) : title
            let openable = isOpenable(chatId: chatId, sourceLabel: sourceLabel, liveProbeStmt: liveProbeStmt)

            hits.append(ChatSearchHit(
                chatId: chatId,
                engine: "antigravity",
                title: resolvedTitle,
                projectId: projectId,
                projectName: "",
                workspacePath: firstWorkspacePath(fromJSON: workspaceUris),
                updatedAt: updatedAt,
                source: sourceLabel,
                matchedIn: matchedIn,
                snippet: buildSnippet(from: snippetSource, request: request),
                score: score(
                    matchedIn: matchedIn,
                    phraseHit: phraseHit,
                    tokenCoverage: 1.0,
                    relevance: 0.6,
                    updatedAt: updatedAt,
                    now: now,
                    isLive: openable
                ),
                openable: openable
            ))
        }
        return (hits, rowCount >= ChatSearchBudget.antigravityMetadataRows)
    }

    /// Message-body matches through the `conversations_fts` FTS5 index (about 4 ms for a two-term
    /// query over 5,300 chunks). `snippet()` markers tell us which body column really matched.
    private static func scanSummaryBodies(
        db: OpaquePointer,
        sourceLabel: String,
        request: ChatSearchRequest,
        context: ChatSearchAntigravityContext,
        now: Date,
        liveProbeStmt: OpaquePointer?,
        alreadySeen: Set<String>
    ) -> (hits: [ChatSearchHit], truncated: Bool) {
        guard let expression = ftsBodyExpression(for: request) else { return ([], false) }
        let sql = """
        SELECT conversation_id,
               snippet(conversations_fts, 13, char(1), char(2), '…', 34),
               snippet(conversations_fts, 14, char(1), char(2), '…', 34),
               bm25(conversations_fts)
        FROM conversations_fts
        WHERE conversations_fts MATCH ?1
        ORDER BY bm25(conversations_fts)
        LIMIT \(ChatSearchBudget.antigravityBodyRows);
        """

        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            if let stmt { sqlite3_finalize(stmt) }
            return ([], false)
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, expression, -1, chatSearchSQLiteTransient)

        var lookupStmt: OpaquePointer?
        let lookupSQL = """
        SELECT title, preview, workspace_uris, project_id, last_modified_time,
               parent_conversation_id, nesting_depth
        FROM conversation_summaries WHERE conversation_id = ?1 LIMIT 1;
        """
        guard sqlite3_prepare_v2(db, lookupSQL, -1, &lookupStmt, nil) == SQLITE_OK, let lookupStmt else {
            if let lookupStmt { sqlite3_finalize(lookupStmt) }
            return ([], false)
        }
        defer { sqlite3_finalize(lookupStmt) }

        var hits: [ChatSearchHit] = []
        var handled = alreadySeen
        var rowCount = 0

        while sqlite3_step(stmt) == SQLITE_ROW {
            rowCount += 1
            let chatId = columnText(stmt, 0)
            if chatId.isEmpty || handled.contains(chatId) || context.excludedIds.contains(chatId) { continue }
            let userSnippet = columnText(stmt, 1)
            let agentSnippet = columnText(stmt, 2)
            let rank = sqlite3_column_double(stmt, 3)

            let matchedBody = pickMatchedBody(userSnippet: userSnippet, agentSnippet: agentSnippet)
            guard let body = matchedBody else { continue }

            sqlite3_reset(lookupStmt)
            sqlite3_clear_bindings(lookupStmt)
            sqlite3_bind_text(lookupStmt, 1, chatId, -1, chatSearchSQLiteTransient)
            guard sqlite3_step(lookupStmt) == SQLITE_ROW else { continue }
            let parentId = columnText(lookupStmt, 5)
            let nesting = Int(sqlite3_column_int(lookupStmt, 6))
            if !parentId.isEmpty || nesting != 0 { continue }
            let title = columnText(lookupStmt, 0)
            let preview = columnText(lookupStmt, 1)
            let workspaceUris = columnText(lookupStmt, 2)
            let projectId = columnText(lookupStmt, 3)
            let updatedAt = parseUTCTimestamp(columnText(lookupStmt, 4)) ?? Date(timeIntervalSince1970: 0)

            handled.insert(chatId)
            let phraseHit = !request.phrase.isEmpty
                && body.range(of: request.phrase, options: [.caseInsensitive, .diacriticInsensitive]) != nil
            let relevance = max(0.0, min(1.0, -rank / 20.0))
            let resolvedTitle = title.isEmpty ? (preview.isEmpty ? "Chat" : String(preview.prefix(80))) : title
            let openable = isOpenable(chatId: chatId, sourceLabel: sourceLabel, liveProbeStmt: liveProbeStmt)

            hits.append(ChatSearchHit(
                chatId: chatId,
                engine: "antigravity",
                title: resolvedTitle,
                projectId: projectId,
                projectName: "",
                workspacePath: firstWorkspacePath(fromJSON: workspaceUris),
                updatedAt: updatedAt,
                source: sourceLabel,
                matchedIn: "message",
                snippet: buildSnippet(from: body, request: request),
                score: score(
                    matchedIn: "message",
                    phraseHit: phraseHit,
                    tokenCoverage: tokenCoverage(body, request: request),
                    relevance: relevance,
                    updatedAt: updatedAt,
                    now: now,
                    isLive: openable
                ),
                openable: openable
            ))
            if hits.count >= ChatSearchBudget.maxHitsKept { break }
        }
        return (hits, rowCount >= ChatSearchBudget.antigravityBodyRows)
    }

    /// FTS5 `snippet()` falls back to the head of a column that did not match, so the `0x01`
    /// marker is the only honest signal that this column is where the term actually lives.
    private static func pickMatchedBody(userSnippet: String, agentSnippet: String) -> String? {
        let marker: Character = "\u{01}"
        let userMatched = userSnippet.contains(marker)
        let agentMatched = agentSnippet.contains(marker)
        if userMatched { return stripMarkers(userSnippet) }
        if agentMatched { return stripMarkers(agentSnippet) }
        return nil
    }

    private static func stripMarkers(_ raw: String) -> String {
        var out = raw.replacingOccurrences(of: "\u{01}", with: "")
        out = out.replacingOccurrences(of: "\u{02}", with: "")
        return out
    }

    /// A vault chat is only `openable` while the live store still holds its row: once Antigravity
    /// pruned it, `/api/chat/{id}/messages` has nothing to read.
    private static func isOpenable(
        chatId: String,
        sourceLabel: String,
        liveProbeStmt: OpaquePointer?
    ) -> Bool {
        if sourceLabel == "live" { return true }
        guard let stmt = liveProbeStmt else { return false }
        sqlite3_reset(stmt)
        sqlite3_clear_bindings(stmt)
        sqlite3_bind_text(stmt, 1, chatId, -1, chatSearchSQLiteTransient)
        return sqlite3_step(stmt) == SQLITE_ROW
    }
}

// MARK: - Claude Code Transcript Scan

/// One `*.jsonl` transcript on disk. Subagent files report the session that owns them so their
/// matches land on the parent chat the phone can actually open.
struct ChatSearchTranscriptFile: Sendable {
    var path: String
    var sessionId: String
    var size: Int
    var modifiedAt: Date
    var isSubagent: Bool
}

/// Directory listing cache so a debounced burst of keystrokes does not re-walk 59 project folders.
final class ChatSearchFileCache: @unchecked Sendable {
    static let shared = ChatSearchFileCache()

    private let lock = NSLock()
    private var cachedRoot: String = ""
    private var cachedFiles: [ChatSearchTranscriptFile] = []
    private var cachedAtUptime: TimeInterval = -1_000.0
    private let ttl: TimeInterval = 15.0

    func transcriptFiles(root: String) -> [ChatSearchTranscriptFile] {
        let nowUptime = ProcessInfo.processInfo.systemUptime
        lock.lock()
        if cachedRoot == root, (nowUptime - cachedAtUptime) < ttl {
            let hit = cachedFiles
            lock.unlock()
            return hit
        }
        lock.unlock()

        let scanned = ChatSearchFileCache.enumerate(root: root)
        lock.lock()
        cachedRoot = root
        cachedFiles = scanned
        cachedAtUptime = nowUptime
        lock.unlock()
        return scanned
    }

    private static func enumerate(root: String) -> [ChatSearchTranscriptFile] {
        let fm = FileManager.default
        var out: [ChatSearchTranscriptFile] = []
        guard let slugs = try? fm.contentsOfDirectory(atPath: root) else { return out }
        for slug in slugs where !slug.hasPrefix(".") {
            let projectDir = "\(root)/\(slug)"
            guard let entries = try? fm.contentsOfDirectory(atPath: projectDir) else { continue }
            for entry in entries where !entry.hasPrefix(".") {
                if entry.hasSuffix(".jsonl") {
                    let path = "\(projectDir)/\(entry)"
                    let sessionId = String(entry.dropLast(6))
                    if let file = describe(path: path, sessionId: sessionId, isSubagent: false) {
                        out.append(file)
                    }
                    continue
                }
                let subagentsDir = "\(projectDir)/\(entry)/subagents"
                guard let subFiles = try? fm.contentsOfDirectory(atPath: subagentsDir) else { continue }
                for subFile in subFiles where subFile.hasSuffix(".jsonl") {
                    let path = "\(subagentsDir)/\(subFile)"
                    if let file = describe(path: path, sessionId: entry, isSubagent: true) {
                        out.append(file)
                    }
                }
            }
        }
        out.sort { $0.modifiedAt > $1.modifiedAt }
        return out
    }

    private static func describe(path: String, sessionId: String, isSubagent: Bool) -> ChatSearchTranscriptFile? {
        var info = stat()
        guard stat(path, &info) == 0, info.st_size > 16 else { return nil }
        let seconds = TimeInterval(info.st_mtimespec.tv_sec)
        return ChatSearchTranscriptFile(
            path: path,
            sessionId: sessionId,
            size: Int(info.st_size),
            modifiedAt: Date(timeIntervalSince1970: seconds),
            isSubagent: isSubagent
        )
    }
}

extension ChatSearchEngine {

    /// `extractUserText` / `extractAssistantText` are wired to `ClaudeCodeSessionReader`'s own
    /// parsers by `ClaudeCodeMonitor`, so search sees exactly the text the chat view shows and
    /// never a second, divergent JSONL parser.
    static func scanClaudeCode(
        request: ChatSearchRequest,
        context: ChatSearchClaudeContext,
        now: Date = Date(),
        extractUserText: (Any) -> String?,
        extractAssistantText: ([String: Any]) -> String?
    ) -> ChatSearchOutcome {
        guard !request.isEmpty, request.engine.includesClaudeCode else { return .empty }
        // Claude Code transcripts have no vault tier: `~/.claude/projects` is the live store.
        guard request.source.includesLive else { return .empty }

        var hits: [ChatSearchHit] = []
        var truncated = false
        var titleMatched = Set<String>()

        for (sessionId, entry) in context.entries {
            let chatId = "cc:\(sessionId)"
            if context.excludedIds.contains(chatId) { continue }
            let titleHit = containsAllTokens(entry.title, request: request)
            let summaryHaystack = "\(entry.summaryText) \(entry.actionText)"
            let summaryHit = !titleHit && containsAllTokens(summaryHaystack, request: request)
            guard titleHit || summaryHit else { continue }
            let matchedIn = titleHit ? "title" : "summary"
            let snippetSource = titleHit
                ? (entry.summaryText.isEmpty ? entry.title : entry.summaryText)
                : summaryHaystack
            let phraseHit = !request.phrase.isEmpty
                && (titleHit ? entry.title : summaryHaystack)
                    .range(of: request.phrase, options: [.caseInsensitive, .diacriticInsensitive]) != nil
            titleMatched.insert(chatId)
            hits.append(ChatSearchHit(
                chatId: chatId,
                engine: "claude_code",
                title: entry.title.isEmpty ? "Claude Code session" : entry.title,
                projectId: "",
                projectName: "",
                workspacePath: entry.cwd,
                updatedAt: entry.lastModifiedAt,
                source: "live",
                matchedIn: matchedIn,
                snippet: buildSnippet(from: snippetSource, request: request),
                score: score(
                    matchedIn: matchedIn,
                    phraseHit: phraseHit,
                    tokenCoverage: 1.0,
                    relevance: 0.6,
                    updatedAt: entry.lastModifiedAt,
                    now: now,
                    isLive: true
                ),
                openable: true
            ))
        }

        let bodyResult = scanClaudeBodies(
            request: request,
            context: context,
            now: now,
            skipChatIds: titleMatched,
            extractUserText: extractUserText,
            extractAssistantText: extractAssistantText
        )
        hits.append(contentsOf: bodyResult.hits)
        truncated = truncated || bodyResult.truncated

        return ChatSearchOutcome(hits: hits, truncated: truncated)
    }

    private static func scanClaudeBodies(
        request: ChatSearchRequest,
        context: ChatSearchClaudeContext,
        now: Date,
        skipChatIds: Set<String>,
        extractUserText: (Any) -> String?,
        extractAssistantText: ([String: Any]) -> String?
    ) -> (hits: [ChatSearchHit], truncated: Bool) {
        guard let probeToken = request.tokens.first else { return ([], false) }
        let probeNeedles = needles(for: probeToken)
        guard !probeNeedles.isEmpty else { return ([], false) }
        var otherNeedles: [[ByteNeedle]] = []
        for token in request.tokens.dropFirst() {
            let built = needles(for: token)
            if !built.isEmpty { otherNeedles.append(built) }
        }

        let files = ChatSearchFileCache.shared.transcriptFiles(root: context.transcriptsRoot)
        let started = ProcessInfo.processInfo.systemUptime
        var bytesRead = 0
        var filesRead = 0
        var truncated = false
        var hits: [ChatSearchHit] = []
        var matchedChatIds = skipChatIds

        for file in files {
            if filesRead >= ChatSearchBudget.claudeMaxFiles { truncated = true; break }
            if bytesRead >= ChatSearchBudget.claudeTotalBytes { truncated = true; break }
            if (ProcessInfo.processInfo.systemUptime - started) > ChatSearchBudget.claudeDeadline {
                truncated = true
                break
            }
            let chatId = "cc:\(file.sessionId)"
            if context.excludedIds.contains(chatId) { continue }
            if matchedChatIds.contains(chatId) { continue }

            let windows = readWindows(path: file.path, size: file.size)
            if windows.isEmpty { continue }
            filesRead += 1
            var found: ClaudeMatch? = nil
            for window in windows {
                bytesRead += window.count
                found = findClaudeMatch(
                    in: window,
                    request: request,
                    probeNeedles: probeNeedles,
                    otherNeedles: otherNeedles,
                    extractUserText: extractUserText,
                    extractAssistantText: extractAssistantText
                )
                if found != nil { break }
            }
            guard let match = found else { continue }

            let entry = context.entries[file.sessionId]
            let title = entry?.title ?? "Claude Code session"
            let updatedAt = entry?.lastModifiedAt ?? file.modifiedAt
            let phraseHit = !request.phrase.isEmpty
                && match.text.range(of: request.phrase, options: [.caseInsensitive, .diacriticInsensitive]) != nil
            matchedChatIds.insert(chatId)
            hits.append(ChatSearchHit(
                chatId: chatId,
                engine: "claude_code",
                title: title.isEmpty ? "Claude Code session" : title,
                projectId: "",
                projectName: "",
                workspacePath: entry?.cwd ?? "",
                updatedAt: updatedAt,
                source: "live",
                matchedIn: "message",
                snippet: buildSnippet(from: match.text, request: request),
                score: score(
                    matchedIn: "message",
                    phraseHit: phraseHit,
                    tokenCoverage: tokenCoverage(match.text, request: request),
                    relevance: file.isSubagent ? 0.35 : 0.55,
                    updatedAt: updatedAt,
                    now: now,
                    isLive: true
                ),
                openable: true
            ))
            if hits.count >= ChatSearchBudget.maxHitsKept { truncated = true; break }
        }

        return (hits, truncated)
    }

    private struct ClaudeMatch {
        let text: String
    }

    /// Walks candidate byte offsets inside one transcript tail, promoting a raw byte hit to a real
    /// match only once the enclosing JSONL record parses and its visible user/assistant text really
    /// contains every term. Keeps tool-result noise out of the results.
    private static func findClaudeMatch(
        in tail: Data,
        request: ChatSearchRequest,
        probeNeedles: [ByteNeedle],
        otherNeedles: [[ByteNeedle]],
        extractUserText: (Any) -> String?,
        extractAssistantText: ([String: Any]) -> String?
    ) -> ClaudeMatch? {
        var recordRanges: [Range<Int>] = []
        tail.withUnsafeBytes { (buffer: UnsafeRawBufferPointer) in
            var cursor = 0
            var attempts = 0
            while attempts < ChatSearchBudget.claudeMatchAttemptsPerFile {
                guard let found = findAnyNeedle(buffer, needles: probeNeedles, from: cursor) else { return }
                attempts += 1
                let lineStart = lineStartIndex(buffer, before: found)
                let lineEnd = lineEndIndex(buffer, after: found)
                cursor = max(found + 1, lineEnd)
                let length = lineEnd - lineStart
                if length <= 2 || length > ChatSearchBudget.claudeMaxRecordBytes { continue }
                var allPresent = true
                for needleSet in otherNeedles {
                    var localFound = false
                    for needle in needleSet {
                        if let at = findBytes(buffer, needle: needle, from: lineStart), at < lineEnd {
                            localFound = true
                            break
                        }
                    }
                    if !localFound { allPresent = false; break }
                }
                if !allPresent { continue }
                recordRanges.append(lineStart..<lineEnd)
            }
        }

        for range in recordRanges {
            let slice = tail.subdata(in: (tail.startIndex + range.lowerBound)..<(tail.startIndex + range.upperBound))
            guard let object = try? JSONSerialization.jsonObject(with: slice) as? [String: Any] else { continue }
            guard let message = object["message"] as? [String: Any] else { continue }
            let role = (object["type"] as? String) ?? ((message["role"] as? String) ?? "")
            var text: String? = nil
            if role == "user" {
                text = extractUserText(message)
            } else if role == "assistant" {
                text = extractAssistantText(message)
            }
            guard let resolved = text, !resolved.isEmpty else { continue }
            if !containsAllTokens(resolved, request: request) { continue }
            return ClaudeMatch(text: resolved)
        }
        return nil
    }

    private static func lineStartIndex(_ buffer: UnsafeRawBufferPointer, before index: Int) -> Int {
        var cursor = index
        while cursor > 0 && buffer[cursor - 1] != 0x0A {
            cursor -= 1
        }
        return cursor
    }

    private static func lineEndIndex(_ buffer: UnsafeRawBufferPointer, after index: Int) -> Int {
        var cursor = index
        let total = buffer.count
        while cursor < total && buffer[cursor] != 0x0A {
            cursor += 1
        }
        return cursor
    }

    /// Two bounded windows per transcript: the head (where the opening prompt that defines the
    /// chat lives) and the tail (the newest turns). A long-running session can easily pass 100 MB,
    /// so the middle is deliberately left unscanned and the response reports `truncated: true`.
    static func readWindows(path: String, size: Int) -> [Data] {
        let headBytes = ChatSearchBudget.claudeHeadBytesPerFile
        let tailBytes = ChatSearchBudget.claudeTailBytesPerFile
        if size <= headBytes + tailBytes {
            if let whole = readSlice(path: path, offset: 0, maxBytes: size, trimPartialHead: false) {
                return [whole]
            }
            return []
        }
        var windows: [Data] = []
        if let head = readSlice(path: path, offset: 0, maxBytes: headBytes, trimPartialHead: false) {
            windows.append(head)
        }
        let tailOffset = size - tailBytes
        if let tail = readSlice(path: path, offset: tailOffset, maxBytes: tailBytes, trimPartialHead: true) {
            windows.append(tail)
        }
        return windows
    }

    /// Reads one slice and, when it starts mid-file, drops the first partial record so the buffer
    /// always begins on a record boundary and never on a split multi-byte UTF-8 character.
    static func readSlice(path: String, offset: Int, maxBytes: Int, trimPartialHead: Bool) -> Data? {
        guard maxBytes > 0 else { return nil }
        let descriptor = open(path, O_RDONLY)
        guard descriptor >= 0 else { return nil }
        defer { close(descriptor) }
        var buffer = [UInt8](repeating: 0, count: maxBytes)
        let readCount: Int = buffer.withUnsafeMutableBytes { raw -> Int in
            guard let base = raw.baseAddress else { return -1 }
            return pread(descriptor, base, maxBytes, off_t(offset))
        }
        guard readCount > 0 else { return nil }
        var data = Data(buffer[0..<readCount])
        if trimPartialHead, let newline = data.firstIndex(of: 0x0A) {
            let next = data.index(after: newline)
            data = Data(data[next...])
        }
        return data.isEmpty ? nil : data
    }
}
