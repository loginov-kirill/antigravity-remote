import Foundation

/// # Pure derivation core
///
/// Every function here is a pure, Foundation-only derivation: same input, same output, no
/// `@MainActor` state, no SQLite handle, no disk and no network. The HUD, the bridge server and
/// the Claude Code runtime all call into this file instead of keeping private copies, and
/// `antigravity-hud/tests` compiles this single file to guard the regressions recorded in
/// `LESSONS_LEARNED.md`. Two agent families edit the callers within the same hour, so the point of
/// the split is that the logic under test can be exercised without booting any of them.
///
/// Add new pure derivations here rather than inline in a 10k-line monitor, and give every one of
/// them a test naming the incident it guards.
enum AGYDerive {

    /// Whether a stdout frame of `claude` proves that a turn of the main agent is in progress.
    /// Subagent frames do not: a background agent keeps writing after the turn has ended.
    static func claudeFrameMeansTurnRunning(type: String, isSubagent: Bool) -> Bool {
        !isSubagent && (type == "stream_event" || type == "assistant")
    }

    // MARK: - Scannable TL;DR & Action Needed Extraction (Lesson #32, commit e5c443d)

    static let tldrLinePrefixes: [String] = [
        "tl;dr", "tldr", "итог", "суть", "коротко", "bottom line", "summary"
    ]

    static let actionLinePrefixes: [String] = [
        "от тебя", "что нужно от тебя", "нужно от тебя",
        "action needed", "need from you", "needed from you", "your action", "action"
    ]

    private static let emptyActionValues: Set<String> = [
        "none", "nothing", "nothing needed", "no action", "no action needed", "n/a", "-",
        "ничего", "ничего не нужно", "ничего не требуется", "нет"
    ]

    static func parsePrefixedOutcomeLine(_ rawLine: String, prefixes: [String], filterEmptyAction: Bool) -> String? {
        var s = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return nil }

        while true {
            let before = s
            if s.hasPrefix(">") {
                s = String(s.dropFirst()).trimmingCharacters(in: .whitespaces)
            } else if s.hasPrefix("#") {
                s = String(s.drop(while: { $0 == "#" })).trimmingCharacters(in: .whitespaces)
            } else if s.hasPrefix("- ") || s.hasPrefix("* ") || s.hasPrefix("• ") {
                s = String(s.dropFirst(2)).trimmingCharacters(in: .whitespaces)
            }
            if s == before { break }
        }

        var hadBoldOpen = false
        if s.hasPrefix("**") || s.hasPrefix("__") {
            hadBoldOpen = true
            s = String(s.dropFirst(2)).trimmingCharacters(in: .whitespaces)
        }

        let lower = s.lowercased()
        for prefix in prefixes {
            guard lower.hasPrefix(prefix) else { continue }
            var rest = String(s.dropFirst(prefix.count))
            if hadBoldOpen && (rest.hasPrefix("**") || rest.hasPrefix("__")) {
                rest = String(rest.dropFirst(2))
            }
            rest = rest.trimmingCharacters(in: .whitespaces)
            guard rest.hasPrefix(":") || rest.hasPrefix("—") || rest.hasPrefix("–") else {
                continue
            }
            rest = String(rest.dropFirst()).trimmingCharacters(in: .whitespaces)
            if hadBoldOpen && (rest.hasPrefix("**") || rest.hasPrefix("__")) {
                rest = String(rest.dropFirst(2)).trimmingCharacters(in: .whitespaces)
            }
            guard !rest.isEmpty else { return nil }
            if filterEmptyAction {
                let norm = rest.trimmingCharacters(in: CharacterSet(charactersIn: ".! ")).lowercased()
                if emptyActionValues.contains(norm)
                    || norm.hasPrefix("ничего не нуж")
                    || norm.hasPrefix("ничего не треб")
                    || norm.hasPrefix("nothing need")
                    || norm.hasPrefix("no action need") {
                    return nil
                }
            }
            return rest
        }
        return nil
    }

    static func cleanInlineMarkdownForPreview(_ raw: String, maxChars: Int = 165) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return "" }

        while true {
            let before = s
            if s.hasPrefix(">") {
                s = String(s.dropFirst()).trimmingCharacters(in: .whitespaces)
            } else if s.hasPrefix("#") {
                s = String(s.drop(while: { $0 == "#" })).trimmingCharacters(in: .whitespaces)
            } else if s.hasPrefix("- ") || s.hasPrefix("* ") || s.hasPrefix("• ") {
                s = String(s.dropFirst(2)).trimmingCharacters(in: .whitespaces)
            } else if s.hasPrefix("[ ] ") || s.hasPrefix("[x] ") || s.hasPrefix("[X] ") {
                s = String(s.dropFirst(4)).trimmingCharacters(in: .whitespaces)
            }
            if s == before { break }
        }

        if let dotIdx = s.firstIndex(of: "."),
           dotIdx > s.startIndex,
           s[..<dotIdx].allSatisfy(\.isNumber) {
            let nextIdx = s.index(after: dotIdx)
            if nextIdx < s.endIndex && s[nextIdx] == " " {
                s = String(s[s.index(after: nextIdx)...]).trimmingCharacters(in: .whitespaces)
            }
        }

        let chars = Array(s)
        var out = ""
        var i = 0
        while i < chars.count {
            if chars[i] == "`" {
                var j = i + 1
                while j < chars.count && chars[j] != "`" { j += 1 }
                if j < chars.count {
                    out += String(chars[(i + 1)..<j])
                    i = j + 1
                    continue
                }
            }
            if (chars[i] == "*" && i + 1 < chars.count && chars[i + 1] == "*")
                || (chars[i] == "_" && i + 1 < chars.count && chars[i + 1] == "_") {
                let delim = chars[i]
                var j = i + 2
                while j + 1 < chars.count && !(chars[j] == delim && chars[j + 1] == delim) { j += 1 }
                if j + 1 < chars.count {
                    let inner = String(chars[(i + 2)..<j])
                    out += cleanInlineMarkdownForPreview(inner, maxChars: maxChars * 2)
                    i = j + 2
                    continue
                }
            }
            if (chars[i] == "!" && i + 1 < chars.count && chars[i + 1] == "[") || chars[i] == "[" {
                let isImg = (chars[i] == "!")
                let openB = isImg ? (i + 1) : i
                var closeB = openB + 1
                var bDepth = 1
                while closeB < chars.count && bDepth > 0 {
                    if chars[closeB] == "[" { bDepth += 1 }
                    else if chars[closeB] == "]" { bDepth -= 1 }
                    if bDepth > 0 { closeB += 1 }
                }
                if bDepth == 0 && closeB + 1 < chars.count && chars[closeB + 1] == "(" {
                    var closeP = closeB + 2
                    var pDepth = 1
                    while closeP < chars.count && pDepth > 0 {
                        if chars[closeP] == "(" { pDepth += 1 }
                        else if chars[closeP] == ")" { pDepth -= 1 }
                        if pDepth > 0 { closeP += 1 }
                    }
                    if pDepth == 0 && closeP < chars.count {
                        var label = String(chars[(openB + 1)..<closeB]).trimmingCharacters(in: .whitespacesAndNewlines)
                        if label.hasPrefix("`") && label.hasSuffix("`") && label.count >= 2 {
                            label = String(label.dropFirst().dropLast())
                        }
                        if !isImg || !label.isEmpty {
                            out += label
                        }
                        i = closeP + 1
                        continue
                    }
                }
            }
            out.append(chars[i])
            i += 1
        }

        if out.contains("file:///"),
           let fileRegex = try? NSRegularExpression(pattern: #"file:///[^\s)\]`"']+"#) {
            let ns = out as NSString
            let matches = fileRegex.matches(in: out, range: NSRange(location: 0, length: ns.length)).reversed()
            var mutable = out
            for m in matches {
                let rawURL = (mutable as NSString).substring(with: m.range)
                let pathOnly = rawURL.components(separatedBy: "#").first ?? rawURL
                let baseName = (pathOnly as NSString).lastPathComponent
                if !baseName.isEmpty, let swiftRange = Range(m.range, in: mutable) {
                    mutable.replaceSubrange(swiftRange, with: baseName)
                }
            }
            out = mutable
        }

        out = Self.humanizeOutcomeSummary(out)

        out = out
            .replacingOccurrences(of: " — ", with: ", ")
            .replacingOccurrences(of: " – ", with: ", ")
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")

        guard out.count > maxChars else { return out }
        let prefix = String(out.prefix(maxChars))
        if let lastSpace = prefix.lastIndex(of: " "),
           out.distance(from: out.startIndex, to: lastSpace) >= max(24, maxChars - 24) {
            return String(prefix[..<lastSpace]).trimmingCharacters(in: CharacterSet(charactersIn: ",;: ")) + "..."
        }
        return prefix.trimmingCharacters(in: CharacterSet(charactersIn: ",;: ")) + "..."
    }

    private static let rawFilesystemPathRegex = try? NSRegularExpression(
        pattern: #"(?:/Users/[^\s,;)\]`"']+|~/[^\s,;)\]`"']+)"#
    )
    private static let leadingCodeFilesRegex = try? NSRegularExpression(
        pattern: #"^(?:в|во|in)\s+(?:файлах?\s+|files?\s+)?`?[\w.-]+\.(?:swift|py|ts|tsx|js|mjs|cjs|rs|go|java|kt|c|cc|cpp|h|hpp|sql|jsonl|json|yaml|yml|toml|plist|sh|zsh|xcodeproj|xcworkspace|md)(?:#L\d+(?:-L?\d+)?)?`?(?:\s*(?:,|и|and)\s*`?[\w.-]+\.(?:swift|py|ts|tsx|js|mjs|cjs|rs|go|java|kt|c|cc|cpp|h|hpp|sql|jsonl|json|yaml|yml|toml|plist|sh|zsh|xcodeproj|xcworkspace|md)(?:#L\d+(?:-L?\d+)?)?`?)*\s+(.+)$"#,
        options: [.caseInsensitive]
    )
    private static let midSentenceSourceFileRegex = try? NSRegularExpression(
        pattern: #"\s+(?:в|во|in)\s+(?:файле\s+|file\s+)?`?[\w.-]+\.(?:swift|py|ts|tsx|js|mjs|cjs|rs|go|java|kt|c|cc|cpp|h|hpp|sql|jsonl|plist|xcodeproj|xcworkspace)(?:#L\d+(?:-L?\d+)?)?`?(?=[,;:.\s]|$)"#,
        options: [.caseInsensitive]
    )
    private static let parenBlockRegex = try? NSRegularExpression(pattern: #"\(([^()]{1,140})\)"#)
    private static let parenSplitRegex = try? NSRegularExpression(pattern: #",\s+"#)
    private static let noiseCodeFileSegRegex = try? NSRegularExpression(
        pattern: #"^(?:[\w./~-]+\.(?:swift|py|ts|tsx|js|mjs|cjs|rs|go|java|kt|c|cc|cpp|h|hpp|sql|jsonl|json|yaml|yml|toml|plist|sh|zsh|xcodeproj|xcworkspace)(?:#L\d+(?:-L?\d+)?)?|(?:SKILL|GEMINI|AGENTS|LESSONS_LEARNED)\.md)$"#,
        options: [.caseInsensitive]
    )
    private static let noiseSegPatterns: [NSRegularExpression] = [
        #"^(?:коммит|commit)?\s*[0-9a-f]{7,40}$"#,
        #"^\d+\s*/\s*\d+\s*(?:тест\w*|tests?|checks?|спеков|specs?)(?:\s+(?:ок|ok|зеленые|зелёные|успешн\w*|прошл\w*|passed|green))?$"#,
        #"^(?:все\s+)?(?:тесты|tests?|сборка|билд|build|typecheck|lint)\s+(?:ок|ok|зеленые|зелёные|чист\w*|успешн\w*|прошл\w*|passed|succeeded|clean|green)$"#,
        #"^(?:ветк\w*|branch|worktree)?\s*(?:feat|fix|chore|refactor|hotfix)/[\w./-]+$"#,
        #"^[\d,\s]+\s*(?:байт\w*|bytes?|b)\b.*(?:лимит|limit|20[,\s]*000|20\s*kb).*$"#
    ].compactMap { try? NSRegularExpression(pattern: $0, options: [.caseInsensitive]) }

    private static let inlineCleanupRegexes: [(NSRegularExpression, String)] = [
        (#"\s+(?:в\s+ветке|на\s+ветке|в\s+worktree|в|in\s+branch|on\s+branch|on|in)\s+`?(?:feat|fix|chore|refactor|hotfix)/[\w./-]+`?"#, ""),
        (#"[,;]\s*\d+\s*/\s*\d+\s*(?:тест\w*|tests?)(?:\s+(?:ок|ok|зеленые|зелёные|успешн\w*|прошл\w*|passed|green))?"#, ""),
        (#"[,;]\s*(?:сборка|билд|build)\s+(?:ок|ok|чист\w*|успешн\w*|прошл\w*|passed|succeeded)"#, ""),
        (#"[,;]\s*(?:коммит|commit)\s+`?[0-9a-f]{7,40}`?"#, ""),
        (#"\s+и\s+закоммитил\b"#, ""),
        (#"\s+([.,;:!?])"#, "$1")
    ].compactMap { pat, repl in
        (try? NSRegularExpression(pattern: pat, options: [.caseInsensitive])).map { ($0, repl) }
    }

    private static func isTechnicalNoiseSegment(_ rawSeg: String) -> Bool {
        let s = rawSeg
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "`\"'"))
        guard !s.isEmpty else { return true }
        let range = NSRange(location: 0, length: (s as NSString).length)
        if let re = noiseCodeFileSegRegex, re.firstMatch(in: s, range: range) != nil {
            return true
        }
        for pat in noiseSegPatterns where pat.firstMatch(in: s, range: range) != nil {
            return true
        }
        return false
    }

    /// Strips low-level developer clutter (raw `/Users/...` paths, source code filenames, commit hashes,
    /// git branch names, and `N/N tests passed` trailers) so TL;DR previews stay 100% human-readable.
    static func humanizeOutcomeSummary(_ input: String) -> String {
        guard !input.isEmpty else { return "" }
        var s = input
            .replacingOccurrences(of: "\\$", with: "$")
            .replacingOccurrences(of: "\\+", with: "+")
            .replacingOccurrences(of: "\\_", with: "_")

        if (s.contains("/Users/") || s.contains("~/")), let pathRe = rawFilesystemPathRegex {
            let ns = s as NSString
            let matches = pathRe.matches(in: s, range: NSRange(location: 0, length: ns.length)).reversed()
            for m in matches {
                let rawPath = (s as NSString).substring(with: m.range)
                let cleanPath = rawPath.components(separatedBy: "#").first ?? rawPath
                let base = (cleanPath as NSString).lastPathComponent
                if !base.isEmpty, let r = Range(m.range, in: s) {
                    s.replaceSubrange(r, with: base)
                }
            }
        }

        if let leadRe = leadingCodeFilesRegex,
           let m = leadRe.firstMatch(in: s, range: NSRange(location: 0, length: (s as NSString).length)),
           m.numberOfRanges > 1,
           let restRange = Range(m.range(at: 1), in: s) {
            let rest = String(s[restRange]).trimmingCharacters(in: .whitespaces)
            if let first = rest.first {
                s = String(first).uppercased() + rest.dropFirst()
            }
        }

        if let midRe = midSentenceSourceFileRegex {
            s = midRe.stringByReplacingMatches(
                in: s,
                range: NSRange(location: 0, length: (s as NSString).length),
                withTemplate: ""
            )
        }

        if s.contains("("), let parenRe = parenBlockRegex {
            let matches = parenRe.matches(in: s, range: NSRange(location: 0, length: (s as NSString).length)).reversed()
            for m in matches where m.numberOfRanges > 1 {
                guard let fullRange = Range(m.range, in: s),
                      let innerRange = Range(m.range(at: 1), in: s) else { continue }
                let inner = String(s[innerRange])
                let parts: [String] = {
                    guard let splitRe = parenSplitRegex else { return [inner] }
                    let nsInner = inner as NSString
                    let splits = splitRe.matches(in: inner, range: NSRange(location: 0, length: nsInner.length))
                    guard !splits.isEmpty else { return [inner] }
                    var pieces: [String] = []
                    var lastLoc = 0
                    for sp in splits {
                        pieces.append(nsInner.substring(with: NSRange(location: lastLoc, length: sp.range.location - lastLoc)))
                        lastLoc = sp.range.location + sp.range.length
                    }
                    pieces.append(nsInner.substring(from: lastLoc))
                    return pieces
                }()
                let kept = parts.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !isTechnicalNoiseSegment($0) }
                if kept.count == parts.count {
                    continue
                }
                if kept.isEmpty {
                    s.replaceSubrange(fullRange, with: "")
                } else {
                    s.replaceSubrange(fullRange, with: "(\(kept.joined(separator: ", ")))")
                }
            }
        }

        for (re, template) in inlineCleanupRegexes {
            s = re.stringByReplacingMatches(
                in: s,
                range: NSRange(location: 0, length: (s as NSString).length),
                withTemplate: template
            )
        }

        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func extractScannableOutcome(from raw: String) -> (summary: String?, actionNeeded: String?) {
        let rawLines = raw.components(separatedBy: "\n")
        var contentLines: [String] = []
        var activeFenceLen = 0

        for rawLine in rawLines {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            let ticks = trimmed.prefix(while: { $0 == "`" }).count
            if activeFenceLen > 0 {
                if ticks >= activeFenceLen && trimmed.dropFirst(ticks).trimmingCharacters(in: .whitespaces).isEmpty {
                    activeFenceLen = 0
                }
                continue
            }
            if ticks >= 3 {
                activeFenceLen = ticks
                continue
            }
            if trimmed.isEmpty { continue }
            if trimmed.hasPrefix("<!--") && trimmed.hasSuffix("-->") { continue }
            if trimmed == "---" || trimmed == "***" { continue }
            if trimmed.hasPrefix("|") && trimmed.replacingOccurrences(of: "|", with: "")
                .replacingOccurrences(of: "-", with: "")
                .replacingOccurrences(of: ":", with: "")
                .trimmingCharacters(in: .whitespaces).isEmpty {
                continue
            }
            contentLines.append(trimmed)
        }

        guard !contentLines.isEmpty else { return (nil, nil) }

        var explicitSummary: String? = nil
        var actionNeeded: String? = nil

        for (idx, line) in contentLines.enumerated() {
            if explicitSummary == nil {
                if let matchedTLDR = parsePrefixedOutcomeLine(line, prefixes: tldrLinePrefixes, filterEmptyAction: false) {
                    let cleaned = cleanInlineMarkdownForPreview(matchedTLDR, maxChars: 170)
                    if !cleaned.isEmpty {
                        explicitSummary = cleaned
                    }
                } else {
                    let bare = line
                        .trimmingCharacters(in: CharacterSet(charactersIn: "#>*_ \t:"))
                        .lowercased()
                    if (bare == "tl;dr" || bare == "tldr" || bare == "итог" || bare == "bottom line"),
                       idx + 1 < contentLines.count {
                        let nextCleaned = cleanInlineMarkdownForPreview(contentLines[idx + 1], maxChars: 170)
                        if !nextCleaned.isEmpty {
                            explicitSummary = nextCleaned
                        }
                    }
                }
            }
            if actionNeeded == nil,
               let matchedAction = parsePrefixedOutcomeLine(line, prefixes: actionLinePrefixes, filterEmptyAction: true) {
                let cleanedAction = cleanInlineMarkdownForPreview(matchedAction, maxChars: 145)
                if !cleanedAction.isEmpty {
                    actionNeeded = cleanedAction
                }
            }
        }

        if let explicitSummary {
            return (explicitSummary, actionNeeded)
        }

        // Smart fallback for historical / non-TL;DR responses: pick the first substantive sentence or bullet
        for (idx, line) in contentLines.enumerated() {
            if parsePrefixedOutcomeLine(line, prefixes: actionLinePrefixes, filterEmptyAction: false) != nil,
               contentLines.count > 1 {
                continue
            }
            let cleaned = cleanInlineMarkdownForPreview(line, maxChars: 170)
            if cleaned.isEmpty { continue }

            let isHeaderOnlyLabel = (line.hasPrefix("#") || cleaned.hasSuffix(":") || cleaned.count <= 28)
                && cleaned.count <= 36
                && idx + 1 < contentLines.count
                && !cleaned.contains(".")
            if isHeaderOnlyLabel {
                continue
            }
            return (cleaned, actionNeeded)
        }

        let firstCleaned = cleanInlineMarkdownForPreview(contentLines[0], maxChars: 170)
        return (firstCleaned.isEmpty ? nil : firstCleaned, actionNeeded)
    }

    // MARK: - transcript.jsonl Line Parsing (Lesson #4)

    /// How many bytes of a `transcript.jsonl` line the header scan reads. 340 was not enough:
    /// `created_at` sits as far in as byte 768 on lines carrying a long `error` string.
    static let transcriptHeaderScanBytes = 1536

    /// Decodes the leading `transcriptHeaderScanBytes` of one JSONL line.
    ///
    /// Lesson #4: the failable `String(bytes:encoding:.utf8)` returns `nil` whenever the fixed-length
    /// cut lands inside a 2-byte Cyrillic or 4-byte emoji sequence, which silently dropped 18-30% of
    /// Russian user messages. `String(decoding:as:)` never fails: it substitutes U+FFFD for the
    /// partial tail, and every field this parser looks for sits before the cut anyway.
    static func decodeTranscriptHeader(_ line: UnsafeBufferPointer<UInt8>) -> String {
        guard let base = line.baseAddress else { return "" }
        let headerLen = min(line.count, transcriptHeaderScanBytes)
        return String(decoding: UnsafeBufferPointer(start: base, count: headerLen), as: UTF8.self)
    }

    static func decodeTranscriptHeader(_ line: [UInt8]) -> String {
        line.withUnsafeBufferPointer { decodeTranscriptHeader($0) }
    }

    enum TranscriptStepKind: Equatable {
        case userMessage
        /// `isVisibleReply == false` marks a silent internal tool-calling turn. Around 93% of all
        /// `PLANNER_RESPONSE` rows are these, which is why counting them as agent messages inflated
        /// the analytics "AI messages" number roughly 14x (542 AI against 39 you).
        case plannerResponse(isVisibleReply: Bool)
        case toolStep
        /// A known row that must not be counted as anybody's message (a `SYSTEM` user input, an
        /// empty-content user row).
        case ignored
    }

    /// Classifies one decoded header. Returns `nil` for a line that is not a transcript step.
    ///
    /// `hasAskQuestionBlock` is evaluated lazily, and only when neither `content` nor `media` is
    /// present, because it has to scan the whole (sometimes multi-megabyte) line.
    static func classifyTranscriptStep(header: String, hasAskQuestionBlock: () -> Bool) -> TranscriptStepKind? {
        if header.contains("\"type\":\"USER_INPUT\"") {
            if header.contains("\"source\":\"SYSTEM\"") {
                return .ignored
            }
            if hasNonEmptyJSONStringField(in: header, key: "\"content\":\"") || header.contains("\"media\":[") {
                return .userMessage
            }
            return .ignored
        }
        if header.contains("\"type\":\"PLANNER_RESPONSE\"") {
            let hasContent = hasNonEmptyJSONStringField(in: header, key: "\"content\":\"")
            let hasMedia = header.contains("\"media\":[")
            let visible = hasContent || hasMedia || hasAskQuestionBlock()
            return .plannerResponse(isVisibleReply: visible)
        }
        if header.contains("\"type\":\"GENERIC\"") {
            return .toolStep
        }
        return nil
    }

    /// Checks whether a JSON string field like `"content":"..."` exists in `text`
    /// and contains at least one non-whitespace character.
    static func hasNonEmptyJSONStringField(in text: String, key: String) -> Bool {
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
        // Header truncated inside content after only whitespace
        return false
    }

    // MARK: - Claude Code Transcript Text (Lesson #52: background & photo-line parsing)

    private static let syntheticPrefixes: [String] = [
        "<command-name>",
        "<command-message>",
        "<command-args>",
        "<local-command-",
        "<system-reminder>",
        "<task-notification>",
        "<bash-input>",
        "<bash-stdout>",
        "<bash-stderr>",
        "[Image: original ",
        "[Request interrupted by user",
        "Caveat: The messages below were generated by the user while running local commands",
        // Hook and compaction text the harness relays back into the turn. Newer CLI builds flag
        // these records (see `isHarnessAuthoredUserRecord`); the strings cover older transcripts.
        "Stop hook feedback:",
        "A session-scoped Stop hook is now active with condition:",
        "This session is being continued from a previous conversation"
    ]

    /// Distinguishes sessions a program opened (scheduled runs, Lifelog deferred-task executors,
    /// dispatcher jobs spawned through the Agent SDK or `claude -p`) from sessions the person opened.
    ///
    /// The transcript alone cannot name the spawner, so the rule stacks three cheap signals:
    /// 1. `origin.kind == "human"` (agent-pod relays, Telegram-driven chats) is never agent-launched.
    /// 2. Interactive terminals and Claude Desktop never match; only `promptSource == "sdk"` or an
    ///    `sdk-*` entrypoint can. Phone sessions also arrive through the SDK, which is why step 3 exists
    ///    and why `apply()` additionally trusts every session `ClaudeCodeRuntime` spawned itself.
    /// 3. The opening prompt reads like a role brief ("You run the morning bug hunt...", "You are
    ///    executing a waiting_external deferred follow-up task... Task ID: ...") rather than a request.
    static func looksAgentLaunched(record obj: [String: Any], text: String) -> Bool {
        if let origin = obj["origin"] as? [String: Any] {
            let kind = (origin["kind"] as? String) ?? ""
            if kind == "human" { return false }
            if kind == "task-notification"
                || (origin["subkind"] as? String) == "scheduled-trigger"
                || (origin["fireReason"] as? String) == "scheduled" {
                return true
            }
        }
        let promptSource = (obj["promptSource"] as? String) ?? ""
        if promptSource == "system" { return true }
        let entrypoint = (obj["entrypoint"] as? String) ?? ""
        guard promptSource == "sdk" || entrypoint.hasPrefix("sdk-") else { return false }

        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let head = String(trimmed.prefix(450))
        if head.hasPrefix("[Automated")
            || head.hasPrefix("<automation")
            || head.hasPrefix("<scheduled-task")
            || head.contains("waiting_external deferred follow-up")
            || head.contains("sidecar_precheck_gate") {
            return true
        }
        if head.range(of: #"(^|\n)\s*Task ID:\s*[0-9a-fA-F-]{8,}"#, options: .regularExpression) != nil {
            return true
        }
        guard trimmed.count >= 120 else { return false }
        let roleBrief = #"^You (run|are|write|report|execute|handle|operate|monitor|act|serve|manage|review|check|audit|triage|prepare|produce|draft|maintain|own|work)\b"#
        return head.range(of: roleBrief, options: .regularExpression) != nil
    }

    static func isSyntheticUserString(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return true }
        for p in syntheticPrefixes where trimmed.hasPrefix(p) {
            return true
        }
        return false
    }

    static func extractCleanUserText(from messageObj: Any) -> String? {
        guard let msg = messageObj as? [String: Any], let content = msg["content"] else { return nil }
        if let str = content as? String {
            if str.contains("<scheduled-task ") {
                if let closeIdx = str.range(of: "</scheduled-task>") {
                    let after = String(str[closeIdx.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
                    return after.isEmpty ? "Scheduled task" : after
                }
                let lines = str.components(separatedBy: "\n").dropFirst()
                let body = lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
                return body.isEmpty ? "Scheduled task" : body
            }
            return isSyntheticUserString(str) ? nil : str.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let blocks = content as? [[String: Any]] {
            var parts: [String] = []
            var imageCount = 0
            for b in blocks {
                let bType = (b["type"] as? String) ?? ""
                if bType == "text", let t = b["text"] as? String, !isSyntheticUserString(t) {
                    parts.append(t.trimmingCharacters(in: .whitespacesAndNewlines))
                } else if bType == "image" {
                    imageCount += 1
                }
            }
            if parts.isEmpty {
                return imageCount > 0 ? "[\(imageCount) image\(imageCount == 1 ? "" : "s") attached]" : nil
            }
            let joined = parts.joined(separator: "\n\n")
            return imageCount > 0 ? "\(joined)\n\n[\(imageCount) image\(imageCount == 1 ? "" : "s") attached]" : joined
        }
        return nil
    }

    static func extractAssistantVisibleText(from msg: [String: Any]) -> String? {
        guard let blocks = msg["content"] as? [[String: Any]] else { return nil }
        var parts: [String] = []
        for b in blocks where (b["type"] as? String) == "text" {
            if let t = (b["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty {
                parts.append(t)
            }
        }
        return parts.isEmpty ? nil : parts.joined(separator: "\n\n")
    }

    static func extractOutcomeCallouts(from markdown: String?) -> (summary: String?, action: String?) {
        guard let markdown, !markdown.isEmpty else { return (nil, nil) }
        var summary: String? = nil
        var action: String? = nil

        let lines = markdown.components(separatedBy: "\n")
        for raw in lines {
            var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            // Final replies box both callouts in a blockquote (`> **TL;DR:** ...`). Without this the
            // Claude Code card fell through to the first-substantive-line fallback and rendered the
            // raw `> TL;DR:` prefix, while the Antigravity card showed the clean sentence.
            while s.hasPrefix(">") { s = String(s.dropFirst()).trimmingCharacters(in: .whitespaces) }
            if s.hasPrefix("- ") || s.hasPrefix("* ") { s = String(s.dropFirst(2)).trimmingCharacters(in: .whitespaces) }
            if s.hasPrefix("**") { s = String(s.dropFirst(2)).trimmingCharacters(in: .whitespaces) }
            let lower = s.lowercased()
            if summary == nil, (lower.hasPrefix("tl;dr:") || lower.hasPrefix("tl;dr**:")) {
                if let colon = s.firstIndex(of: ":") {
                    let val = String(s[s.index(after: colon)...])
                        .replacingOccurrences(of: "**", with: "")
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    if !val.isEmpty { summary = val }
                }
            } else if action == nil, (lower.hasPrefix("от тебя:") || lower.hasPrefix("от тебя**:") || lower.hasPrefix("action:") || lower.hasPrefix("action**:")) {
                if let colon = s.firstIndex(of: ":") {
                    let val = String(s[s.index(after: colon)...])
                        .replacingOccurrences(of: "**", with: "")
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    if !val.isEmpty { action = val }
                }
            }
        }

        if summary == nil {
            for raw in lines {
                let clean = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                if clean.isEmpty || clean.hasPrefix("```") || clean.hasPrefix("#") || clean.hasPrefix("|") {
                    continue
                }
                let stripped = clean
                    .replacingOccurrences(of: "**", with: "")
                    .replacingOccurrences(of: "`", with: "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if stripped.count >= 8 {
                    summary = stripped.count > 180 ? String(stripped.prefix(177)) + "..." : stripped
                    break
                }
            }
        }
        return (summary, action)
    }

    // MARK: - Claude Code Model, Effort & Permission Mode (Lesson #47)

    static func canonicalEffort(_ raw: String?) -> String {
        let clean = (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch clean {
        case "low": return "low"
        case "med", "medium": return "medium"
        case "high": return "high"
        case "xhigh", "extra high", "extra": return "xhigh"
        case "max": return "max"
        default: return "high"
        }
    }

    static func displayEffort(_ raw: String) -> String {
        switch raw.lowercased() {
        case "low": return "Low"
        case "medium": return "Medium"
        case "high": return "High"
        case "xhigh": return "XHigh"
        case "max": return "Max"
        default: return raw.capitalized
        }
    }

    static func canonicalPermissionMode(_ raw: String?) -> String {
        let clean = (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        switch clean {
        case "", "auto": return "auto"
        case "bypassPermissions", "bypass", "full": return "bypassPermissions"
        case "acceptEdits": return "acceptEdits"
        case "plan": return "plan"
        case "manual", "default", "ask": return "manual"
        case "dontAsk": return "dontAsk"
        default: return clean
        }
    }

    static func deriveShortTitle(from prompt: String) -> String {
        let singleLine = prompt
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first(where: { !$0.isEmpty }) ?? "Claude Code session"
        if singleLine.count <= 64 { return singleLine }
        return String(singleLine.prefix(62)).trimmingCharacters(in: .whitespaces) + "..."
    }

    /// Splits a trailing effort token off a model spec. Lesson #47: the phone sends
    /// `"opus[1m] max"`, the HUD's own label reads `"Opus 1M (High)"`, and the desktop picker
    /// reads `"Opus 1M · High"`. All three have to yield the same base slug and effort.
    static func splitEffortSuffix(_ spec: String) -> (base: String, effort: String?) {
        var working = spec.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !working.isEmpty else { return ("", nil) }

        let knownEfforts: [String] = ["extra high", "xhigh", "medium", "med", "high", "low", "max"]
        var parsedEffort: String? = nil
        // Match trailing "(High)", "· High", or space-separated " high"
        if let parenOpen = working.lastIndex(of: "("), working.hasSuffix(")") {
            let inside = String(working[working.index(after: parenOpen)..<working.index(before: working.endIndex)])
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            if knownEfforts.contains(inside) {
                parsedEffort = canonicalEffort(inside)
                working = String(working[..<parenOpen]).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        } else if let dotRange = working.range(of: "·", options: .backwards) {
            let tail = String(working[dotRange.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if knownEfforts.contains(tail) {
                parsedEffort = canonicalEffort(tail)
                working = String(working[..<dotRange.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        } else {
            let lowerWorking = working.lowercased()
            for token in knownEfforts {
                let suffix = " \(token)"
                if lowerWorking.hasSuffix(suffix) {
                    parsedEffort = canonicalEffort(token)
                    working = String(working.dropLast(suffix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
                    break
                }
            }
        }
        return (working, parsedEffort)
    }

    /// `claude` has no `set_effort` control request, so a live warm process can only adopt a new
    /// effort by being recycled. Lesson #47: compare canonical forms, never raw strings, or
    /// `"med"` and `"medium"` would restart a healthy session on every model refresh.
    static func effortChangeRequiresRestart(current: String?, target: String?) -> Bool {
        canonicalEffort(current) != canonicalEffort(target)
    }

    // MARK: - JSON Booleans (Lesson #47: `NSNumber(false)` is not `nil`)

    /// `JSONSerialization` hands back `NSNumber(false)` for a JSON `false`, which is neither `nil`
    /// nor `NSNull`. Testing presence instead of value left three finished Claude Desktop chats
    /// stuck in orange `waitingForUser` forever.
    static func decodeJSONBool(_ value: Any?) -> Bool {
        if let b = value as? Bool { return b }
        if let n = value as? NSNumber { return n.boolValue }
        if let s = value as? String {
            let clean = s.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return !clean.isEmpty && clean != "false" && clean != "0"
        }
        if let d = value as? [String: Any] { return !d.isEmpty }
        return false
    }

    // MARK: - Claude Code Status Derivation

    static func claudeLiveStatusIsWaiting(_ s: String) -> Bool {
        guard !s.isEmpty else { return false }
        return s.contains("wait") || s.contains("input") || s.contains("permission")
            || s.contains("approval") || s.contains("blocked") || s.contains("ask")
    }

    /// A Desktop `interruptedAwaitingPerson` flag only means "waiting" while nobody has answered it.
    /// Lesson #47: expire the stale flag once the chat was focused after the turn edge, once the
    /// phone marked it seen, once a newer turn superseded it, or once it simply aged out.
    static func interruptWaitingApplies(
        interrupted: Bool,
        focusedAfterEdge: Bool,
        seenLocally: Bool,
        supersededByNewerTurn: Bool,
        lastActivityAgeSeconds: Double,
        waitingMaxAge: Double
    ) -> Bool {
        guard interrupted, !focusedAfterEdge, !seenLocally, !supersededByNewerTurn else { return false }
        return lastActivityAgeSeconds < waitingMaxAge
    }

    /// Ranking timestamp for a Claude Code transcript. Quitting the HUD tears down every live
    /// `claude` child and each one appends a trailing marker on its way out, which rewrites the
    /// file's mtime without adding a turn. Ranking on the newest timestamped record instead keeps
    /// months-old chats out of the top of the phone feed, and the mtime stays an upper bound so a
    /// transcript with a clock-skewed future record cannot pin itself to the top either.
    static func transcriptRankingTimestamp(newestRecordAt: Date?, fileModifiedAt: Date) -> Date {
        guard let newestRecordAt else { return fileModifiedAt }
        return min(newestRecordAt, fileModifiedAt)
    }

    // MARK: - Last-Write-Wins Reconciliation (Lessons #19 and #25)

    enum LWWOutcome: Equatable {
        /// The incoming write carries a timestamp older than what already landed: drop it, but
        /// re-push the current value so the sender clears its pending op.
        case rejectStale
        /// Accept the write and persist this timestamp.
        case accept(timestampMs: Double)
    }

    /// Reconciles one offline color-tag or done-state write against what the Mac already stored.
    /// `incomingTsMs == nil` means a local edit happening right now, which always wins. A remote
    /// op is rejected only when a strictly newer write already landed, with a 1 ms tolerance so
    /// clock jitter between the phone and the Mac cannot drop a legitimate edit. There is
    /// deliberately no time-based expiry: a tag set while the HUD was offline must still land.
    static func reconcileLWW(existingTsMs: Double, incomingTsMs: Double?, nowMs: Double) -> LWWOutcome {
        let effectiveTs = (incomingTsMs ?? nowMs) > 0 ? (incomingTsMs ?? nowMs) : nowMs
        if incomingTsMs != nil && existingTsMs > effectiveTs + 1.0 {
            return .rejectStale
        }
        return .accept(timestampMs: max(effectiveTs, existingTsMs))
    }

    // MARK: - Errors & Unflushed Steps That Never Reach The Transcript (Lessons #57 & #59)

    /// `steps.step_type` of a user prompt in `conversations/<id>.db`.
    static let storeUserStepType = 14

    /// `steps.step_type` of an error in `conversations/<id>.db`.
    static let storeErrorStepType = 17

    struct StoreUserStep: Equatable {
        let text: String
        let createdAt: String
    }

    struct StoreErrorStep: Equatable {
        let title: String
        let message: String
        let createdAt: String
    }

    struct UnansweredTurnError: Equatable {
        let title: String
        let message: String
        let timestamp: String
    }

    /// Reads the fields of one protobuf message. `nil` when the bytes are not a well-formed message.
    private static func protobufFields(_ bytes: ArraySlice<UInt8>) -> [(number: Int, varint: UInt64, bytes: ArraySlice<UInt8>)]? {
        var index = bytes.startIndex
        func readVarint() -> UInt64? {
            var value: UInt64 = 0
            var shift: UInt64 = 0
            while index < bytes.endIndex, shift < 64 {
                let byte = bytes[index]
                index += 1
                value |= UInt64(byte & 0x7F) << shift
                if byte < 0x80 { return value }
                shift += 7
            }
            return nil
        }
        var out: [(number: Int, varint: UInt64, bytes: ArraySlice<UInt8>)] = []
        while index < bytes.endIndex {
            guard let tag = readVarint(), tag >> 3 > 0, tag >> 3 < 1 << 29 else { return nil }
            let number = Int(tag >> 3)
            switch tag & 7 {
            case 0:
                guard let value = readVarint() else { return nil }
                out.append((number, value, []))
            case 1, 5:
                let width = tag & 7 == 1 ? 8 : 4
                guard bytes.endIndex - index >= width else { return nil }
                index += width
            case 2:
                guard let length = readVarint(), length <= UInt64(bytes.endIndex - index) else { return nil }
                let end = index + Int(length)
                out.append((number, 0, bytes[index..<end]))
                index = end
            default:
                return nil
            }
        }
        return out
    }

    /// Antigravity writes a step to `transcript.jsonl` only once a later step exists, so the error
    /// that ends a turn stays in the conversation database alone and the chat looks empty. Decodes
    /// that row's `step_payload`: field 24.3 is the error (1 = readable text, 2 = raw text,
    /// 10 = `google.rpc` details as JSON) and 5.1 is the creation time.
    static func decodeStoreErrorStep(payload: [UInt8], timeZone: TimeZone, now: Date) -> StoreErrorStep? {
        func child(_ parent: ArraySlice<UInt8>, _ number: Int) -> ArraySlice<UInt8>? {
            protobufFields(parent)?.first { $0.number == number && !$0.bytes.isEmpty }?.bytes
        }
        guard let error = child(payload[...], 24).flatMap({ child($0, 3) }),
              let fields = protobufFields(error) else { return nil }
        func text(_ number: Int) -> String {
            fields.first { $0.number == number && !$0.bytes.isEmpty }
                .map { String(decoding: $0.bytes, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) } ?? ""
        }
        let raw = text(1).isEmpty ? text(2) : text(1)
        guard !raw.isEmpty else { return nil }

        var createdAt = ""
        if let stamp = child(payload[...], 5).flatMap({ child($0, 1) }),
           let seconds = protobufFields(stamp)?.first(where: { $0.number == 1 })?.varint,
           seconds < 253_402_300_800 {
            createdAt = ISO8601DateFormatter().string(from: Date(timeIntervalSince1970: Double(seconds)))
        }

        for field in fields where field.number == 10 {
            guard let info = try? JSONSerialization.jsonObject(with: Data(field.bytes)) as? [String: Any],
                  info["reason"] as? String == "QUOTA_EXHAUSTED" else { continue }
            let meta = info["metadata"] as? [String: Any] ?? [:]
            let model = meta["model"] as? String ?? ""
            let limit = model.isEmpty ? "The Antigravity limit is used up" : "The Antigravity limit for \(model) is used up"
            // The server's "Resets in 35m" goes stale the moment it is stored, so show a clock time.
            guard let resetAt = (meta["quotaResetTimeStamp"] as? String).flatMap({ ISO8601DateFormatter().date(from: $0) }) else {
                return StoreErrorStep(title: "Quota used up", message: "\(limit). \(raw)", createdAt: createdAt)
            }
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = timeZone
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = timeZone
            formatter.dateFormat = calendar.isDate(resetAt, inSameDayAs: now) ? "HH:mm" : "MMM d, HH:mm"
            return StoreErrorStep(
                title: "Quota used up",
                message: "\(limit), so the agent never answered. It resets at \(formatter.string(from: resetAt)). Tap Retry after that, or continue in the other engine now.",
                createdAt: createdAt
            )
        }
        return StoreErrorStep(title: "Agent terminated due to error", message: raw, createdAt: createdAt)
    }

    /// Decodes a `USER_INPUT` row (`step_type = 14`) from `conversations/<id>.db` when the turn
    /// stopped before `transcript.jsonl` was created or flushed. Field 19.2 holds the clean prompt
    /// string (19.3.1 as item fallback) and 5.1.1 holds the creation timestamp in seconds.
    static func decodeStoreUserStep(payload: [UInt8]) -> StoreUserStep? {
        func child(_ parent: ArraySlice<UInt8>, _ number: Int) -> ArraySlice<UInt8>? {
            protobufFields(parent)?.first { $0.number == number && !$0.bytes.isEmpty }?.bytes
        }
        guard let userMsg = child(payload[...], 19),
              let fields = protobufFields(userMsg) else { return nil }
        var raw = fields.first { $0.number == 2 && !$0.bytes.isEmpty }
            .map { String(decoding: $0.bytes, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) } ?? ""
        if raw.isEmpty,
           let item = fields.first(where: { $0.number == 3 && !$0.bytes.isEmpty })?.bytes,
           let itemFields = protobufFields(item) {
            raw = itemFields.first { $0.number == 1 && !$0.bytes.isEmpty }
                .map { String(decoding: $0.bytes, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) } ?? ""
        }
        guard !raw.isEmpty else { return nil }

        var createdAt = ""
        if let stamp = child(payload[...], 5).flatMap({ child($0, 1) }),
           let seconds = protobufFields(stamp)?.first(where: { $0.number == 1 })?.varint,
           seconds > 0,
           seconds < 253_402_300_800 {
            createdAt = ISO8601DateFormatter().string(from: Date(timeIntervalSince1970: Double(seconds)))
        }
        return StoreUserStep(text: raw, createdAt: createdAt)
    }

    /// Surfaces an actionable Retry / Handoff error card when an idle conversation ends on a user
    /// message with zero planner work and zero recorded error (for example a 1-step turn cancelled
    /// or dropped before step 1). Requires at least `minIdleSeconds` since the user message so a
    /// freshly submitted prompt never flashes an error before the runtime flips to running.
    static func unansweredIdleTurnError(
        isRunningNow: Bool,
        isWithinRetryGrace: Bool,
        hasPendingQuestions: Bool,
        hasQueuedMessages: Bool,
        hasExistingError: Bool,
        lastMessageRole: String?,
        lastMessageTimestamp: String,
        fallbackModifiedAt: Date?,
        now: Date,
        minIdleSeconds: TimeInterval = 15.0
    ) -> UnansweredTurnError? {
        guard !isRunningNow,
              !isWithinRetryGrace,
              !hasPendingQuestions,
              !hasQueuedMessages,
              !hasExistingError,
              lastMessageRole == "user" else {
            return nil
        }

        var referenceDate: Date? = nil
        let trimmedTs = lastMessageTimestamp.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedTs.isEmpty {
            let isoFrac = ISO8601DateFormatter()
            isoFrac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            let isoPlain = ISO8601DateFormatter()
            isoPlain.formatOptions = [.withInternetDateTime]
            referenceDate = isoFrac.date(from: trimmedTs) ?? isoPlain.date(from: trimmedTs)
        }
        if referenceDate == nil {
            referenceDate = fallbackModifiedAt
        }
        if let ref = referenceDate, now.timeIntervalSince(ref) < minIdleSeconds {
            return nil
        }

        let effectiveTimestamp: String
        if !trimmedTs.isEmpty {
            effectiveTimestamp = trimmedTs
        } else if let fallbackModifiedAt {
            effectiveTimestamp = ISO8601DateFormatter().string(from: fallbackModifiedAt)
        } else {
            effectiveTimestamp = ""
        }
        return UnansweredTurnError(
            title: "Turn stopped before answering",
            message: "The agent went idle before generating a reply. Tap Retry to run this message again, or continue in the other engine.",
            timestamp: effectiveTimestamp
        )
    }

    // MARK: - Silent Finished Turns (commit b5c6392)

    /// Antigravity keeps a turn's prose in `PLANNER_RESPONSE.content`, yet a tool-heavy turn can
    /// burn hundreds of steps with that field empty and then stop. Without a fallback the phone
    /// renders the person's own bubbles and nothing else, so a turn that died mid-work looks
    /// exactly like a turn still thinking. Returns the placeholder reply to append, or `nil` when
    /// the turn has nothing to confess.
    static func silentTurnPlaceholder(
        steps: [[String: Any]],
        isRunningNow: Bool,
        hasPendingQuestions: Bool,
        lastMessageRole: String?,
        latestThinking: String,
        latestTools: [String]
    ) -> String? {
        let lastSignificantType = steps.reversed()
            .first { ($0["type"] as? String) != "CHECKPOINT" }
            .flatMap { $0["type"] as? String } ?? ""
        guard !isRunningNow,
              !hasPendingQuestions,
              lastSignificantType != "ERROR_MESSAGE",
              lastMessageRole != "assistant" else { return nil }

        var plannerStepsSinceReply = 0
        var toolRunsSinceReply = 0
        scan: for step in steps.reversed() {
            switch step["type"] as? String ?? "" {
            case "USER_INPUT", "ERROR_MESSAGE":
                break scan
            case "PLANNER_RESPONSE":
                let content = (step["content"] as? String ?? "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !content.isEmpty { break scan }
                plannerStepsSinceReply += 1
            case "GENERIC":
                toolRunsSinceReply += 1
            default:
                continue
            }
        }

        guard plannerStepsSinceReply > 0 else { return nil }
        let stepsPart = plannerStepsSinceReply == 1 ? "1 planning step" : "\(plannerStepsSinceReply) planning steps"
        let toolsPart = toolRunsSinceReply == 1 ? "1 tool run" : "\(toolRunsSinceReply) tool runs"
        var lines = [
            "\u{23F3} **No written reply for this turn.**",
            "The agent ran \(stepsPart) and \(toolsPart), then went idle without answering. Send a short nudge to make it summarize what it did."
        ]
        let thinkingTail = latestThinking.trimmingCharacters(in: .whitespacesAndNewlines)
        if !thinkingTail.isEmpty {
            lines.append("**Last thinking:** \(String(thinkingTail.suffix(400)))")
        }
        let toolTail = latestTools.filter { !$0.isEmpty }.suffix(4)
        if !toolTail.isEmpty {
            lines.append("**Last tools:** \(toolTail.joined(separator: ", "))")
        }
        return lines.joined(separator: "\n\n")
    }

    // MARK: - Dual-Engine Recent Feed (Lesson #52)

    enum EngineSelection: String, Equatable {
        case antigravity
        case claudeCode
    }

    /// `GET /api/recent-chats?engine=` and `/api/archived-chats?engine=`. Filtering client-side on
    /// the 20 rows already in RAM is what starved the `Recent` feed, so the parameter has to reach
    /// the SQLite scan. An unknown or missing value means "both engines", never "nothing".
    static func parseEngineFilter(_ raw: String?) -> EngineSelection? {
        let clean = (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if clean == "antigravity" || clean == "agy" { return .antigravity }
        if clean == "claude_code" || clean == "claude" { return .claudeCode }
        return nil
    }

    /// Extends the contiguous chronological prefix of the merged `Recent` feed until both engines
    /// reach `minPerEngine`, or until the scan cap runs out. 18-20 Claude Code runs in a row used
    /// to push every Antigravity chat out of the fixed 20-row slice. The prefix stays contiguous
    /// on purpose: interleaving would leave pagination offset gaps.
    static func adaptiveDualEngineTakeCount(
        isClaudeCodeFlags flags: [Bool],
        limit: Int,
        minPerEngine: Int,
        scanCap: Int
    ) -> Int {
        var takeCount = min(limit, flags.count)
        guard minPerEngine > 0, takeCount < flags.count else { return takeCount }
        let cap = min(scanCap, flags.count)
        let totalAgyInCap = flags[..<cap].filter { !$0 }.count
        let totalCcInCap = flags[..<cap].filter { $0 }.count
        let targetAgy = min(minPerEngine, totalAgyInCap)
        let targetCc = min(minPerEngine, totalCcInCap)
        var agySeen = flags[..<takeCount].filter { !$0 }.count
        var ccSeen = flags[..<takeCount].filter { $0 }.count
        while takeCount < cap && (agySeen < targetAgy || ccSeen < targetCc) {
            if flags[takeCount] {
                ccSeen += 1
            } else {
                agySeen += 1
            }
            takeCount += 1
        }
        return takeCount
    }

    // MARK: - Subagent & Async Task Activity (Lesson #13)

    struct LaunchedTaskProbe {
        let isDaemon: Bool
        /// Seconds since the task announced itself, measured against the transcript mtime when the
        /// task line carried no timestamp of its own.
        let ageSeconds: Double
        /// Upper bound for this kind of task. A true daemon gets 24h, a foreground command much less.
        let maxExpectedAge: Double

        init(isDaemon: Bool, ageSeconds: Double, maxExpectedAge: Double) {
            self.isDaemon = isDaemon
            self.ageSeconds = ageSeconds
            self.maxExpectedAge = maxExpectedAge
        }
    }

    /// Splits the launched background tasks of one chat into still-running non-daemon tasks
    /// (always visible, the chat is genuinely working) and daemons (hidden behind the
    /// "Show background daemons" setting). Returns indices into `tasks` so the caller keeps its
    /// own richer task model. Crashed rows must age out, or a dead task pins a chat as running.
    static func partitionActiveTasks(
        tasks: [LaunchedTaskProbe],
        finished: [Bool]
    ) -> (nonDaemon: [Int], daemon: [Int]) {
        var nonDaemon: [Int] = []
        var daemon: [Int] = []
        for (idx, task) in tasks.enumerated() {
            if idx < finished.count && finished[idx] { continue }
            guard task.ageSeconds <= task.maxExpectedAge else { continue }
            if task.isDaemon {
                daemon.append(idx)
            } else {
                nonDaemon.append(idx)
            }
        }
        return (nonDaemon, daemon)
    }

    /// Whether an Antigravity row belongs in the active list at all. Lesson #13: when the planner
    /// ends a turn to await a background command, a `schedule` timer or a subagent, Antigravity
    /// flips `status` to `CASCADE_RUN_STATUS_IDLE` while `not_fully_idle` stays `1`. Gating all of
    /// those behind "Show background daemons" dropped live parent chats out of every surface.
    static func activeChatVisibility(
        status: String,
        modAgeSeconds: Double,
        notFullyIdle: Bool,
        hasActiveSubagents: Bool,
        nonDaemonTaskCount: Int,
        daemonTaskCount: Int,
        allBackgroundTaskIdsCount: Int,
        includeBackgroundDaemons: Bool
    ) -> (visible: Bool, isDirectRunning: Bool, hasActiveNonDaemonTask: Bool, hasActiveDaemonTask: Bool) {
        let isDirectRunning = (status == "CASCADE_RUN_STATUS_RUNNING" || status == "CASCADE_RUN_STATUS_BUSY")
            && modAgeSeconds <= 12 * 3600
        // A chat whose transcript names no task at all but still reports `not_fully_idle` is
        // almost certainly mid-turn on a tool the tail scanner did not reach. Trust it for 3 hours.
        let hasFallbackRecentTask = notFullyIdle
            && allBackgroundTaskIdsCount == 0
            && modAgeSeconds <= 3 * 3600
        let hasActiveNonDaemonTask = notFullyIdle && (nonDaemonTaskCount > 0 || hasFallbackRecentTask)
        let hasActiveDaemonTask = notFullyIdle
            && !hasActiveNonDaemonTask
            && daemonTaskCount > 0
            && includeBackgroundDaemons
        let visible = isDirectRunning || hasActiveSubagents || hasActiveNonDaemonTask || hasActiveDaemonTask
        return (visible, isDirectRunning, hasActiveNonDaemonTask, hasActiveDaemonTask)
    }

    // MARK: - Question Identity (an Approve tap may only answer the question the person saw)

    /// Outcome of submitting an answer. `code` is set only when the bridge refused to touch the agent,
    /// and `/api/chat/{id}/answer` turns it into HTTP 409.
    struct QuestionAnswerResult: Equatable {
        let ok: Bool
        let error: String?
        var code: String? = nil
        /// No confirmation came back, so nobody can say whether the agent has the answer.
        var mayHaveArrived = false
        /// A question was open and the answer to it failed. Set only by paths that can tell this from
        /// "nothing was open".
        var questionWasOpen = false

        /// Whether a typed or spoken answer may go out as an ordinary message: only when there was no
        /// question to answer. A failed answer never turns into a message.
        var allowsMessageInstead: Bool { !ok && code == nil && !mayHaveArrived && !questionWasOpen }

        static func refused(_ refusal: QuestionRefusal) -> QuestionAnswerResult {
            QuestionAnswerResult(ok: false, error: refusal.message, code: refusal.rawValue)
        }
    }

    /// Machine-readable reasons, shared with `cloud-hetzner/agy_linux_bridge.py` and the phone.
    enum QuestionRefusal: String {
        case notPending = "question_not_pending"
        case changed = "question_changed"
        case notVisible = "question_not_visible"

        var message: String {
            switch self {
            case .notPending: return "This question was already answered"
            case .changed: return "The agent is asking a different question now, nothing was sent"
            case .notVisible: return "Antigravity is not showing this question, nothing was sent"
            }
        }
    }

    /// Claude Code gives every `can_use_tool` request its own id, so the identity comes straight from it.
    static func claudeQuestionId(requestId: String, toolUseId: String) -> String {
        "cc:\(requestId):\(toolUseId)"
    }

    /// Antigravity's `ask_question` has no id of its own. The conversation, the step, the position of
    /// the call inside that step and the visible text together name one prompt and survive a restart.
    /// The text is part of it because editing an earlier message makes Antigravity reuse step indices.
    static func antigravityQuestionId(
        conversationId: String,
        stepIndex: Int?,
        toolOrdinal: Int,
        questions: [[String: Any]]
    ) -> String? {
        guard !questions.isEmpty else { return nil }
        var parts = [conversationId, stepIndex.map(String.init) ?? "-", String(toolOrdinal)]
        for q in questions {
            parts.append((q["question"] as? String) ?? "")
            parts.append((q["isMultiSelect"] as? Bool) == true ? "multi" : "single")
            parts.append(contentsOf: (q["options"] as? [String]) ?? [])
        }
        // FNV-1a 64: `Hasher` is seeded per process and would change the id on every launch.
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for part in parts {
            for byte in Array(part.utf8) + [0x1f] {
                hash ^= UInt64(byte)
                hash = hash &* 0x0000_0100_0000_01b3
            }
        }
        return "agy:" + String(hash, radix: 16)
    }

    static func attachQuestionId(_ id: String?, to questions: [[String: Any]]) -> [[String: Any]] {
        guard let id, !id.isEmpty else { return questions }
        return questions.map { $0.merging(["questionId": id]) { _, new in new } }
    }

    /// One tap can answer a prompt only when it is a single question that takes a single option.
    static func isSingleChoicePrompt(_ questions: [[String: Any]]) -> Bool {
        questions.count == 1 && (questions[0]["isMultiSelect"] as? Bool) != true
    }

    /// `nil` means the answer may go through. A request without an id comes from an older app build
    /// and keeps its previous behaviour.
    static func refusalForAnswer(requestedId: String?, pendingId: String?, justAnswered: Bool = false) -> QuestionRefusal? {
        guard let requested = normalizedQuestionId(requestedId) else { return nil }
        guard let pending = normalizedQuestionId(pendingId) else { return .notPending }
        if requested != pending { return .changed }
        return justAnswered ? .notPending : nil
    }

    static func normalizedQuestionId(_ raw: String?) -> String? {
        guard let clean = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !clean.isEmpty else { return nil }
        return clean
    }

    /// Whether the text of the dialog on screen belongs to the expected question. The transcript check
    /// runs first. This one covers the page still showing another chat right after navigation.
    /// Markdown is rendered in the dialog, so only letters and digits are compared.
    static func dialogShowsQuestion(
        dialogText: String,
        question: String,
        options: [String],
        justNavigated: Bool
    ) -> Bool {
        let shown = lettersAndDigits(dialogText)
        let withoutLinkTargets = question.replacingOccurrences(
            of: #"\]\([^)]*\)"#, with: "]", options: .regularExpression
        )
        let wanted = String(lettersAndDigits(withoutLinkTargets).prefix(24))
        if !wanted.isEmpty && shown.contains(wanted) { return true }
        // Two chats can both offer Yes and No, so options alone are no proof after a chat switch.
        guard !justNavigated else { return false }
        let labels = options.map { String(lettersAndDigits($0).prefix(24)) }.filter { !$0.isEmpty }
        return !labels.isEmpty && labels.allSatisfy { shown.contains($0) }
    }

    private static func lettersAndDigits(_ text: String) -> String {
        String(String.UnicodeScalarView(
            text.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }
        ))
    }
}
