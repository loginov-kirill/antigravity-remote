import SwiftUI
import PhotosUI
import UniformTypeIdentifiers
import UIKit
import AVFoundation
import ImageIO
import SafariServices

// MARK: - Antigravity Dark Theme Palette (matching native Antigravity mobile aesthetic)

enum AGYTheme {
    static let bg = Color(red: 0.055, green: 0.059, blue: 0.071)         // #0E0F12
    static let surface = Color(red: 0.094, green: 0.102, blue: 0.122)    // #181A1F
    static let surfaceElevated = Color(red: 0.122, green: 0.133, blue: 0.157) // #1F2228
    static let border = Color.white.opacity(0.08)
    static let divider = Color.white.opacity(0.06)
    static let textPrimary = Color(red: 0.90, green: 0.91, blue: 0.94)
    static let textSecondary = Color(red: 0.56, green: 0.58, blue: 0.63)
    static let textMuted = Color(red: 0.42, green: 0.44, blue: 0.49)
    static let accent = Color(red: 0.28, green: 0.68, blue: 1.0)
}

private extension View {
    /// Caps text at a comfortable line length and centers it. A phone is narrower than the cap.
    func readableColumn(_ maxWidth: CGFloat = 820) -> some View {
        frame(maxWidth: maxWidth)
            .frame(maxWidth: .infinity)
    }
}

private func dismissKeyboard() {
    UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
}

extension ChatColorTag {
    var color: Color {
        let c = rgb
        return Color(red: c.r, green: c.g, blue: c.b)
    }

    var uiColor: UIColor {
        let c = rgb
        return UIColor(red: c.r, green: c.g, blue: c.b, alpha: 1.0)
    }

    func menuDotImage() -> UIImage {
        let size = CGSize(width: 14, height: 14)
        let renderer = UIGraphicsImageRenderer(size: size)
        return renderer.image { ctx in
            let rect = CGRect(x: 1, y: 1, width: 12, height: 12)
            ctx.cgContext.setFillColor(uiColor.cgColor)
            ctx.cgContext.fillEllipse(in: rect)
        }.withRenderingMode(.alwaysOriginal)
    }
}

private final class RelativeTimeParserCache {
    static let shared = RelativeTimeParserCache()
    private let fmtBasic: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()
    private let fmtFractional: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    private var parsedDates: [String: Date] = [:]

    func date(from isoString: String) -> Date? {
        if let cached = parsedDates[isoString] {
            return cached
        }
        guard let parsed = fmtBasic.date(from: isoString) ?? fmtFractional.date(from: isoString) else {
            return nil
        }
        if parsedDates.count > 400 {
            parsedDates.removeAll(keepingCapacity: true)
        }
        parsedDates[isoString] = parsed
        return parsed
    }
}

private func formatRelativeTime(_ isoString: String) -> String {
    guard !isoString.isEmpty,
          let date = RelativeTimeParserCache.shared.date(from: isoString),
          date.timeIntervalSince1970 > 946_684_800 else {
        return ""
    }
    let sec = max(0, Int(Date().timeIntervalSince(date)))
    if sec < 60 { return "now" }
    let min = sec / 60
    if min < 60 { return "\(min)m" }
    let hrs = min / 60
    if hrs < 24 { return "\(hrs)h" }
    let days = hrs / 24
    return "\(days)d"
}

/// Merged, case-insensitive match ranges of a search query inside a snippet.
/// The whole query wins first; multi-word queries also highlight their single
/// words so a snippet that only carries one of them still shows why it matched.
private func agySearchMatchRanges(in text: String, query: String) -> [Range<String.Index>] {
    let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, !text.isEmpty else { return [] }

    var terms: [String] = [trimmed]
    let tokens: [String] = trimmed
        .split(separator: " ", omittingEmptySubsequences: true)
        .map(String.init)
        .filter { $0.count >= 2 }
    if tokens.count > 1 {
        terms.append(contentsOf: tokens)
    }

    let options: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]
    var found: [Range<String.Index>] = []
    for term in terms {
        var cursor = text.startIndex
        while cursor < text.endIndex, found.count < 24 {
            guard let hit = text.range(of: term, options: options, range: cursor..<text.endIndex) else { break }
            found.append(hit)
            cursor = hit.upperBound
        }
        if found.count >= 24 { break }
    }
    guard !found.isEmpty else { return [] }

    found.sort { $0.lowerBound < $1.lowerBound }
    var merged: [Range<String.Index>] = []
    for range in found {
        guard let last = merged.last else {
            merged.append(range)
            continue
        }
        if range.lowerBound <= last.upperBound {
            if range.upperBound > last.upperBound {
                merged[merged.count - 1] = last.lowerBound..<range.upperBound
            }
        } else {
            merged.append(range)
        }
    }
    return merged
}

/// One-line snippet `Text` with the matched term emphasised in the accent color.
private func agyHighlightedSnippet(_ text: String, query: String) -> Text {
    let matches = agySearchMatchRanges(in: text, query: query)
    guard !matches.isEmpty else {
        return Text(text).foregroundStyle(AGYTheme.textSecondary)
    }
    var out = Text("")
    var cursor = text.startIndex
    for range in matches {
        if range.lowerBound > cursor {
            out = out + Text(String(text[cursor..<range.lowerBound])).foregroundStyle(AGYTheme.textSecondary)
        }
        out = out + Text(String(text[range])).bold().foregroundStyle(AGYTheme.accent)
        cursor = range.upperBound
    }
    if cursor < text.endIndex {
        out = out + Text(String(text[cursor...])).foregroundStyle(AGYTheme.textSecondary)
    }
    return out
}

func makeDownsampledThumbnail(from data: Data, maxPixelSize: Int = 180) -> UIImage? {
    let options: [CFString: Any] = [
        kCGImageSourceShouldCache: false
    ]
    guard let src = CGImageSourceCreateWithData(data as CFData, options as CFDictionary) else {
        return nil
    }
    let thumbOptions: [CFString: Any] = [
        kCGImageSourceCreateThumbnailFromImageAlways: true,
        kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
        kCGImageSourceCreateThumbnailWithTransform: true,
        kCGImageSourceShouldCacheImmediately: true
    ]
    guard let cgImage = CGImageSourceCreateThumbnailAtIndex(src, 0, thumbOptions as CFDictionary) else {
        return nil
    }
    return UIImage(cgImage: cgImage)
}

/// Normalizes PhotosPicker items for Antigravity Desktop (which accepts png/jpg/jpeg/gif/webp and mp4/webm,
/// not HEIC/HEIF/MOV). Converts HEIC/HEIF/TIFF/BMP or oversized images (> 3 MB) to <= 2048px JPEG,
/// enforces the 30 MB limit on videos, and returns a clear user-facing error instead of failing silently.
private func preparePickedPhotoAttachment(
    from item: PhotosPickerItem,
    index: Int
) async -> (attachment: PendingAttachment?, error: String?) {
    let rawData: Data
    do {
        guard let loaded = try await item.loadTransferable(type: Data.self), !loaded.isEmpty else {
            return (nil, "Could not load photo #\(index + 1)")
        }
        rawData = loaded
    } catch {
        return (nil, "Could not load photo #\(index + 1): \(error.localizedDescription)")
    }

    return await prepareMediaAttachment(data: rawData, contentType: item.supportedContentTypes.first, index: index)
}

let attachmentByteLimit = 30 * 1024 * 1024

/// Shared by the photo picker and drag and drop: converts what the agents cannot open and shrinks
/// large photos. `suggestedName` is nil for the picker, which has no names to offer.
func prepareMediaAttachment(
    data rawData: Data,
    contentType: UTType?,
    index: Int,
    suggestedName: String? = nil
) async -> (attachment: PendingAttachment?, error: String?) {
    func fileName(_ fallback: String, _ ext: String) -> String {
        guard let suggestedName else { return "\(fallback).\(ext)" }
        return DroppedFileName.make(suggested: suggestedName, fileExtension: ext, fallback: fallback)
    }

    let rawExt = (contentType?.preferredFilenameExtension ?? "jpg").lowercased()
    let isVideo = contentType?.conforms(to: .movie) == true || contentType?.conforms(to: .video) == true
    let ts = Int(Date().timeIntervalSince1970)

    if isVideo {
        if rawData.count > attachmentByteLimit {
            return (nil, "Video #\(index + 1) exceeds 30 MB")
        }
        let name = fileName("video_\(ts)_\(index + 1)", rawExt)
        let thumb = await Task.detached(priority: .userInitiated) {
            makeDownsampledThumbnail(from: rawData, maxPixelSize: 180)
        }.value
        return (PendingAttachment(name: name, data: rawData, thumbnail: thumb), nil)
    }

    let acceptedWebImageExts: Set<String> = ["png", "jpg", "jpeg", "gif", "webp"]
    let needsJPEGConversion = !acceptedWebImageExts.contains(rawExt) || rawData.count > 3 * 1024 * 1024

    let processed: (data: Data, ext: String, thumb: UIImage?) = await Task.detached(priority: .userInitiated) {
        if needsJPEGConversion {
            let options: [CFString: Any] = [kCGImageSourceShouldCache: false]
            if let src = CGImageSourceCreateWithData(rawData as CFData, options as CFDictionary) {
                let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]
                let pw = (props?[kCGImagePropertyPixelWidth] as? Int) ?? 0
                let ph = (props?[kCGImagePropertyPixelHeight] as? Int) ?? 0
                let isTallFullPage = pw > 0 && ph > pw * 3
                let maxEdge = isTallFullPage ? min(14_000, max(2048, ph)) : 2048
                let quality: CGFloat = isTallFullPage ? 0.72 : 0.85
                let resizeOptions: [CFString: Any] = [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceThumbnailMaxPixelSize: maxEdge,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceShouldCacheImmediately: true
                ]
                if let cgImage = CGImageSourceCreateThumbnailAtIndex(src, 0, resizeOptions as CFDictionary),
                   let jpeg = UIImage(cgImage: cgImage).jpegData(compressionQuality: quality) {
                    let thumb = makeDownsampledThumbnail(from: jpeg, maxPixelSize: 180)
                    return (jpeg, "jpg", thumb)
                }
            }
            if let uiImage = UIImage(data: rawData),
               let jpeg = uiImage.jpegData(compressionQuality: 0.85) {
                let thumb = makeDownsampledThumbnail(from: jpeg, maxPixelSize: 180)
                return (jpeg, "jpg", thumb)
            }
        }
        let normalizedExt = (rawExt == "jpeg") ? "jpg" : rawExt
        let thumb = makeDownsampledThumbnail(from: rawData, maxPixelSize: 180)
        return (rawData, normalizedExt, thumb)
    }.value

    if processed.data.count > attachmentByteLimit {
        return (nil, "Photo #\(index + 1) exceeds 30 MB")
    }

    let name = fileName("photo_\(ts)_\(index + 1)", processed.ext)
    return (PendingAttachment(name: name, data: processed.data, thumbnail: processed.thumb), nil)
}

// MARK: - Compact Custom Model + Thinking Depth Selector (Neon, Helium, Carbon)

private let claudeBrandAccent = AgentEngine.claudeCode.accentColor

extension AgentEngine {
    var accentColor: Color {
        let c = badgeRGB
        return Color(red: c.r, green: c.g, blue: c.b)
    }
}

/// Compact engine capsule ("AGY" / "Claude") so every chat row says which runtime it runs on.
private struct EngineBadge: View {
    let engine: AgentEngine
    var fontSize: CGFloat = 9.5
    var hPadding: CGFloat = 5
    var vPadding: CGFloat = 1

    var body: some View {
        Text(engine.shortLabel)
            .keepsWidth()
            .listFont(fontSize, weight: .bold)
            .foregroundStyle(engine.accentColor)
            .padding(.horizontal, hPadding)
            .padding(.vertical, vPadding)
            .background(engine.accentColor.opacity(0.16))
            .clipShape(Capsule())
    }
}

/// Compact "Archived on Mac" capsule for vault-only search hits.
private struct VaultOnlyBadge: View {
    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: "archivebox.fill")
                .listFont(8.5, weight: .bold)
            Text("Archived on Mac")
                .lineLimit(1)
                .listFont(9.5, weight: .bold)
        }
        .foregroundStyle(AGYTheme.textMuted)
        .padding(.horizontal, 5.5)
        .padding(.vertical, 1.5)
        .background(AGYTheme.surfaceElevated)
        .overlay(Capsule().stroke(AGYTheme.border, lineWidth: 1))
        .clipShape(Capsule())
    }
}

/// One "All history" row: title, project, engine badge, relative date and the
/// matched snippet. Vault-only rows are not tappable and say why instead.
private struct ChatSearchResultRow: View {
    let hit: ChatSearchHit
    let query: String
    let onOpen: () -> Void

    private var dateLabel: String {
        formatRelativeTime(hit.updatedAt)
    }

    private var titleLine: some View {
        HStack(spacing: 5) {
            EngineBadge(engine: hit.resolvedEngine)
            Text(hit.displayTitle)
                .listFont(14)
                .foregroundStyle(AGYTheme.textPrimary)
                .lineLimit(1)
            Spacer(minLength: 6)
            Text(dateLabel)
                .keepsWidth()
                .listFont(12)
                .foregroundStyle(AGYTheme.textMuted)
        }
    }

    @ViewBuilder
    private var metaLine: some View {
        HStack(spacing: 6) {
            Text(hit.displayProjectName)
                .listFont(11, weight: .medium)
                .foregroundStyle(AGYTheme.textSecondary)
                .lineLimit(1)
            if hit.isVaultOnly {
                VaultOnlyBadge()
            } else if !hit.matchedInLabel.isEmpty {
                Text(hit.matchedInLabel)
                    .lineLimit(1)
                    .listFont(10, weight: .medium)
                    .foregroundStyle(AGYTheme.textMuted)
            }
            Spacer(minLength: 4)
        }
    }

    @ViewBuilder
    private var snippetLine: some View {
        let snippet: String = hit.displaySnippet
        if !snippet.isEmpty {
            agyHighlightedSnippet(snippet, query: query)
                .listFont(12)
                .lineLimit(1)
                .truncationMode(.tail)
        }
    }

    @ViewBuilder
    private var vaultNote: some View {
        if hit.isVaultOnly {
            Text("Only in the Mac vault archive, so it cannot be opened here. Open it on the Mac.")
                .listFont(10.5)
                .foregroundStyle(AGYTheme.textMuted)
                .lineLimit(2)
        }
    }

    private var rowContent: some View {
        VStack(alignment: .leading, spacing: 3) {
            titleLine
            metaLine
            snippetLine
            vaultNote
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .opacity(hit.isVaultOnly ? 0.72 : 1.0)
        .contentShape(Rectangle())
        .holdsPlaceInPinch()
    }

    @ViewBuilder
    var body: some View {
        if hit.isVaultOnly {
            rowContent
        } else {
            Button(action: onOpen) {
                rowContent
            }
            .buttonStyle(.plain)
        }
    }
}

struct AGYModelChoice: Identifiable {
    let id: String          // Base name in Antigravity or model slug in Claude Code
    let shortName: String   // "Neon", "Helium", "Carbon", "Fable", "Opus 1M", "Sonnet", "Haiku"
    let tag: String         // Short tier badge label
    let subtitle: String    // Verified real description
    let icon: String
    let accent: Color
    let efforts: [String]   // Exact API effort names sent to Antigravity / Claude Code
}

func shortEffortLabel(_ effort: String) -> String {
    switch effort.lowercased() {
    case "low": return "Low"
    case "medium": return "Med"
    case "high": return "High"
    case "xhigh", "extra high", "extra": return "XHigh"
    case "max": return "Max"
    default: return effort
    }
}

private let curatedAGYModels: [AGYModelChoice] = [
    AGYModelChoice(
        id: "Gemini Neon",
        shortName: "Neon",
        tag: "Balanced",
        subtitle: "Best for coding, debugging, and agents",
        icon: "sparkles",
        accent: Color(red: 0.28, green: 0.72, blue: 1.0),
        efforts: ["Low", "Medium", "High", "XHigh"]
    ),
    AGYModelChoice(
        id: "Gemini Helium",
        shortName: "Helium",
        tag: "Fast",
        subtitle: "Quick edits, everyday tasks, and quota savings",
        icon: "bolt.fill",
        accent: Color(red: 0.24, green: 0.84, blue: 0.60),
        efforts: ["Low", "Medium", "High", "XHigh"]
    ),
    AGYModelChoice(
        id: "Gemini Carbon",
        shortName: "Carbon",
        tag: "Flagship",
        subtitle: "Deep analysis, architecture, and long tasks",
        icon: "flame.fill",
        accent: Color(red: 0.72, green: 0.48, blue: 1.0),
        efforts: ["Low", "Medium", "High"]
    )
]

private let curatedClaudeModels: [AGYModelChoice] = [
    AGYModelChoice(
        id: "claude-fable-5-1[1m]",
        shortName: "Fable",
        tag: "1M · Latest",
        subtitle: "Deepest reasoning, architecture, and 1M context",
        icon: "sparkles",
        accent: claudeBrandAccent,
        efforts: ["Low", "Medium", "High", "XHigh", "Max"]
    ),
    AGYModelChoice(
        id: "opus[1m]",
        shortName: "Opus 1M",
        tag: "Default",
        subtitle: "Opus 5 with 1M context for complex everyday coding",
        icon: "flame.fill",
        accent: Color(red: 0.96, green: 0.46, blue: 0.36),
        efforts: ["Low", "Medium", "High", "XHigh", "Max"]
    ),
    AGYModelChoice(
        id: "sonnet",
        shortName: "Sonnet",
        tag: "Balanced",
        subtitle: "Fast everyday coding and multi-file edits",
        icon: "bolt.fill",
        accent: Color(red: 0.36, green: 0.76, blue: 0.98),
        efforts: ["Low", "Medium", "High", "XHigh", "Max"]
    ),
    AGYModelChoice(
        id: "haiku",
        shortName: "Haiku",
        tag: "Instant",
        subtitle: "Ultra-fast lookups, quick edits, and low quota burn",
        icon: "hare.fill",
        accent: Color(red: 0.28, green: 0.84, blue: 0.62),
        efforts: []
    )
]

extension AGYModelChoice {
    static func catalog(for engine: AgentEngine) -> [AGYModelChoice] {
        engine == .claudeCode ? curatedClaudeModels : curatedAGYModels
    }

    /// The name the server expects for this model at the given effort.
    func selection(effort: String, engine: AgentEngine) -> String {
        "\(id) \(engine == .claudeCode ? effort.lowercased() : effort)"
    }

    /// Finds the catalog entry and the effort in a model name reported by the server or picked here.
    static func parse(_ raw: String, engine: AgentEngine) -> (model: AGYModelChoice?, effort: String) {
        let lower = raw.lowercased()
        let matchedModel = catalog(for: engine).first(where: { choice in
            if lower.contains(choice.shortName.lowercased()) || lower.contains(choice.id.lowercased()) {
                return true
            }
            if engine == .claudeCode && choice.id == "opus[1m]" && (lower.contains("opus") || lower.hasPrefix("default")) {
                return true
            }
            return false
        })
        let matchedEffort: String = {
            if lower.contains("max") { return "Max" }
            if lower.contains("xhigh") || lower.contains("extra high") || lower.hasSuffix(" extra") || lower.contains("(extra)") { return "XHigh" }
            if lower.contains("high") { return "High" }
            if lower.contains("medium") { return "Medium" }
            if lower.contains("low") { return "Low" }
            return ""
        }()
        return (matchedModel, matchedEffort)
    }

    /// Short label for a model pill, such as "Opus 1M · High".
    static func displayName(for raw: String, engine: AgentEngine) -> String {
        let parsed = parse(raw, engine: engine)
        if let model = parsed.model {
            return parsed.effort.isEmpty ? model.shortName : "\(model.shortName) · \(shortEffortLabel(parsed.effort))"
        }
        if raw.isEmpty {
            return engine == .claudeCode ? "Claude Default" : "Model"
        }
        return raw
    }
}

private let claudePermissionChoices: [(id: String, label: String)] = [
    ("auto", "Auto"),
    ("bypassPermissions", "Full"),
    ("acceptEdits", "Edits"),
    ("plan", "Plan"),
    ("manual", "Ask")
]

private func normalizedClaudePermissionId(_ raw: String) -> String {
    let clean = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    if clean.isEmpty || clean == "auto" { return "auto" }
    if clean == "default" || clean == "ask" { return "manual" }
    return clean
}

private struct ModelPickerPill: View {
    var engine: AgentEngine = .antigravity
    /// When set, the pick stays with this one chat and the default model on the Mac is not touched.
    var chatModel: Binding<String>? = nil
    @ObservedObject var client = iOSBridgeClient.shared
    var onError: ((String) -> Void)? = nil
    @State private var showSheet = false

    private var activeRawModel: String {
        activeModelName(chatModel: chatModel, engine: engine, client: client)
    }

    private var parsedCurrent: (model: AGYModelChoice?, effort: String) {
        AGYModelChoice.parse(activeRawModel, engine: engine)
    }

    private var pillLabel: String {
        AGYModelChoice.displayName(for: activeRawModel, engine: engine)
    }

    private var pillAccent: Color {
        parsedCurrent.model?.accent ?? (engine == .claudeCode ? claudeBrandAccent : AGYTheme.accent)
    }

    private var pillIcon: String {
        parsedCurrent.model?.icon ?? "sparkles"
    }

    var body: some View {
        Button {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            showSheet = true
        } label: {
            HStack(spacing: 5) {
                if client.isSwitchingModel {
                    ProgressView()
                        .controlSize(.mini)
                        .tint(pillAccent)
                } else {
                    Image(systemName: pillIcon)
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(pillAccent)
                }
                Text(pillLabel)
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(AGYTheme.textPrimary)
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.system(size: 8.5, weight: .semibold))
                    .foregroundStyle(AGYTheme.textSecondary)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5.5)
            .background(AGYTheme.surfaceElevated)
            .overlay(Capsule().stroke(pillAccent.opacity(0.32), lineWidth: 1))
            .clipShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(client.isSwitchingModel)
        .sheet(isPresented: $showSheet) {
            AGYModelEffortSheet(engine: engine, chatModel: chatModel, onError: onError)
        }
        .onAppear {
            if activeRawModel.isEmpty && client.isConnected {
                Task { await client.fetchModels(forceRefresh: false) }
            }
        }
    }
}

@MainActor
private func activeModelName(chatModel: Binding<String>?, engine: AgentEngine, client: iOSBridgeClient) -> String {
    if let picked = chatModel?.wrappedValue, !picked.isEmpty { return picked }
    return client.currentModel(for: engine).trimmingCharacters(in: .whitespacesAndNewlines)
}

private struct AGYModelEffortSheet: View {
    var engine: AgentEngine = .antigravity
    var chatModel: Binding<String>? = nil
    @ObservedObject var client = iOSBridgeClient.shared
    @Environment(\.dismiss) private var dismiss
    var onError: ((String) -> Void)? = nil

    private var catalog: [AGYModelChoice] {
        engine == .claudeCode ? curatedClaudeModels : curatedAGYModels
    }

    private var activeRawLower: String {
        activeModelName(chatModel: chatModel, engine: engine, client: client).lowercased()
    }

    private func pick(_ target: String) {
        dismiss()
        if let chatModel {
            chatModel.wrappedValue = target
            return
        }
        Task {
            let res = await client.selectModel(target, engine: engine)
            if !res.ok, let err = res.error {
                onError?(err)
            }
        }
    }

    private func isModelActive(_ model: AGYModelChoice) -> Bool {
        let lower = activeRawLower
        if lower.contains(model.shortName.lowercased()) || lower.contains(model.id.lowercased()) {
            return true
        }
        if engine == .claudeCode && model.id == "opus[1m]" && (lower.contains("opus") || lower.hasPrefix("default")) {
            return true
        }
        return false
    }

    private func isActive(model: AGYModelChoice, effort: String) -> Bool {
        guard isModelActive(model) else { return false }
        let lower = activeRawLower
        let effLower = effort.lowercased()
        if effLower == "max" {
            return lower.contains("max")
        }
        if effLower == "xhigh" {
            return lower.contains("xhigh") || lower.contains("extra high") || lower.hasSuffix(" extra") || lower.contains("(extra)")
        }
        if effLower == "high" {
            return lower.contains("high") && !lower.contains("xhigh") && !lower.contains("extra high")
        }
        return lower.contains(effLower)
    }

    var body: some View {
        ZStack {
            AGYTheme.bg.ignoresSafeArea()

            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .center) {
                    Text(engine == .claudeCode ? "Claude Code Model & Effort" : "Model & Effort")
                        .font(.system(size: 14.5, weight: .semibold))
                        .foregroundStyle(AGYTheme.textPrimary)
                    Spacer()
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 18))
                            .foregroundStyle(AGYTheme.textMuted)
                    }
                    .buttonStyle(.plain)
                }
                .padding(.bottom, 2)

                if engine == .claudeCode {
                    HStack(spacing: 6) {
                        Text("Permissions")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(AGYTheme.textSecondary)
                        Spacer(minLength: 4)
                        HStack(spacing: 3) {
                            let activePermId = normalizedClaudePermissionId(client.claudePermissionMode)
                            ForEach(claudePermissionChoices, id: \.id) { perm in
                                let isPermSelected = (activePermId == perm.id)
                                Button {
                                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                    Task {
                                        let res = await client.selectClaudePermissionMode(perm.id)
                                        if !res.ok, let err = res.error {
                                            onError?(err)
                                        }
                                    }
                                } label: {
                                    Text(perm.label)
                                        .font(.system(size: 10.5, weight: isPermSelected ? .bold : .medium))
                                        .padding(.horizontal, 8.5)
                                        .padding(.vertical, 4.5)
                                        .background(
                                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                                .fill(isPermSelected ? claudeBrandAccent : Color.clear)
                                        )
                                        .foregroundStyle(isPermSelected ? Color.black : AGYTheme.textSecondary)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(2)
                        .background(AGYTheme.surface)
                        .overlay(RoundedRectangle(cornerRadius: 8).stroke(AGYTheme.border, lineWidth: 0.8))
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                    }
                    .padding(.bottom, 2)
                }

                ForEach(catalog) { model in
                    let activeCard = isModelActive(model)
                    VStack(alignment: .leading, spacing: 7) {
                        Button {
                            guard model.efforts.isEmpty else { return }
                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                            pick(model.id)
                        } label: {
                            HStack(spacing: 8) {
                                ZStack {
                                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                                        .fill(model.accent.opacity(activeCard ? 0.24 : 0.14))
                                        .frame(width: 24, height: 24)
                                    Image(systemName: model.icon)
                                        .font(.system(size: 11.5, weight: .semibold))
                                        .foregroundStyle(model.accent)
                                }

                                VStack(alignment: .leading, spacing: 1) {
                                    HStack(spacing: 5) {
                                        Text(model.shortName)
                                            .font(.system(size: 13.5, weight: .semibold))
                                            .foregroundStyle(AGYTheme.textPrimary)
                                        Text(model.tag)
                                            .font(.system(size: 9.5, weight: .semibold))
                                            .foregroundStyle(model.accent)
                                            .padding(.horizontal, 5.5)
                                            .padding(.vertical, 1.5)
                                            .background(model.accent.opacity(0.14))
                                            .clipShape(Capsule())
                                    }
                                    Text(model.subtitle)
                                        .font(.system(size: 10.5))
                                        .foregroundStyle(AGYTheme.textSecondary)
                                        .lineLimit(1)
                                }

                                Spacer(minLength: 4)

                                if activeCard {
                                    Image(systemName: "checkmark.circle.fill")
                                        .font(.system(size: 14, weight: .semibold))
                                        .foregroundStyle(model.accent)
                                }
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)

                        if !model.efforts.isEmpty {
                            // Compact segmented thinking-depth track
                            HStack(spacing: 3) {
                                ForEach(model.efforts, id: \.self) { effort in
                                    let selected = isActive(model: model, effort: effort)
                                    Button {
                                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                        pick(model.selection(effort: effort, engine: engine))
                                    } label: {
                                        Text(shortEffortLabel(effort))
                                            .font(.system(size: 11, weight: selected ? .bold : .medium))
                                            .lineLimit(1)
                                            .frame(maxWidth: .infinity)
                                            .padding(.vertical, 5.5)
                                            .background(
                                                RoundedRectangle(cornerRadius: 6.5, style: .continuous)
                                                    .fill(selected ? model.accent : Color.clear)
                                            )
                                            .foregroundStyle(selected ? Color.black : AGYTheme.textPrimary.opacity(0.85))
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                            .padding(2.5)
                            .background(AGYTheme.bg.opacity(0.85))
                            .overlay(
                                RoundedRectangle(cornerRadius: 8.5, style: .continuous)
                                    .stroke(AGYTheme.border, lineWidth: 0.8)
                            )
                            .clipShape(RoundedRectangle(cornerRadius: 8.5, style: .continuous))
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8.5)
                    .background(
                        ZStack {
                            AGYTheme.surface
                            if activeCard {
                                LinearGradient(
                                    colors: [model.accent.opacity(0.10), Color.clear],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                )
                            }
                        }
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .stroke(activeCard ? model.accent.opacity(0.55) : AGYTheme.border, lineWidth: activeCard ? 1.1 : 0.8)
                    )
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, 12)
            .padding(.bottom, 10)
        }
        .presentationDetents([.height(engine == .claudeCode ? 452 : 292)])
        .presentationDragIndicator(.visible)
    }
}

// MARK: - Apple-Style Draggable Multi-Tab Switcher (Tap + Press & Slide)

private struct DraggableBrowseTabSwitcher: View {
    @Binding var selectedTab: iOSContentView.BrowseTab
    let activeCount: Int
    var waitingCount: Int = 0
    var completedCount: Int = 0
    var onTouchEnd: ((_ didChange: Bool) -> Void)? = nil

    @State private var isTouching = false
    @State private var startedOnSelected = false
    @State private var initialPillX: CGFloat = 0
    @State private var dragOffset: CGFloat? = nil
    @State private var hoveredTab: iOSContentView.BrowseTab? = nil
    @Environment(\.tabletListWidth) private var listWidth

    private let spacing: CGFloat = 4
    private let selectionFeedback = UISelectionFeedbackGenerator()
    private let impactFeedback = UIImpactFeedbackGenerator(style: .light)

    private var tabs: [iOSContentView.BrowseTab] {
        iOSContentView.BrowseTab.allCases
    }

    private var isCompact: Bool { TabletSplitWidth.isCompactList(width: listWidth) }

    private var activeVisualTab: iOSContentView.BrowseTab {
        hoveredTab ?? selectedTab
    }

    private func index(of tab: iOSContentView.BrowseTab) -> Int {
        tabs.firstIndex(of: tab) ?? 0
    }

    private func tab(forCenterX x: CGFloat, segmentWidth: CGFloat) -> iOSContentView.BrowseTab {
        let step = max(1, segmentWidth + spacing)
        let idx = min(max(Int((x / step).rounded(.down)), 0), tabs.count - 1)
        return tabs[idx]
    }

    var body: some View {
        GeometryReader { geo in
            let totalWidth = geo.size.width
            let count = max(1, tabs.count)
            let segmentWidth = max(0, (totalWidth - spacing * CGFloat(count - 1)) / CGFloat(count))
            let step = segmentWidth + spacing
            let maxOffset = step * CGFloat(count - 1)
            let restingX: CGFloat = step * CGFloat(index(of: selectedTab))
            let pillX = dragOffset ?? restingX

            ZStack(alignment: .leading) {
                // Sliding pill thumb
                RoundedRectangle(cornerRadius: 8)
                    .fill(AGYTheme.surfaceElevated)
                    .overlay(
                        RoundedRectangle(cornerRadius: 8)
                            .stroke(
                                Color.white.opacity(isTouching && startedOnSelected ? 0.14 : 0.05),
                                lineWidth: 0.75
                            )
                    )
                    .shadow(
                        color: Color.black.opacity(isTouching && startedOnSelected ? 0.32 : 0.14),
                        radius: isTouching && startedOnSelected ? 4 : 2,
                        y: 1
                    )
                    .frame(width: segmentWidth, height: geo.size.height)
                    .scaleEffect(isTouching && startedOnSelected ? 0.975 : 1.0)
                    .offset(x: pillX)
                    .animation(.spring(response: 0.22, dampingFraction: 0.78), value: isTouching)

                // Tab labels
                HStack(spacing: spacing) {
                    ForEach(tabs) { tab in
                        let isHighlighted = (activeVisualTab == tab)
                        HStack(spacing: 3.5) {
                            Text(tab.rawValue)
                                .font(.system(size: 12.5, weight: isHighlighted ? .semibold : .medium))
                                .lineLimit(1)
                                .minimumScaleFactor(isCompact ? 0.7 : 0.82)
                            if tab == .active {
                                if activeCount > 0 {
                                    let activeTint: Color = waitingCount > 0 ? .orange : AGYTheme.accent
                                    Text("\(activeCount)")
                                        .keepsWidth()
                                        .font(.system(size: 10, weight: .bold))
                                        .padding(.horizontal, 4.5)
                                        .padding(.vertical, 1)
                                        .background(isHighlighted ? activeTint.opacity(0.25) : activeTint.opacity(0.16))
                                        .foregroundStyle(activeTint)
                                        .clipShape(Capsule())
                                }
                                // A narrow tab has room for one number.
                                if completedCount > 0 && !(isCompact && activeCount > 0) {
                                    Text("\(completedCount)")
                                        .keepsWidth()
                                        .font(.system(size: 10, weight: .bold))
                                        .padding(.horizontal, 4.5)
                                        .padding(.vertical, 1)
                                        .background(isHighlighted ? Color.green.opacity(0.24) : Color.green.opacity(0.16))
                                        .foregroundStyle(Color.green)
                                        .clipShape(Capsule())
                                }
                            }
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .foregroundStyle(isHighlighted ? AGYTheme.textPrimary : AGYTheme.textSecondary)
                        .contentShape(Rectangle())
                    }
                }
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0, coordinateSpace: .local)
                    .onChanged { value in
                        guard totalWidth > 0 else { return }

                        if !isTouching {
                            isTouching = true
                            selectionFeedback.prepare()
                            impactFeedback.prepare()
                            let touchedTab = tab(forCenterX: value.startLocation.x, segmentWidth: segmentWidth)
                            startedOnSelected = (touchedTab == selectedTab)
                            initialPillX = step * CGFloat(index(of: selectedTab))
                            hoveredTab = selectedTab
                        }

                        if startedOnSelected {
                            let rawX = initialPillX + value.translation.width
                            let clampedX = min(max(rawX, 0), maxOffset)
                            dragOffset = clampedX

                            let currentHover = tab(forCenterX: clampedX + segmentWidth / 2, segmentWidth: segmentWidth)
                            if currentHover != hoveredTab {
                                hoveredTab = currentHover
                                selectionFeedback.selectionChanged()
                            }
                        } else if abs(value.translation.width) > 6 {
                            // User pressed on unselected tab and started scrubbing across
                            let rawX = value.location.x - segmentWidth / 2
                            let clampedX = min(max(rawX, 0), maxOffset)
                            withAnimation(.interactiveSpring(response: 0.16, dampingFraction: 0.86)) {
                                dragOffset = clampedX
                            }

                            let currentHover = tab(forCenterX: value.location.x, segmentWidth: segmentWidth)
                            if currentHover != hoveredTab {
                                hoveredTab = currentHover
                                selectionFeedback.selectionChanged()
                            }
                        }
                    }
                    .onEnded { value in
                        let targetTab: iOSContentView.BrowseTab
                        if startedOnSelected {
                            if abs(value.translation.width) < 6 {
                                targetTab = selectedTab
                            } else {
                                let predictedX = min(max(initialPillX + value.predictedEndTranslation.width, 0), maxOffset)
                                let finalX = min(max(initialPillX + value.translation.width, 0), maxOffset)
                                let flickDelta = abs(value.predictedEndTranslation.width - value.translation.width)
                                let chosenX = flickDelta > 40 ? predictedX : finalX
                                targetTab = tab(forCenterX: chosenX + segmentWidth / 2, segmentWidth: segmentWidth)
                            }
                        } else {
                            // Tap or scrub starting from the unselected tab
                            targetTab = tab(forCenterX: value.location.x, segmentWidth: segmentWidth)
                        }

                        let didChange = (targetTab != selectedTab)
                        let alreadyGaveSelectionHaptic = (hoveredTab == targetTab && hoveredTab != selectedTab)

                        withAnimation(.spring(response: 0.28, dampingFraction: 0.82)) {
                            selectedTab = targetTab
                            dragOffset = nil
                            isTouching = false
                            hoveredTab = nil
                            startedOnSelected = false
                        }

                        if didChange && !alreadyGaveSelectionHaptic {
                            impactFeedback.impactOccurred()
                        }
                        onTouchEnd?(didChange)
                    }
            )
        }
        .frame(height: 30)
        .padding(3)
        .background(AGYTheme.surface)
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(AGYTheme.border, lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }
}

// MARK: - 24/7 Cloud Fallback Banner (Clear Notice of Unavailable Mac-Only Tools Until Mac Wakes)

struct CloudFallbackBannerView: View {
    @ObservedObject var client = iOSBridgeClient.shared
    @AppStorage("isCloudFallbackBannerExpandedV1") private var isExpanded: Bool = false
    @State private var probeFeedback: String?

    var body: some View {
        let isPinnedToCloud = (client.cloudFallbackMode == .preferCloud)
        let customTools = client.serverUnavailableMacTools
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 8) {
                Image(systemName: "icloud.bolt.fill")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(AGYTheme.accent)
                    .frame(width: 26, height: 26)
                    .background(AGYTheme.accent.opacity(0.16))
                    .clipShape(RoundedRectangle(cornerRadius: 7))

                VStack(alignment: .leading, spacing: 1.5) {
                    Text(isPinnedToCloud ? "Cloud Runtime Active (Pinned)" : "Cloud Fallback Active (Mac Offline)")
                        .font(.system(size: 12.5, weight: .bold))
                        .foregroundStyle(AGYTheme.textPrimary)
                        .lineLimit(1)

                    Text("Paused until Mac wakes: \(client.activeUnavailableMacToolsSummary)")
                        .font(.system(size: 11))
                        .foregroundStyle(AGYTheme.textSecondary)
                        .lineLimit(isExpanded ? 3 : 2)
                }

                Spacer(minLength: 4)

                Button {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    Task {
                        let switched = await client.checkMacAndSwitchBackIfOnline()
                        if !switched {
                            probeFeedback = "Mac still asleep"
                            try? await Task.sleep(nanoseconds: 2_200_000_000)
                            if probeFeedback == "Mac still asleep" {
                                probeFeedback = nil
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        if client.isCheckingMacWake {
                            ProgressView()
                                .controlSize(.mini)
                                .tint(AGYTheme.accent)
                        }
                        Text(probeFeedback ?? (isPinnedToCloud ? "Auto Mode" : "Check Mac"))
                            .keepsWidth()
                            .font(.system(size: 10.5, weight: .semibold))
                    }
                    .padding(.horizontal, 9)
                    .padding(.vertical, 5)
                    .background(AGYTheme.accent.opacity(0.18))
                    .foregroundStyle(AGYTheme.accent)
                    .clipShape(Capsule())
                }
                .buttonStyle(.plain)
                .disabled(client.isCheckingMacWake)

                Button {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    withAnimation(.easeInOut(duration: 0.16)) {
                        isExpanded.toggle()
                    }
                } label: {
                    Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(AGYTheme.textSecondary)
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(isExpanded ? "Hide Mac-only tool details" : "Show Mac-only tool details")
            }

            if isExpanded {
                Divider()
                    .overlay(AGYTheme.border)

                VStack(alignment: .leading, spacing: 6) {
                    Text("UNAVAILABLE UNTIL MAC WAKES")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(Color.orange.opacity(0.92))

                    if customTools.isEmpty {
                        ForEach(MacOnlyToolsCatalog.defaultCapabilities) { cap in
                            HStack(alignment: .top, spacing: 7) {
                                Image(systemName: cap.icon)
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(Color.orange.opacity(0.9))
                                    .frame(width: 15, alignment: .center)
                                    .padding(.top, 1)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(cap.title)
                                        .font(.system(size: 11.5, weight: .semibold))
                                        .foregroundStyle(AGYTheme.textPrimary)
                                    Text(cap.detail)
                                        .font(.system(size: 10.5))
                                        .foregroundStyle(AGYTheme.textSecondary)
                                }
                            }
                        }
                    } else {
                        ForEach(customTools, id: \.self) { line in
                            HStack(alignment: .top, spacing: 6) {
                                Image(systemName: "pause.circle.fill")
                                    .font(.system(size: 11))
                                    .foregroundStyle(Color.orange.opacity(0.9))
                                Text(line)
                                    .font(.system(size: 11))
                                    .foregroundStyle(AGYTheme.textSecondary)
                            }
                        }
                    }

                    HStack(alignment: .top, spacing: 6) {
                        Image(systemName: "checkmark.seal.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(Color.green.opacity(0.9))
                            .padding(.top, 1)
                        Text("Ready 24/7 in Cloud: \(MacOnlyToolsCatalog.cloudReadySummary)")
                            .font(.system(size: 10.5))
                            .foregroundStyle(AGYTheme.textSecondary)
                    }
                    .padding(.top, 2)

                    if !isPinnedToCloud {
                        Text("New chats and messages run in 24/7 Cloud now and hand back to your MacBook automatically on wake.")
                            .font(.system(size: 10))
                            .foregroundStyle(AGYTheme.textMuted)
                    }
                }
            }
        }
        .padding(11)
        .background(AGYTheme.accent.opacity(0.08))
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .stroke(AGYTheme.accent.opacity(0.36), lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 12))
    }
}

// MARK: - Main Screen (Flat Matte-Dark Antigravity Projects + Active + Analytics + Bottom Global Bar)

struct iOSContentView: View {
    enum iOSNavRoute: Hashable {
        case chat(String)
        case archived
    }

    enum BrowseTab: String, CaseIterable, Identifiable {
        case active = "Active"
        case projects = "Projects"
        case analytics = "Analytics"
        var id: String { rawValue }
    }

    enum ActiveLabelFilter: Equatable {
        case all
        case anyLabel
        case color(ChatColorTag)

        var sectionKey: String {
            switch self {
            case .all: return "all"
            case .anyLabel: return "any"
            case .color(let tag): return tag.rawValue
            }
        }
    }

    @ObservedObject var client = iOSBridgeClient.shared

    private struct NewChatSheetRequest: Identifiable {
        let id = UUID()
        let projectId: String
        let prompt: String
        var launchPreset: ProjectLaunchPreset? = nil
    }

    /// Equatable, section-namespaced row wrapper so `LazyVStack` never aliases cells across
    /// `Live`, `Completed`, `Labeled`, `Recent`, `Pinned`, and `Project` sections when a chat changes phase/color/done.
    fileprivate struct SectionedChatRowItem: Identifiable, Equatable {
        let id: String
        let index: Int
        let chat: WatchChatItem

        init(section: String, index: Int = 0, chat: WatchChatItem, extraKey: String = "") {
            self.id = "\(section):\(chat.resolvedEngine.rawValue):\(chat.id):\(chat.phase):\(chat.colorTag ?? ""):\(chat.done ? 1 : 0):\(chat.hasError ? 1 : 0):\(extraKey)"
            self.index = index
            self.chat = chat
        }
    }

    private struct UndoDoneNotice: Equatable {
        let chatId: String
        let title: String
    }

    @AppStorage("selectedBrowseTabV1") private var selectedTab: BrowseTab = .active
    @State private var searchText = ""
    @State private var showSearch = false
    @FocusState private var isSearchFocused: Bool
    @State private var navPath: [iOSNavRoute] = []
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @AppStorage("isTabletSidebarHiddenV1") private var isTabletSidebarHidden = false
    @Environment(\.openWindow) private var openWindow
    @Environment(\.supportsMultipleWindows) private var supportsMultipleWindows
    @State private var isProjectLauncherOpen = false
    @State private var deepLinkVerifyTask: Task<Void, Never>?
    @State private var showLivePreviewsHub = false
    @State private var showSettings = false
    @State private var showQRScanner = false
    @State private var showPairingSheet = false
    @State private var newChatRequest: NewChatSheetRequest? = nil
    @AppStorage("isPinnedSectionExpanded") private var isPinnedSectionExpanded: Bool = true
    @AppStorage("isAutomationsSectionExpanded") private var isAutomationsSectionExpanded: Bool = false
    @AppStorage("expandedProjectIdsV1") private var expandedProjectsStorage: String = ""
    @State private var expandedProjects: Set<String> = []
    @State private var didRestoreExpandedProjects = false
    @State private var fullyExpandedProjects: Set<String> = []
    @State private var activeLabelFilter: ActiveLabelFilter = .all
    @State private var activeEngineFilter: AgentEngine? = nil
    @State private var undoDoneNotice: UndoDoneNotice? = nil
    @State private var recentSearchDebounceTask: Task<Void, Never>?

    private var activePushedChatId: String? {
        for route in navPath.reversed() {
            if case .chat(let cid) = route {
                return cid
            }
        }
        return nil
    }

    /// Chat list and open chat side by side. iPad only: a large iPhone never gets here because it
    /// stays portrait, and a narrow iPad window falls back to the phone navigation.
    private var usesSplitLayout: Bool {
        UIDevice.current.userInterfaceIdiom == .pad && horizontalSizeClass == .regular
    }

    private func isOpenInSplitLayout(_ chat: WatchChatItem) -> Bool {
        usesSplitLayout && activePushedChatId == chat.id
    }

    /// Replacing the open chat next to a visible list is a selection, not a push, so it must not slide.
    private func setNavPath(_ path: [iOSNavRoute]) {
        guard navPath != path else { return }
        guard usesSplitLayout else {
            navPath = path
            return
        }
        var tx = Transaction()
        tx.disablesAnimations = true
        withTransaction(tx) {
            navPath = path
        }
    }

    private func restoreExpandedProjectsIfNeeded() {
        guard !didRestoreExpandedProjects else { return }
        didRestoreExpandedProjects = true
        let parsed = expandedProjectsStorage
            .split(separator: "\n")
            .map(String.init)
            .filter { !$0.isEmpty }
        expandedProjects = Set(parsed)
    }

    private func persistExpandedProjects() {
        expandedProjectsStorage = expandedProjects.sorted().joined(separator: "\n")
    }

    private func closeSearch() {
        isSearchFocused = false
        dismissKeyboard()
        withAnimation(.easeOut(duration: 0.15)) {
            showSearch = false
            searchText = ""
        }
    }

    private func openChat(_ chat: WatchChatItem) {
        isSearchFocused = false
        dismissKeyboard()
        client.markCompletedAsSeenLocally(chatId: chat.id)
        setNavPath([.chat(chat.id)])
    }

    /// The chat moves out of this window, so two editors never write the same draft.
    private func openChatInNewWindow(_ chat: WatchChatItem) {
        if activePushedChatId == chat.id { setNavPath([]) }
        client.markCompletedAsSeenLocally(chatId: chat.id)
        openWindow(id: TabletChatWindow.sceneId, value: chat.id)
    }

    private func markChatDoneWithUndo(_ chat: WatchChatItem, done: Bool) {
        if done {
            let notice = UndoDoneNotice(chatId: chat.id, title: chat.title)
            withAnimation(.spring(response: 0.24, dampingFraction: 0.86)) {
                undoDoneNotice = notice
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 3.8) {
                if undoDoneNotice == notice {
                    withAnimation(.easeOut(duration: 0.18)) {
                        undoDoneNotice = nil
                    }
                }
            }
        } else if undoDoneNotice?.chatId == chat.id {
            undoDoneNotice = nil
        }
        Task { _ = await client.setChatDone(chatId: chat.id, done: done) }
    }

    private func labeledPriorityRank(_ chat: WatchChatItem) -> Int {
        if chat.hasError || chat.isWaiting { return 0 }
        if chat.isCompleted { return 1 }
        if chat.isWorking { return 2 }
        return 3
    }

    private var allLabeledChats: [WatchChatItem] {
        var byId: [String: WatchChatItem] = [:]
        // Order of first sighting across the source lists. The server already hands Active over
        // in a frozen row order, so reusing it keeps same-status rows from trading places while
        // a running chat keeps bumping its lastModifiedAt.
        var firstSeenOrder: [String: Int] = [:]

        func consider(_ raw: WatchChatItem) {
            guard !raw.id.isEmpty else { return }
            let resolved = client.chat(byId: raw.id) ?? raw
            guard resolved.resolvedColorTag != nil else { return }
            if firstSeenOrder[resolved.id] == nil {
                firstSeenOrder[resolved.id] = firstSeenOrder.count
            }
            if let existing = byId[resolved.id] {
                if ( existing.isLiveActive || existing.isCompleted ) && !( resolved.isLiveActive || resolved.isCompleted ) {
                    return
                }
                if ( resolved.isLiveActive || resolved.isCompleted ) && !( existing.isLiveActive || existing.isCompleted ) {
                    byId[resolved.id] = resolved
                    return
                }
                if resolved.lastModifiedAt >= existing.lastModifiedAt {
                    byId[resolved.id] = resolved
                }
            } else {
                byId[resolved.id] = resolved
            }
        }

        for item in client.activeChats { consider(item) }
        for item in client.labeledChats { consider(item) }
        for item in client.recentChats { consider(item) }
        for item in client.searchedRecentChats { consider(item) }
        for item in client.pinnedChats { consider(item) }
        for item in client.todayChats { consider(item) }
        for group in client.projects {
            for item in group.chats { consider(item) }
        }

        let trimmedSearch = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        return byId.values
            .filter { item in
                guard matchesEngineFilter(item) else { return false }
                guard !trimmedSearch.isEmpty else { return true }
                if item.title.localizedCaseInsensitiveContains(trimmedSearch)
                    || item.projectName.localizedCaseInsensitiveContains(trimmedSearch)
                    || (item.displaySummary?.localizedCaseInsensitiveContains(trimmedSearch) ?? false)
                    || (item.displayActionNeeded?.localizedCaseInsensitiveContains(trimmedSearch) ?? false) {
                    return true
                }
                if let tag = item.resolvedColorTag,
                   tag.label.localizedCaseInsensitiveContains(trimmedSearch) {
                    return true
                }
                return false
            }
            .sorted { lhs, rhs in
                let lRank = labeledPriorityRank(lhs)
                let rRank = labeledPriorityRank(rhs)
                if lRank != rRank { return lRank < rRank }
                let lOrder = firstSeenOrder[lhs.id] ?? Int.max
                let rOrder = firstSeenOrder[rhs.id] ?? Int.max
                if lOrder != rOrder { return lOrder < rOrder }
                return lhs.id < rhs.id
            }
    }

    private var filteredLabeledChats: [WatchChatItem] {
        switch activeLabelFilter {
        case .all, .anyLabel:
            return allLabeledChats
        case .color(let tag):
            return allLabeledChats.filter { $0.resolvedColorTag == tag }
        }
    }

    private func matchesEngineFilter(_ item: WatchChatItem) -> Bool {
        guard let filter = activeEngineFilter else { return true }
        return item.resolvedEngine == filter
    }

    private func handoffFromRow(_ chat: WatchChatItem) {
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        Task {
            let res = await client.handoffChat(
                chatId: chat.id,
                projectId: chat.projectId,
                targetEngine: chat.resolvedEngine.opposite
            )
            if res.ok, let newCid = res.newChatId, !newCid.isEmpty {
                client.routeToChat(chatId: newCid)
            }
        }
    }

    private func chatMatchesQuery(_ item: WatchChatItem, _ query: String) -> Bool {
        item.title.localizedCaseInsensitiveContains(query)
            || item.projectName.localizedCaseInsensitiveContains(query)
            || (item.displaySummary?.localizedCaseInsensitiveContains(query) ?? false)
            || (item.displayActionNeeded?.localizedCaseInsensitiveContains(query) ?? false)
    }

    // MARK: - All History (server-side full-text search)

    private var trimmedSearchText: String {
        searchText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Chat ids the instant local filter already shows on the current tab, so the
    /// "All history" section never repeats a row that is visible right above it.
    private var locallyMatchedChatIds: Set<String> {
        var ids = Set<String>()
        if selectedTab == .projects {
            for chat in filteredPinnedChats { ids.insert(chat.id) }
            for project in filteredProjects {
                for chat in project.chats { ids.insert(chat.id) }
            }
            return ids
        }
        if activeLabelFilter != .all {
            for chat in filteredLabeledChats { ids.insert(chat.id) }
            return ids
        }
        for chat in filteredActiveChats { ids.insert(chat.id) }
        for chat in filteredRecentChats { ids.insert(chat.id) }
        return ids
    }

    /// The chats of the current tab from top to bottom, each one once.
    private var chatsInListOrder: [WatchChatItem] {
        let listed: [WatchChatItem]
        if selectedTab == .projects {
            // Folded sections are not on screen, a search unfolds everything.
            let isSearching = !searchText.isEmpty
            let pinned = isPinnedSectionExpanded || isSearching ? filteredPinnedChats : []
            let automations = isAutomationsSectionExpanded || isSearching ? filteredAutomationProjects : []
            listed = pinned + (filteredRegularProjects + automations)
                .filter { isSearching || expandedProjects.contains($0.id) }
                .flatMap(\.chats)
        } else if activeLabelFilter != .all {
            listed = filteredLabeledChats
        } else {
            listed = filteredLiveChats + filteredCompletedChats + filteredRecentChats
        }
        var seen = Set<String>()
        return listed.filter { seen.insert($0.id).inserted }
    }

    private func stepChat(by offset: Int) {
        let chats = chatsInListOrder
        guard !chats.isEmpty else { return }
        guard let current = chats.firstIndex(where: { $0.id == activePushedChatId }) else {
            openChat(offset > 0 ? chats[0] : chats[chats.count - 1])
            return
        }
        let next = current + offset
        if chats.indices.contains(next) { openChat(chats[next]) }
    }

    private var allHistoryResults: [ChatSearchHit] {
        guard !client.chatSearchResults.isEmpty else { return [] }
        let alreadyShown = locallyMatchedChatIds
        let engineFilter = activeEngineFilter
        return client.chatSearchResults.filter { hit in
            guard !alreadyShown.contains(hit.chatId) else { return false }
            guard let engineFilter else { return true }
            return hit.resolvedEngine == engineFilter
        }
    }

    private func openSearchHit(_ hit: ChatSearchHit) {
        guard !hit.isVaultOnly else { return }
        openChat(client.chatItem(forSearchHit: hit))
    }

    private func allHistoryStatusRow(icon: String, text: String, showSpinner: Bool = false) -> some View {
        HStack(spacing: 8) {
            if showSpinner {
                ProgressView()
                    .tint(AGYTheme.textSecondary)
                    .scaleEffect(0.75)
            } else {
                Image(systemName: icon)
                    .font(.caption)
                    .foregroundStyle(AGYTheme.textMuted)
            }
            Text(text)
                .listFont(12.5)
                .foregroundStyle(AGYTheme.textMuted)
                .lineLimit(2)
            Spacer(minLength: 4)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .contentShape(Rectangle())
        .onTapGesture {
            if showSearch { closeSearch() }
        }
    }

    private func allHistoryHeader(count: Int) -> some View {
        let label: String = count > 0 ? "All history (\(count))" : "All history"
        return HStack(spacing: 6) {
            Text(label)
                .lineLimit(1)
                .listFont(12, weight: .semibold)
                .foregroundStyle(AGYTheme.textSecondary)
            if client.isSearchingAllHistory {
                ProgressView()
                    .tint(AGYTheme.textSecondary)
                    .scaleEffect(0.6)
            }
            if client.chatSearchTruncated {
                Text("top matches")
                    .lineLimit(1)
                    .listFont(10, weight: .medium)
                    .foregroundStyle(AGYTheme.textMuted)
            }
            Spacer(minLength: 4)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 16)
        .padding(.top, 14)
        .padding(.bottom, 4)
        .contentShape(Rectangle())
        .onTapGesture {
            if showSearch { closeSearch() }
        }
    }

    @ViewBuilder
    private func allHistoryRows(_ results: [ChatSearchHit]) -> some View {
        let currentQuery: String = trimmedSearchText
        if !results.isEmpty {
            ForEach(results, id: \.searchRowIdentity) { hit in
                ChatSearchResultRow(hit: hit, query: currentQuery) {
                    openSearchHit(hit)
                }

                Rectangle()
                    .fill(AGYTheme.divider)
                    .frame(height: 1)
                    .padding(.leading, 16)
            }
        } else if client.isSearchingAllHistory {
            allHistoryStatusRow(icon: "magnifyingglass", text: "Searching every chat...", showSpinner: true)
        } else if let message = client.chatSearchError {
            allHistoryStatusRow(icon: "exclamationmark.triangle", text: message)
        } else if client.chatSearchCompletedQuery == currentQuery {
            allHistoryStatusRow(icon: "magnifyingglass", text: "Nothing else found in the full history")
        }
    }

    /// Bottom-anchored section so it can appear and disappear without moving a
    /// single row of the list above it (no viewport jump when clearing the field).
    @ViewBuilder
    private var allHistorySectionView: some View {
        if trimmedSearchText.count >= 2 {
            // Resolve the deduplicated hits once per render: both the header count
            // and the rows read the same array.
            let results: [ChatSearchHit] = allHistoryResults
            allHistoryHeader(count: results.count)
            allHistoryRows(results)
        }
    }

    private var filteredActiveChats: [WatchChatItem] {
        let base = client.activeChats.filter(matchesEngineFilter)
        guard !searchText.isEmpty else { return base }
        return base.filter { chatMatchesQuery($0, searchText) }
    }

    private var filteredLiveChats: [WatchChatItem] {
        filteredActiveChats.filter(\.isLiveActive)
    }

    private var filteredCompletedChats: [WatchChatItem] {
        filteredActiveChats.filter(\.isCompleted)
    }

    private var filteredRecentChats: [WatchChatItem] {
        let trimmed = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let baseRecent = client.recentChats.filter(matchesEngineFilter)
        guard !trimmed.isEmpty else {
            guard activeEngineFilter != nil else { return baseRecent }
            let engineFiltered = client.engineRecentChats.filter(matchesEngineFilter)
            guard !engineFiltered.isEmpty else { return baseRecent }
            let serverIds = Set(engineFiltered.map(\.id))
            let newerLocal = baseRecent.filter { !serverIds.contains($0.id) }
            return newerLocal + engineFiltered
        }
        let localSource: [WatchChatItem] = {
            guard activeEngineFilter != nil else { return baseRecent }
            let engineFiltered = client.engineRecentChats.filter(matchesEngineFilter)
            guard !engineFiltered.isEmpty else { return baseRecent }
            let serverIds = Set(engineFiltered.map(\.id))
            return baseRecent.filter { !serverIds.contains($0.id) } + engineFiltered
        }()
        let localMatches = localSource.filter { chatMatchesQuery($0, trimmed) }
        let searchedFiltered = client.searchedRecentChats.filter(matchesEngineFilter)
        guard !searchedFiltered.isEmpty else {
            return localMatches
        }
        let serverIds = Set(searchedFiltered.map(\.id))
        let unsyncedLocal = localMatches.filter { !serverIds.contains($0.id) }
        return unsyncedLocal + searchedFiltered
    }

    private var filteredPinnedChats: [WatchChatItem] {
        let base = client.pinnedChats.filter(matchesEngineFilter)
        guard !searchText.isEmpty else { return base }
        return base.filter { chatMatchesQuery($0, searchText) }
    }

    private var filteredProjects: [WatchProjectGroup] {
        let base: [WatchProjectGroup]
        if searchText.isEmpty && activeEngineFilter == nil {
            base = client.projects
        } else {
            base = client.projects.compactMap { proj in
                let engineMatched = proj.chats.filter(matchesEngineFilter)
                if !searchText.isEmpty && proj.name.localizedCaseInsensitiveContains(searchText) && activeEngineFilter == nil {
                    return proj
                }
                let matching = searchText.isEmpty
                    ? engineMatched
                    : engineMatched.filter { chatMatchesQuery($0, searchText) }
                guard !matching.isEmpty else { return nil }
                return proj.replacingChats(
                    matching,
                    activeCount: matching.filter(\.isLiveActive).count,
                    totalCount: activeEngineFilter == nil ? matching.count : matching.count
                )
            }
        }
        let globalProjects = base.filter { $0.name == "Global" || $0.projectId == "outside-of-project" }
        let regularProjects = base.filter { ($0.name != "Global" && $0.projectId != "outside-of-project") && !$0.isAutomation }
        let autoProjects = base.filter { ($0.name != "Global" && $0.projectId != "outside-of-project") && $0.isAutomation }
        return globalProjects + regularProjects + autoProjects
    }

    private var filteredRegularProjects: [WatchProjectGroup] {
        filteredProjects.filter { !$0.isAutomation }
    }

    private var filteredAutomationProjects: [WatchProjectGroup] {
        filteredProjects.filter { $0.isAutomation }
    }

    private var homeContentStack: some View {
        ZStack {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                // Pairing confirmation toast
                if let notice = client.pairingNotice {
                    HStack(spacing: 8) {
                        Image(systemName: "qrcode")
                            .font(.caption)
                            .foregroundStyle(.green)
                        Text(notice)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(AGYTheme.textPrimary)
                        Spacer()
                    }
                    .padding(10)
                    .background(Color.green.opacity(0.14))
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                    .padding(.horizontal, 14)
                    .padding(.top, 8)
                }

                // Offline diagnostic banner, branched so "never paired" never reads as
                // "waiting for a Mac" (there is no Mac to wait for).
                if !client.isConnected {
                    if client.isUnpaired {
                        notPairedBanner
                            .padding(.horizontal, 14)
                            .padding(.top, 10)
                    } else {
                        unreachableMacBanner
                            .padding(.horizontal, 14)
                            .padding(.top, 10)
                    }
                } else if client.isUsingCloudFallback {
                    CloudFallbackBannerView()
                        .padding(.horizontal, 14)
                        .padding(.top, 10)
                }

                if selectedTab == .active {
                    activeLabelFilterStrip

                    if activeLabelFilter != .all {
                        activeLabeledSectionContentView
                    } else {
                        savedDraftNotesSectionView

                        let liveChats = filteredLiveChats
                        let completedChats = filteredCompletedChats

                        // Active running / waiting / background agents
                        if !liveChats.isEmpty || completedChats.isEmpty {
                        Text(liveChats.isEmpty ? "Active" : "Active (\(liveChats.count))")
                            .listFont(12, weight: .semibold)
                            .foregroundStyle(AGYTheme.textSecondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 16)
                            .padding(.top, 12)
                            .padding(.bottom, 4)
                            .contentShape(Rectangle())
                            .onTapGesture {
                                if showSearch { closeSearch() }
                            }

                        if liveChats.isEmpty {
                            HStack(spacing: 8) {
                                Image(systemName: "sparkles")
                                    .font(.caption)
                                    .foregroundStyle(AGYTheme.textMuted)
                                Text(client.isConnected ? "No active agents" : disconnectedListPlaceholder)
                                    .listFont(13)
                                    .foregroundStyle(AGYTheme.textMuted)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 10)
                            .contentShape(Rectangle())
                            .onTapGesture {
                                if showSearch { closeSearch() }
                            }
                        } else {
                            let liveEntries = liveChats.map { SectionedChatRowItem(section: "live", chat: $0) }
                            ForEach(liveEntries) { entry in
                                let chat = entry.chat
                                SwipeableChatRow(
                                    onTap: { openChat(chat) },
                                    isSelected: isOpenInSplitLayout(chat),
                                    onPin: { Task { _ = await client.pinChat(chatId: chat.id, pinned: !chat.pinned) } },
                                    onArchive: { Task { _ = await client.archiveChat(chatId: chat.id) } },
                                    pinTitle: chat.pinned ? "Unpin" : "Pin",
                                    pinIcon: chat.pinned ? "pin.slash.fill" : "pin.fill"
                                ) {
                                    flatChatRow(chat: chat, showProject: true)
                                }

                                Rectangle()
                                    .fill(AGYTheme.divider)
                                    .frame(height: 1)
                                    .padding(.leading, 16)
                            }
                        }
                    }

                    // Unread completed agents (green)
                    if !completedChats.isEmpty {
                        HStack(spacing: 8) {
                            Text("Completed (\(completedChats.count))")
                                .lineLimit(1)
                                .listFont(12, weight: .semibold)
                                .foregroundStyle(Color.green.opacity(0.9))
                            Spacer()
                            if searchText.isEmpty {
                                Button {
                                    withAnimation(.easeOut(duration: 0.18)) {
                                        client.markAllCompletedAsReadLocally()
                                    }
                                } label: {
                                    Text("Mark all read")
                                        .keepsWidth()
                                        .listFont(11, weight: .medium)
                                        .foregroundStyle(AGYTheme.textSecondary)
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 3)
                                        .background(AGYTheme.surface)
                                        .clipShape(Capsule())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.top, liveChats.isEmpty ? 12 : 14)
                        .padding(.bottom, 4)
                        .contentShape(Rectangle())
                        .onTapGesture {
                            if showSearch { closeSearch() }
                        }

                        let completedEntries = completedChats.map { SectionedChatRowItem(section: "completed", chat: $0) }
                        ForEach(completedEntries) { entry in
                            let chat = entry.chat
                            SwipeableChatRow(
                                onTap: { openChat(chat) },
                                isSelected: isOpenInSplitLayout(chat),
                                onPin: { Task { _ = await client.pinChat(chatId: chat.id, pinned: !chat.pinned) } },
                                onArchive: { Task { _ = await client.archiveChat(chatId: chat.id) } },
                                pinTitle: chat.pinned ? "Unpin" : "Pin",
                                pinIcon: chat.pinned ? "pin.slash.fill" : "pin.fill"
                            ) {
                                flatChatRow(chat: chat, showProject: true)
                            }

                            Rectangle()
                                .fill(AGYTheme.divider)
                                .frame(height: 1)
                                .padding(.leading, 16)
                        }
                    }

                    // Recent chats (infinite scroll down to the very first chat)
                    let trimmedSearch = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
                    let isSearchingRecent = !trimmedSearch.isEmpty
                    let scopedEngine = activeEngineFilter
                    let recentList = filteredRecentChats
                    let scopedTotal = max(client.recentChatsTotal(for: scopedEngine), recentList.count)
                    let hasMoreScopedEngineRecent = (scopedEngine != nil)
                        ? (client.hasMoreEngineRecentChats || (client.engineRecentChats.isEmpty && scopedTotal > recentList.count))
                        : client.hasMoreRecentChats
                    let isLoadingScopedRecent = (scopedEngine != nil)
                        ? client.isLoadingEngineRecentChats
                        : client.isLoadingMoreRecentChats
                    if !recentList.isEmpty
                        || (isSearchingRecent && client.isLoadingSearchedRecentChats)
                        || (!isSearchingRecent && (isLoadingScopedRecent || hasMoreScopedEngineRecent)) {
                        let recentHeaderText: String = {
                            if isSearchingRecent {
                                let total = max(client.searchedRecentTotal, recentList.count)
                                return total > 0 ? "Recent (\(total))" : "Recent"
                            }
                            return scopedTotal > 0 ? "Recent (\(scopedTotal))" : "Recent"
                        }()
                        Text(recentHeaderText)
                            .listFont(12, weight: .semibold)
                            .foregroundStyle(AGYTheme.textSecondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 16)
                            .padding(.top, 14)
                            .padding(.bottom, 4)
                            .contentShape(Rectangle())
                            .onTapGesture {
                                if showSearch { closeSearch() }
                            }

                        let prefetchThresholdIndex = max(0, recentList.count - 10)
                        let recentEntries = recentList.enumerated().map {
                            SectionedChatRowItem(section: "recent", index: $0.offset, chat: $0.element)
                        }

                        ForEach(recentEntries) { entry in
                            let chat = entry.chat
                            SwipeableChatRow(
                                onTap: { openChat(chat) },
                                isSelected: isOpenInSplitLayout(chat),
                                onPin: { Task { _ = await client.pinChat(chatId: chat.id, pinned: !chat.pinned) } },
                                onArchive: { Task { _ = await client.archiveChat(chatId: chat.id) } },
                                pinTitle: chat.pinned ? "Unpin" : "Pin",
                                pinIcon: chat.pinned ? "pin.slash.fill" : "pin.fill"
                            ) {
                                flatChatRow(chat: chat, showProject: true)
                            }
                            .onAppear {
                                guard entry.index >= prefetchThresholdIndex else { return }
                                if isSearchingRecent {
                                    if client.hasMoreSearchedRecentChats && !client.isLoadingSearchedRecentChats {
                                        let q = trimmedSearch
                                        let eng = scopedEngine
                                        Task { await client.searchRecentChats(query: q, engine: eng, reset: false) }
                                    }
                                } else if let eng = scopedEngine {
                                    if hasMoreScopedEngineRecent && !client.isLoadingEngineRecentChats {
                                        let reset = client.engineRecentChats.isEmpty
                                        Task { await client.loadEngineRecentChats(engine: eng, reset: reset) }
                                    }
                                } else if client.hasMoreRecentChats {
                                    Task { _ = await client.loadMoreRecentChats() }
                                }
                            }

                            Rectangle()
                                .fill(AGYTheme.divider)
                                .frame(height: 1)
                                .padding(.leading, 16)
                        }

                        if isSearchingRecent {
                            if client.isLoadingSearchedRecentChats || client.hasMoreSearchedRecentChats {
                                HStack(spacing: 8) {
                                    Spacer()
                                    ProgressView()
                                        .tint(AGYTheme.textSecondary)
                                        .scaleEffect(0.85)
                                    Text("Searching chats...")
                                        .font(.caption)
                                        .foregroundStyle(AGYTheme.textMuted)
                                    Spacer()
                                }
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 14)
                                .task(id: "\(trimmedSearch)-\(scopedEngine?.rawValue ?? "all")-\(recentList.count)") {
                                    if client.hasMoreSearchedRecentChats && !client.isLoadingSearchedRecentChats {
                                        await client.searchRecentChats(query: trimmedSearch, engine: scopedEngine, reset: false)
                                    }
                                }
                            }
                        } else if let eng = scopedEngine {
                            if hasMoreScopedEngineRecent || client.isLoadingEngineRecentChats {
                                HStack(spacing: 8) {
                                    Spacer()
                                    ProgressView()
                                        .tint(AGYTheme.textSecondary)
                                        .scaleEffect(0.85)
                                    Text("Loading \(eng.shortLabel) chats...")
                                        .font(.caption)
                                        .foregroundStyle(AGYTheme.textMuted)
                                    Spacer()
                                }
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 14)
                                .task(id: "\(client.isConnected)-\(eng.rawValue)-\(recentList.count)") {
                                    if !client.isLoadingEngineRecentChats {
                                        let reset = client.engineRecentChats.isEmpty
                                        await client.loadEngineRecentChats(engine: eng, reset: reset)
                                    }
                                }
                            } else if recentList.count > 20 {
                                Text("All chats loaded (\(recentList.count))")
                                    .font(.caption2)
                                    .foregroundStyle(AGYTheme.textMuted)
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 12)
                            }
                        } else if client.hasMoreRecentChats {
                            HStack(spacing: 8) {
                                Spacer()
                                if client.lastRecentLoadFailed && !client.isLoadingMoreRecentChats {
                                    Button {
                                        client.triggerRecentPaginationRetry()
                                    } label: {
                                        HStack(spacing: 6) {
                                            Image(systemName: "arrow.clockwise")
                                                .font(.caption2.weight(.semibold))
                                            Text("Load more chats")
                                                .font(.caption.weight(.medium))
                                        }
                                        .foregroundStyle(AGYTheme.accent)
                                        .padding(.horizontal, 12)
                                        .padding(.vertical, 6)
                                        .background(AGYTheme.surface)
                                        .clipShape(Capsule())
                                    }
                                    .buttonStyle(.plain)
                                } else {
                                    ProgressView()
                                        .tint(AGYTheme.textSecondary)
                                        .scaleEffect(0.85)
                                    Text("Loading chats...")
                                        .font(.caption)
                                        .foregroundStyle(AGYTheme.textMuted)
                                }
                                Spacer()
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 14)
                            .task(id: "\(client.isConnected)-\(recentList.count)-\(client.recentPaginationRetryTick)") {
                                var backoffNs: UInt64 = 1_500_000_000
                                while !Task.isCancelled && client.hasMoreRecentChats {
                                    let countBefore = client.recentChats.count
                                    let ok = await client.loadMoreRecentChats()
                                    if Task.isCancelled || !client.hasMoreRecentChats {
                                        break
                                    }
                                    if ok && client.recentChats.count > countBefore {
                                        break
                                    }
                                    try? await Task.sleep(nanoseconds: backoffNs)
                                    backoffNs = min(backoffNs * 2, 6_000_000_000)
                                }
                            }
                        } else if recentList.count > 20 {
                            Text("All chats loaded (\(recentList.count))")
                                .font(.caption2)
                                .foregroundStyle(AGYTheme.textMuted)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 12)
                        }
                    }
                    }
                } else if selectedTab == .projects {
                    projectsEngineFilterStrip

                    // Projects tab: collapsible Pinned section + collapsible project folders
                    if !filteredPinnedChats.isEmpty {
                        pinnedSectionView
                    }

                    if filteredProjects.isEmpty && filteredPinnedChats.isEmpty {
                        Text(client.isConnected ? "No projects found" : disconnectedListPlaceholder)
                            .font(.footnote)
                            .foregroundStyle(AGYTheme.textMuted)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 16)
                            .contentShape(Rectangle())
                            .onTapGesture {
                                if showSearch { closeSearch() }
                            }
                    } else {
                        ForEach(filteredRegularProjects) { project in
                            projectSectionView(project)
                        }
                        if !filteredAutomationProjects.isEmpty {
                            automationsSectionView(filteredAutomationProjects)
                        }
                    }
                } else {
                    // Analytics tab
                    iOSAnalyticsView { chatId in
                        if let existing = client.chat(byId: chatId) {
                            openChat(existing)
                        } else if let top = client.analytics?.topChats.first(where: { $0.id == chatId }) {
                            let stub = WatchChatItem(
                                id: top.id,
                                title: top.title,
                                projectName: top.projectName,
                                projectId: "",
                                stepCount: top.steps,
                                activeSubagents: 0,
                                currentAction: "",
                                actionIcon: "bubble.left",
                                phase: "idle",
                                startedAt: top.lastModifiedAt,
                                lastModifiedAt: top.lastModifiedAt,
                                pendingQuestionText: nil
                            )
                            openChat(stub)
                        }
                    }
                }

                // Server-side full-text matches, always under the local hits
                // and identical on the Active and Projects tabs.
                if selectedTab != .analytics {
                    allHistorySectionView
                }
            }
            .padding(.bottom, 24)
            }
            .background {
                if showSearch {
                    Color.clear
                        .contentShape(Rectangle())
                        .onTapGesture {
                            closeSearch()
                        }
                }
            }
            .scrollDismissesKeyboard(.interactively)
            .sizesChatList(isPinchEnabled: selectedTab != .analytics)
            .refreshable {
                if selectedTab == .analytics {
                    await client.fetchAnalytics(days: client.analyticsRangeDays, forceRefresh: true)
                } else {
                    await client.refreshStatus()
                }
            }

            if showSearch && searchText.isEmpty {
                Color.black.opacity(0.22)
                    .contentShape(Rectangle())
                    .onTapGesture {
                        closeSearch()
                    }
                    .simultaneousGesture(
                        DragGesture(minimumDistance: 10)
                            .onChanged { _ in
                                closeSearch()
                            }
                    )
                    .transition(.opacity)
            }

            if let notice = undoDoneNotice {
                VStack {
                    Spacer()
                    HStack(spacing: 10) {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(Color.green)
                        Text("Marked Done")
                            .lineLimit(1)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(AGYTheme.textPrimary)
                        Text("· \(notice.title)")
                            .font(.system(size: 12.5))
                            .foregroundStyle(AGYTheme.textSecondary)
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        Button {
                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                            withAnimation(.easeOut(duration: 0.18)) {
                                undoDoneNotice = nil
                            }
                            Task { _ = await client.setChatDone(chatId: notice.chatId, done: false) }
                        } label: {
                            Text("Undo")
                                .keepsWidth()
                                .font(.system(size: 12, weight: .bold))
                                .foregroundStyle(.black)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .background(AGYTheme.accent)
                                .clipShape(Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.horizontal, 13)
                    .padding(.vertical, 9)
                    .background(AGYTheme.surfaceElevated)
                    .overlay(Capsule().stroke(AGYTheme.border, lineWidth: 1))
                    .clipShape(Capsule())
                    .shadow(color: Color.black.opacity(0.35), radius: 10, y: 4)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 12)
                }
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
    }

    private var homeRootStack: some View {
        ZStack {
            AGYTheme.bg
                .ignoresSafeArea()
                .contentShape(Rectangle())
                .onTapGesture {
                    if showSearch {
                        closeSearch()
                    }
                }

            VStack(spacing: 0) {
                // Custom sleek top header bar matching Antigravity mobile
                topHeaderBar

                // Sleek matte-dark 3-tab switcher: Active | Projects | Analytics (tap + Apple-style press & slide)
                DraggableBrowseTabSwitcher(
                    selectedTab: $selectedTab,
                    activeCount: client.activeCount,
                    waitingCount: client.waitingCount,
                    completedCount: client.completedCount,
                    onTouchEnd: { didChange in
                        if showSearch {
                            if searchText.isEmpty || !didChange {
                                closeSearch()
                            } else {
                                isSearchFocused = false
                                dismissKeyboard()
                            }
                        }
                    }
                )
                .padding(.horizontal, 14)
                .padding(.bottom, 8)

                WalkAndTalkLiveBannerContainer()

                if showSearch {
                    HStack(spacing: 8) {
                        Image(systemName: "magnifyingglass")
                            .font(.caption)
                            .foregroundStyle(AGYTheme.textSecondary)
                        TextField("Search chats, projects and messages...", text: $searchText)
                            .font(.subheadline)
                            .foregroundStyle(AGYTheme.textPrimary)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .focused($isSearchFocused)
                            .submitLabel(.search)
                            .onSubmit {
                                isSearchFocused = false
                                let trimmed = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
                                guard trimmed.count >= 2 else { return }
                                let eng = activeEngineFilter
                                Task { await client.searchChats(query: trimmed, engine: eng) }
                            }
                        if !searchText.isEmpty {
                            Button {
                                searchText = ""
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.caption)
                                    .foregroundStyle(AGYTheme.textSecondary)
                            }
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(AGYTheme.surface)
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                    .contentShape(Rectangle())
                    .onTapGesture {
                        isSearchFocused = true
                    }
                    .padding(.horizontal, 14)
                    .padding(.bottom, 8)
                    .transition(.move(edge: .top).combined(with: .opacity))
                }

                Rectangle()
                    .fill(AGYTheme.divider)
                    .frame(height: 1)

                // Scrollable flat projects & chats tree (LazyVStack MUST be direct child of ScrollView for true lazy virtualization & infinite scroll)
                homeContentStack
            }
        }
    }

    // Staged so no single expression carries the whole home modifier list:
    // Xcode 16 cannot type-check the full chain as one expression.
    // Functions over a base view, so the phone stack and the tablet split share one lifecycle.
    private func withSearchSync<Base: View>(_ base: Base) -> some View {
        base
            .onChange(of: searchText) { _, newValue in
                recentSearchDebounceTask?.cancel()
                let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
                let eng = activeEngineFilter
                // Layer 2: debounced full-text search over every chat ever recorded.
                client.scheduleChatSearch(query: trimmed, engine: eng)
                if trimmed.isEmpty {
                    Task { await client.searchRecentChats(query: "", engine: eng, reset: true) }
                } else {
                    recentSearchDebounceTask = Task {
                        try? await Task.sleep(nanoseconds: 180_000_000)
                        guard !Task.isCancelled else { return }
                        await client.searchRecentChats(query: trimmed, engine: eng, reset: true)
                    }
                }
            }
            .onChange(of: activeEngineFilter) { _, newEngine in
                Task { await client.loadEngineRecentChats(engine: newEngine, reset: true) }
                let trimmed = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
                client.scheduleChatSearch(query: trimmed, engine: newEngine)
                if !trimmed.isEmpty {
                    recentSearchDebounceTask?.cancel()
                    recentSearchDebounceTask = Task {
                        await client.searchRecentChats(query: trimmed, engine: newEngine, reset: true)
                    }
                }
            }
    }

    @ViewBuilder
    private func navDestination(_ route: iOSNavRoute) -> some View {
        switch route {
        case .chat(let chatId):
            let resolved = client.chat(byId: chatId) ?? client.fallbackChatStub(for: chatId)
            iOSChatDetailView(chat: resolved)
                .id(chatId)
        case .archived:
            iOSArchivedChatsView(navPath: $navPath)
        }
    }

    private func withSheets<Base: View>(_ base: Base) -> some View {
        withSearchSync(base)
            .onChange(of: navPath) { oldPath, newPath in
                if let pendingId = client.pendingDeepLinkChatId,
                   !pendingId.isEmpty,
                   newPath != [.chat(pendingId)] {
                    DispatchQueue.main.async {
                        if let stillPending = self.client.pendingDeepLinkChatId,
                           stillPending == pendingId,
                           self.navPath != [.chat(stillPending)] {
                            self.applyDeepLinkNavRoute(chatId: stillPending)
                        }
                    }
                    return
                }
                let hadChat = oldPath.contains { if case .chat = $0 { return true }; return false }
                let hasChat = newPath.contains { if case .chat = $0 { return true }; return false }
                if hadChat && !hasChat {
                    Task { await client.refreshStatus() }
                }
            }
            .sheet(isPresented: $showSettings) {
                iOSSettingsView()
            }
            .sheet(isPresented: $showLivePreviewsHub) {
                LivePreviewsHubSheet()
            }
            .modifier(WalkAndTalkCockpitSheetPresenter())
            .sheet(isPresented: $showQRScanner) {
                QRScannerSheet { scanned in
                    _ = client.applyPairingString(scanned, origin: .scannedInApp)
                }
            }
            .sheet(isPresented: $showPairingSheet) {
                iOSPairingView(isSheet: true)
            }
            .sheet(item: $newChatRequest) { request in
                iOSNewChatSheet(
                    initialProjectId: request.projectId,
                    initialPrompt: request.prompt,
                    launchPreset: request.launchPreset,
                    onCreated: request.launchPreset == nil ? nil : { client.routeToChat(chatId: $0) }
                )
                .onDisappear {
                    client.pendingSharedPrompt = nil
                }
            }
    }

    private func withDeepLinks<Base: View>(_ base: Base) -> some View {
        withSheets(base)
            .onChange(of: client.pendingDeepLinkChatId) { _, targetId in
                guard let targetId, !targetId.isEmpty else { return }
                openDeepLinkedChat(chatId: targetId)
            }
            .onChange(of: client.deepLinkNavigationRevision) { _, _ in
                if let targetId = client.pendingDeepLinkChatId, !targetId.isEmpty {
                    openDeepLinkedChat(chatId: targetId)
                }
            }
            .onChange(of: client.sceneActivationTick) { _, _ in
                if let targetId = client.pendingDeepLinkChatId, !targetId.isEmpty {
                    if activePushedChatId == targetId && client.currentlyViewedChatId == targetId {
                        client.confirmDeepLinkChatOpened(targetId)
                    } else {
                        openDeepLinkedChat(chatId: targetId)
                    }
                }
            }
            .onChange(of: client.pendingSharedPrompt) { _, shared in
                if let shared, !shared.isEmpty {
                    newChatRequest = NewChatSheetRequest(projectId: "outside-of-project", prompt: shared)
                }
            }
            .onChange(of: client.pendingOpenNewChat) { _, shouldOpen in
                if shouldOpen {
                    handlePendingOpenNewChat()
                }
            }
            .onChange(of: client.showInstantNewChat) { _, isShowing in
                if isShowing && (showSettings || showQRScanner || newChatRequest != nil) {
                    UIView.setAnimationsEnabled(false)
                    showSettings = false
                    showQRScanner = false
                    newChatRequest = nil
                    DispatchQueue.main.async {
                        UIView.setAnimationsEnabled(true)
                    }
                }
            }
    }

    private func withLifecycle<Base: View>(_ base: Base) -> some View {
        withDeepLinks(base)
            .onChange(of: client.pendingGoHome) { _, shouldGoHome in
                if shouldGoHome {
                    handlePendingGoHome()
                }
            }
            .focusedSceneValue(\.newChatAction, KeyboardAction(id: "new-chat") {
                openNewChatFromKeyboard()
            })
            .focusedSceneValue(\.searchAction, KeyboardAction(id: "search-\(usesSplitLayout)", isEnabled: !client.showInstantNewChat) {
                openSearchFromKeyboard()
            })
            .onChange(of: client.pendingOpenLivePreviews) { _, shouldOpen in
                if shouldOpen {
                    client.pendingOpenLivePreviews = false
                    showLivePreviewsHub = true
                }
            }
            .onAppear {
                restoreExpandedProjectsIfNeeded()
                if let targetId = client.pendingDeepLinkChatId, !targetId.isEmpty {
                    openDeepLinkedChat(chatId: targetId)
                }
                if let shared = client.pendingSharedPrompt, !shared.isEmpty {
                    newChatRequest = NewChatSheetRequest(projectId: "outside-of-project", prompt: shared)
                }
                if client.pendingOpenNewChat {
                    handlePendingOpenNewChat()
                }
                if client.pendingGoHome {
                    handlePendingGoHome()
                }
                if client.pendingOpenLivePreviews {
                    client.pendingOpenLivePreviews = false
                    showLivePreviewsHub = true
                }
            }
    }

    var body: some View {
        if usesSplitLayout {
            withLifecycle(tabletRootWithLauncher)
                .focusedSceneValue(\.chatStepAction, ChatStepAction { stepChat(by: $0) })
        } else {
            NavigationStack(path: $navPath) {
                withLifecycle(homeRootStack)
                    .toolbar(.hidden, for: .navigationBar)
                    .navigationDestination(for: iOSNavRoute.self) { route in
                        navDestination(route)
                    }
            }
        }
    }

    // MARK: Tablet project launcher

    private var tabletRootWithLauncher: some View {
        ZStack {
            tabletSplitRoot
                .accessibilityHidden(isProjectLauncherOpen)
            TabletProjectLauncher(
                isOpen: $isProjectLauncherOpen,
                projects: LaunchableProject.list(from: client.projects),
                defaultEngine: client.selectedLaunchEngine,
                defaultModel: { client.currentModel(for: $0) },
                onLaunch: { project, preset in
                    newChatRequest = NewChatSheetRequest(projectId: project.id, prompt: "", launchPreset: preset)
                }
            )
        }
    }

    // MARK: Tablet split layout

    private var tabletSplitRoot: some View {
        TabletSplitView(
            isSidebarHidden: $isTabletSidebarHidden,
            allowsEdgeSwipe: navPath.count <= 1
        ) {
            homeRootStack
        } detail: {
            tabletDetailStack
        }
    }

    private var tabletDetailStack: some View {
        NavigationStack(path: $navPath) {
            ZStack {
                AGYTheme.bg.ignoresSafeArea()
                VStack(spacing: 10) {
                    Image(systemName: "bubble.left.and.bubble.right")
                        .font(.system(size: 34, weight: .light))
                        .foregroundStyle(AGYTheme.textMuted)
                    Text("Pick a chat from the list")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(AGYTheme.textSecondary)
                }
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { tabletSidebarToggle }
            .navigationDestination(for: iOSNavRoute.self) { route in
                navDestination(route)
                    // The list is already on screen, so "back" only makes sense out of Archived.
                    .navigationBarBackButtonHidden(navPath.count <= 1)
                    .toolbar { tabletSidebarToggle }
            }
        }
    }

    @ToolbarContentBuilder
    private var tabletSidebarToggle: some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) {
            Button {
                isSearchFocused = false
                dismissKeyboard()
                withAnimation(.easeInOut(duration: 0.22)) {
                    isTabletSidebarHidden.toggle()
                }
            } label: {
                Image(systemName: "sidebar.leading")
                    .font(.system(size: 15))
            }
            .accessibilityLabel(isTabletSidebarHidden ? "Show chat list" : "Hide chat list")
        }
    }

    private func handlePendingGoHome() {
        guard client.pendingGoHome else { return }
        client.pendingGoHome = false
        deepLinkVerifyTask?.cancel()
        client.pendingDeepLinkChatId = nil
        showSettings = false
        showLivePreviewsHub = false
        showQRScanner = false
        newChatRequest = nil
        WalkAndTalkSessionManager.shared.isCockpitPresented = false
        navPath = []
    }

    private func handlePendingOpenNewChat() {
        guard client.pendingOpenNewChat else { return }
        client.pendingOpenNewChat = false
        deepLinkVerifyTask?.cancel()
        client.pendingDeepLinkChatId = nil
        if showSettings || showQRScanner || newChatRequest != nil {
            UIView.setAnimationsEnabled(false)
            showSettings = false
            showQRScanner = false
            newChatRequest = nil
            DispatchQueue.main.async {
                UIView.setAnimationsEnabled(true)
            }
        }
        client.openNewChatInstantly()
    }

    private func openNewChatFromKeyboard() {
        guard TabletKeyboard.modalDepth == 0 else { return }
        isProjectLauncherOpen = false
        if showSearch { closeSearch() }
        client.openNewChatInstantly()
    }

    private func openSearchFromKeyboard() {
        guard TabletKeyboard.modalDepth == 0 else { return }
        isProjectLauncherOpen = false
        // The search field lives above the chat list. Next to an open chat the list only has to be
        // visible, in the one-column layout the chat has to step aside first.
        let isListCovered = usesSplitLayout ? isTabletSidebarHidden : !navPath.isEmpty
        if usesSplitLayout {
            withAnimation(.easeInOut(duration: 0.22)) { isTabletSidebarHidden = false }
        } else if isListCovered {
            dismissKeyboard()
            navPath = []
        }
        withAnimation(.easeOut(duration: 0.15)) {
            showSearch = true
        }
        // A field cannot take focus while it is still sliding into view.
        DispatchQueue.main.asyncAfter(deadline: .now() + (isListCovered ? 0.55 : 0.05)) {
            if showSearch { isSearchFocused = true }
        }
    }

    private func applyDeepLinkNavRoute(chatId: String) {
        let targetRoute = iOSNavRoute.chat(chatId)
        guard navPath != [targetRoute] else { return }
        var tx = Transaction()
        tx.disablesAnimations = true
        withTransaction(tx) {
            navPath = [targetRoute]
        }
    }

    private func dismissAllPresentedUIKitModals(then completion: @escaping @MainActor () -> Void) {
        let rootVCs: [UIViewController] = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
            .filter { !$0.isHidden }
            .compactMap(\.rootViewController)

        if let presentingRoot = rootVCs.first(where: { $0.presentedViewController != nil }) {
            presentingRoot.dismiss(animated: false) {
                Task { @MainActor in
                    completion()
                }
            }
        } else {
            completion()
        }
    }

    private func openDeepLinkedChat(chatId: String) {
        let cleanId = chatId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanId.isEmpty else { return }

        if showSearch {
            closeSearch()
        }
        isSearchFocused = false
        dismissKeyboard()
        client.markCompletedAsSeenLocally(chatId: cleanId)

        let hadCoveringSwiftUIModal = showSettings
            || showLivePreviewsHub
            || showQRScanner
            || newChatRequest != nil
            || WalkAndTalkSessionManager.shared.isCockpitPresented
            || client.showInstantNewChat
            || client.activeDevPreviewSession != nil

        if hadCoveringSwiftUIModal {
            var tx = Transaction()
            tx.disablesAnimations = true
            withTransaction(tx) {
                showSettings = false
                showLivePreviewsHub = false
                showQRScanner = false
                newChatRequest = nil
                WalkAndTalkSessionManager.shared.isCockpitPresented = false
                client.showInstantNewChat = false
                client.activeDevPreviewSession = nil
                client.activeDevPreviewURL = nil
            }
        }

        applyDeepLinkNavRoute(chatId: cleanId)
        dismissAllPresentedUIKitModals {
            if self.client.pendingDeepLinkChatId == cleanId {
                self.applyDeepLinkNavRoute(chatId: cleanId)
            }
        }

        deepLinkVerifyTask?.cancel()
        deepLinkVerifyTask = Task { @MainActor in
            let checkpointsNs: [UInt64] = [
                35_000_000,
                140_000_000,
                340_000_000,
                700_000_000,
                1_300_000_000
            ]
            for delayNs in checkpointsNs {
                try? await Task.sleep(nanoseconds: delayNs)
                if Task.isCancelled { return }
                guard self.client.pendingDeepLinkChatId == cleanId else { return }

                if self.activePushedChatId != cleanId {
                    self.dismissAllPresentedUIKitModals {
                        if self.client.pendingDeepLinkChatId == cleanId {
                            self.applyDeepLinkNavRoute(chatId: cleanId)
                        }
                    }
                } else if UIApplication.shared.applicationState == .active,
                          self.client.currentlyViewedChatId == cleanId {
                    self.client.confirmDeepLinkChatOpened(cleanId)
                    return
                }
            }
        }

        Task {
            await client.refreshStatus()
        }
    }

    /// Shown on a fresh install, where there is no address to connect to at all.
    private var notPairedBanner: some View {
        HStack(spacing: 10) {
            Image(systemName: "laptopcomputer.slash")
                .font(.system(size: 14))
                .foregroundStyle(AGYTheme.accent)
            VStack(alignment: .leading, spacing: 2) {
                Text("No Mac paired yet")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(AGYTheme.textPrimary)
                Text("Connect the Mac running \(ProductName.notchApp) to see and steer its agents.")
                    .font(.caption2)
                    .foregroundStyle(AGYTheme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            Button("Connect") {
                showPairingSheet = true
            }
            .keepsWidth()
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(AGYTheme.accent.opacity(0.2))
            .foregroundStyle(AGYTheme.accent)
            .clipShape(Capsule())
        }
        .padding(12)
        .background(AGYTheme.surface)
        .clipShape(RoundedRectangle(cornerRadius: 12))
    }

    /// Second line of the unreachable banner: the endpoint being tried, or what is missing.
    private var unreachableMacDetail: String {
        if !client.cloudBaseURLString.isEmpty {
            return "Probing Mac & 24/7 Cloud Fallback..."
        }
        if !client.remoteURL.isEmpty {
            return client.remoteURL
        }
        return "Add Cloud Fallback URL in Settings for 24/7 offline runs"
    }

    /// Shown when a Mac is paired but is asleep, off, or out of reach right now.
    private var unreachableMacBanner: some View {
        HStack(spacing: 8) {
            if client.isAutoDiscovering {
                ProgressView()
                    .controlSize(.small)
            } else {
                Image(systemName: "wifi.exclamationmark")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(client.isAutoDiscovering ? "Auto-discovering Mac tunnel..." : (client.lastError ?? "Waiting for Mac..."))
                    .lineLimit(2)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(AGYTheme.textPrimary)
                Text(unreachableMacDetail)
                    .font(.caption2)
                    .foregroundStyle(AGYTheme.textSecondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer()
            Button("Reconnect") {
                Task { await client.forceReconnectNow() }
            }
            .keepsWidth()
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(AGYTheme.accent.opacity(0.2))
            .foregroundStyle(AGYTheme.accent)
            .clipShape(Capsule())
        }
        .padding(12)
        .background(AGYTheme.surface)
        .clipShape(RoundedRectangle(cornerRadius: 12))
    }

    /// Placeholder for the empty Active and Projects lists. Claiming to be connecting is only true
    /// once an address exists.
    private var disconnectedListPlaceholder: String {
        client.isUnpaired ? "No Mac paired yet" : "Connecting to Mac..."
    }

    /// Header pill caption. A bare "offline" tells a new user nothing, so before the first pairing
    /// the pill says what tapping it is for.
    private var headerPillLabel: String {
        if client.isConnected {
            return client.isUsingCloudFallback ? "Cloud · \(client.hostName)" : client.hostName
        }
        return client.isUnpaired ? "Connect a Mac" : "offline"
    }

    private var topHeaderBar: some View {
        ListWidthReader { width in
            topHeaderBar(isCompact: TabletSplitWidth.isCompactList(width: width), showsHost: TabletSplitWidth.fitsHostName(width: width))
        }
    }

    /// The buttons keep their size in a narrow list, the pill with the name of the Mac gives way.
    private func topHeaderBar(isCompact: Bool, showsHost: Bool) -> some View {
        HStack(spacing: isCompact ? 2 : 10) {
            // Host connection pill
            Button {
                if showSearch { closeSearch() }
                // Before the first pairing, Settings is the wrong destination: the pairing screen is.
                if client.isUnpaired {
                    showPairingSheet = true
                } else {
                    showSettings = true
                }
            } label: {
                HStack(spacing: isCompact ? 4 : 7) {
                    Circle()
                        .fill(client.isConnected ? (client.isUsingCloudFallback ? AGYTheme.accent : Color.green) : Color.red)
                        .frame(width: 7, height: 7)
                    if !showsHost {
                        EmptyView()
                    } else if client.isConnected && client.isUsingCloudFallback {
                        Image(systemName: "icloud.bolt.fill")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(AGYTheme.accent)
                    } else if client.isConnected && client.activeTransport == .internet {
                        Image(systemName: "globe")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(AGYTheme.accent)
                    }
                    if showsHost {
                        Text(headerPillLabel)
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(AGYTheme.textPrimary)
                            .lineLimit(1)
                    }
                    Image(systemName: "chevron.down")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(AGYTheme.textSecondary)
                }
                .padding(.horizontal, isCompact ? 8 : 12)
                .padding(.vertical, 7)
                .background(client.isUsingCloudFallback ? AGYTheme.accent.opacity(0.10) : AGYTheme.surface)
                .overlay(
                    RoundedRectangle(cornerRadius: 10)
                        .stroke(client.isUsingCloudFallback ? AGYTheme.accent.opacity(0.42) : AGYTheme.border, lineWidth: 1)
                )
                .clipShape(RoundedRectangle(cornerRadius: 10))
            }
            .accessibilityLabel(headerPillLabel)

            Spacer(minLength: 0)

            WalkAndTalkHeaderButton {
                if showSearch { closeSearch() }
            }

            Button {
                if showSearch { closeSearch() }
                showLivePreviewsHub = true
            } label: {
                ZStack(alignment: .topTrailing) {
                    Image(systemName: "network")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(client.localPortsCount > 0 ? Color(red: 0.24, green: 0.84, blue: 0.54) : AGYTheme.textSecondary)
                        .frame(width: 30, height: 30)
                    if client.localPortsCount > 0 {
                        Text("\(min(client.localPortsCount, 99))")
                            .font(.system(size: 8, weight: .bold))
                            .foregroundStyle(.black)
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(Color(red: 0.24, green: 0.84, blue: 0.54))
                            .clipShape(Capsule())
                            .offset(x: 4, y: 0)
                    }
                }
            }
            .accessibilityLabel("Live Previews")

            Button {
                if showSearch { closeSearch() }
                newChatRequest = NewChatSheetRequest(projectId: "outside-of-project", prompt: "")
            } label: {
                Image(systemName: "square.and.pencil")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(AGYTheme.accent)
                    .frame(width: 30, height: 30)
            }

            Button {
                if showSearch { closeSearch() }
                setNavPath([.archived])
            } label: {
                ZStack(alignment: .topTrailing) {
                    Image(systemName: "archivebox")
                        .font(.system(size: 15))
                        .foregroundStyle(AGYTheme.textSecondary)
                        .frame(width: 30, height: 30)
                    if client.archivedChatsTotal > 0 {
                        Text(client.archivedChatsTotal > 99 ? "99+" : "\(client.archivedChatsTotal)")
                            .font(.system(size: 8, weight: .bold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(Color.white.opacity(0.22))
                            .clipShape(Capsule())
                            .offset(x: 4, y: 0)
                    }
                }
            }
            .accessibilityLabel("Archived Chats")

            Button {
                if showSearch {
                    closeSearch()
                } else {
                    withAnimation(.easeOut(duration: 0.15)) {
                        showSearch = true
                    }
                    DispatchQueue.main.async {
                        isSearchFocused = true
                    }
                }
            } label: {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 15))
                    .foregroundStyle(showSearch ? AGYTheme.accent : AGYTheme.textSecondary)
                    .frame(width: 30, height: 30)
            }
        }
        .padding(.horizontal, isCompact ? 8 : 14)
        .padding(.vertical, 8)
        .contentShape(Rectangle())
        .onTapGesture {
            if showSearch {
                closeSearch()
            }
        }
    }

    @ViewBuilder
    private var pinnedSectionView: some View {
        let isExpanded = isPinnedSectionExpanded || !searchText.isEmpty
        let pinnedActiveCount = filteredPinnedChats.filter(\.isLiveActive).count
        let pinnedCompletedCount = filteredPinnedChats.filter(\.isCompleted).count
        let pinAccent = Color(red: 0.95, green: 0.62, blue: 0.16)

        VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(.easeInOut(duration: 0.18)) {
                    isPinnedSectionExpanded.toggle()
                }
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .listFont(10, weight: .semibold)
                        .foregroundStyle(AGYTheme.textMuted)
                        .frame(minWidth: 12)

                    Image(systemName: "pin.fill")
                        .listFont(13)
                        .foregroundStyle(pinAccent)
                        .frame(minWidth: 16)

                    Text("Pinned")
                        .listFont(14, weight: .semibold)
                        .foregroundStyle(AGYTheme.textPrimary)
                        .lineLimit(1)

                    if pinnedActiveCount > 0 {
                        Text("\(pinnedActiveCount)")
                            .keepsWidth()
                            .listFont(10, weight: .bold)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(AGYTheme.accent.opacity(0.22))
                            .foregroundStyle(AGYTheme.accent)
                            .clipShape(Capsule())
                    }

                    if pinnedCompletedCount > 0 {
                        Text("\(pinnedCompletedCount)")
                            .keepsWidth()
                            .listFont(10, weight: .bold)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Color.green.opacity(0.22))
                            .foregroundStyle(Color.green)
                            .clipShape(Capsule())
                    }

                    Spacer()

                    Text("\(filteredPinnedChats.count)")
                        .keepsWidth()
                        .listFont(12)
                        .foregroundStyle(AGYTheme.textMuted)
                }
                .padding(.vertical, 11)
                .padding(.leading, 14)
                .padding(.trailing, 16)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isExpanded {
                let pinnedEntries = filteredPinnedChats.map { SectionedChatRowItem(section: "pinned", chat: $0) }
                ForEach(pinnedEntries) { entry in
                    let chat = entry.chat
                    SwipeableChatRow(
                        onTap: { openChat(chat) },
                        isSelected: isOpenInSplitLayout(chat),
                        onPin: { Task { _ = await client.pinChat(chatId: chat.id, pinned: false) } },
                        onArchive: { Task { _ = await client.archiveChat(chatId: chat.id) } },
                        pinTitle: "Unpin",
                        pinIcon: "pin.slash.fill"
                    ) {
                        flatChatRow(chat: chat, showProject: true, leadingIndent: 32, showPinBadge: false)
                    }
                }
            }

            Rectangle()
                .fill(AGYTheme.divider)
                .frame(height: 1)
                .padding(.leading, 14)
        }
    }

    @ViewBuilder
    private func automationsSectionView(_ automations: [WatchProjectGroup]) -> some View {
        let isExpanded = isAutomationsSectionExpanded || !searchText.isEmpty
        let autoLiveCount = automations.reduce(0) { $0 + $1.chats.filter(\.isLiveActive).count }
        let autoCompletedCount = automations.reduce(0) { $0 + $1.chats.filter(\.isCompleted).count }

        VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(.easeInOut(duration: 0.18)) {
                    isAutomationsSectionExpanded.toggle()
                }
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .listFont(10, weight: .semibold)
                        .foregroundStyle(AGYTheme.textMuted)
                        .frame(minWidth: 12)

                    Image(systemName: "clock.arrow.2.circlepath")
                        .listFont(13.5, weight: .medium)
                        .foregroundStyle(
                            autoLiveCount > 0
                                ? AGYTheme.accent
                                : (autoCompletedCount > 0 ? Color.green : AGYTheme.textSecondary)
                        )

                    Text("Automations")
                        .listFont(14, weight: .semibold)
                        .foregroundStyle(AGYTheme.textPrimary)
                        .lineLimit(1)

                    if autoLiveCount > 0 {
                        Text("\(autoLiveCount)")
                            .keepsWidth()
                            .listFont(10, weight: .bold)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(AGYTheme.accent.opacity(0.22))
                            .foregroundStyle(AGYTheme.accent)
                            .clipShape(Capsule())
                    }

                    if autoCompletedCount > 0 {
                        Text("\(autoCompletedCount)")
                            .keepsWidth()
                            .listFont(10, weight: .bold)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Color.green.opacity(0.22))
                            .foregroundStyle(Color.green)
                            .clipShape(Capsule())
                    }

                    Spacer()

                    Text("\(automations.count)")
                        .keepsWidth()
                        .listFont(12)
                        .foregroundStyle(AGYTheme.textMuted)
                }
                .padding(.vertical, 11)
                .padding(.leading, 14)
                .padding(.trailing, 16)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isExpanded {
                ForEach(automations) { project in
                    projectSectionView(project, isNestedUnderAutomations: true)
                }
            }

            Rectangle()
                .fill(AGYTheme.divider)
                .frame(height: 1)
                .padding(.leading, 14)
        }
    }

    @ViewBuilder
    private func projectSectionView(_ project: WatchProjectGroup, isNestedUnderAutomations: Bool = false) -> some View {
        let isExpanded = expandedProjects.contains(project.id) || !searchText.isEmpty
        let isFullyExpanded = fullyExpandedProjects.contains(project.id)
        let collapsedChats = project.chats.enumerated().compactMap { idx, chat in
            (idx < 6 || chat.isLiveActive || chat.isCompleted || chat.resolvedColorTag != nil) ? chat : nil
        }
        let visibleChats = isFullyExpanded ? project.chats : collapsedChats
        let hasCollapsibleOverflow = collapsedChats.count < project.chats.count
        let liveCount = project.chats.filter(\.isLiveActive).count
        let completedCount = project.chats.filter(\.isCompleted).count
        let headerLeading: CGFloat = isNestedUnderAutomations ? 28 : 14
        let chatLeading: CGFloat = isNestedUnderAutomations ? 44 : 32
        let sectionPrefix = isNestedUnderAutomations ? "autoproject" : "project"

        VStack(alignment: .leading, spacing: 0) {
            // Project header row: tap to expand / tap again to collapse
            HStack(spacing: 8) {
                Button {
                    withAnimation(.easeInOut(duration: 0.18)) {
                        if expandedProjects.contains(project.id) {
                            expandedProjects.remove(project.id)
                        } else {
                            expandedProjects.insert(project.id)
                        }
                    }
                    persistExpandedProjects()
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                            .listFont(10, weight: .semibold)
                            .foregroundStyle(AGYTheme.textMuted)
                            .frame(minWidth: 12)

                        Image(systemName: project.name == "Global" ? "globe" : (project.isAutomation ? "folder.badge.gearshape" : "folder"))
                            .listFont(14)
                            .foregroundStyle(
                                liveCount > 0
                                    ? AGYTheme.accent
                                    : (completedCount > 0 ? Color.green : AGYTheme.textSecondary)
                            )

                        Text(project.name)
                            .listFont(14, weight: .medium)
                            .foregroundStyle(AGYTheme.textPrimary)
                            .lineLimit(1)

                        if liveCount > 0 {
                            Text("\(liveCount)")
                                .keepsWidth()
                                .listFont(10, weight: .bold)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(AGYTheme.accent.opacity(0.22))
                                .foregroundStyle(AGYTheme.accent)
                                .clipShape(Capsule())
                        }

                        if completedCount > 0 {
                            Text("\(completedCount)")
                                .keepsWidth()
                                .listFont(10, weight: .bold)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(Color.green.opacity(0.22))
                                .foregroundStyle(Color.green)
                                .clipShape(Capsule())
                        }

                        Spacer()

                        Text("\(project.displayTotalCount)")
                            .keepsWidth()
                            .listFont(12)
                            .foregroundStyle(AGYTheme.textMuted)
                    }
                    .padding(.vertical, 11)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                Button {
                    let pid = project.projectId.isEmpty
                        ? (project.name == "Global" ? "outside-of-project" : project.name)
                        : project.projectId
                    newChatRequest = NewChatSheetRequest(projectId: pid, prompt: "")
                } label: {
                    Image(systemName: "plus")
                        .listFont(14, weight: .medium)
                        .foregroundStyle(AGYTheme.textSecondary)
                        .frame(width: 30, height: 30)
                }
                .buttonStyle(.plain)
            }
            .padding(.leading, headerLeading)
            .padding(.trailing, 10)
            .holdsPlaceInPinch()

            // Indented chat rows when expanded
            if isExpanded {
                if project.chats.isEmpty {
                    HStack(spacing: 8) {
                        Text("No conversations yet")
                            .lineLimit(1)
                            .listFont(13)
                            .foregroundStyle(AGYTheme.textMuted)
                        Spacer()
                        Button {
                            let pid = project.projectId.isEmpty
                                ? (project.name == "Global" ? "outside-of-project" : project.name)
                                : project.projectId
                            newChatRequest = NewChatSheetRequest(projectId: pid, prompt: "")
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "plus")
                                    .listFont(11, weight: .semibold)
                                Text("New chat")
                                    .keepsWidth()
                                    .listFont(12, weight: .medium)
                            }
                            .foregroundStyle(AGYTheme.accent)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4)
                            .background(AGYTheme.accent.opacity(0.14))
                            .clipShape(Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.leading, chatLeading + 4)
                    .padding(.trailing, 14)
                    .padding(.vertical, 8)
                } else {
                    let projectEntries = visibleChats.map { SectionedChatRowItem(section: "\(sectionPrefix):\(project.id)", chat: $0) }
                    ForEach(projectEntries) { entry in
                        let chat = entry.chat
                        SwipeableChatRow(
                            onTap: { openChat(chat) },
                            isSelected: isOpenInSplitLayout(chat),
                            onPin: { Task { _ = await client.pinChat(chatId: chat.id, pinned: !chat.pinned) } },
                            onArchive: { Task { _ = await client.archiveChat(chatId: chat.id) } },
                            pinTitle: chat.pinned ? "Unpin" : "Pin",
                            pinIcon: chat.pinned ? "pin.slash.fill" : "pin.fill"
                        ) {
                            flatChatRow(chat: chat, showProject: false, leadingIndent: chatLeading)
                        }
                    }

                    if hasCollapsibleOverflow {
                        Button {
                            withAnimation(.easeOut(duration: 0.15)) {
                                if isFullyExpanded {
                                    fullyExpandedProjects.remove(project.id)
                                } else {
                                    fullyExpandedProjects.insert(project.id)
                                }
                            }
                        } label: {
                            let expandLabel = project.displayTotalCount > project.chats.count
                                ? "Show \(project.chats.count) recent of \(project.displayTotalCount)"
                                : "See all (\(project.chats.count))"
                            Text(isFullyExpanded ? "Collapse" : expandLabel)
                                .lineLimit(1)
                                .listFont(12)
                                .foregroundStyle(AGYTheme.textMuted)
                                .padding(.leading, chatLeading + 4)
                                .padding(.vertical, 7)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            Rectangle()
                .fill(AGYTheme.divider)
                .frame(height: 1)
                .padding(.leading, headerLeading)
        }
    }

    @ViewBuilder
    private var projectsEngineFilterStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                let allSelected = (activeEngineFilter == nil)
                Button {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    withAnimation(.easeInOut(duration: 0.15)) {
                        activeEngineFilter = nil
                    }
                } label: {
                    Text("All Engines")
                        .listFont(11.5, weight: allSelected ? .bold : .medium)
                        .foregroundStyle(allSelected ? Color.black : AGYTheme.textSecondary)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(allSelected ? AGYTheme.accent : AGYTheme.surface)
                        .overlay(Capsule().stroke(allSelected ? Color.clear : AGYTheme.border, lineWidth: 1))
                        .clipShape(Capsule())
                }
                .buttonStyle(.plain)

                let agySelected = (activeEngineFilter == .antigravity)
                Button {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    withAnimation(.easeInOut(duration: 0.15)) {
                        activeEngineFilter = agySelected ? nil : .antigravity
                    }
                } label: {
                    Text("Antigravity")
                        .listFont(11.5, weight: agySelected ? .bold : .medium)
                        .foregroundStyle(agySelected ? Color.black : AGYTheme.textSecondary)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(agySelected ? AGYTheme.accent : AGYTheme.surface)
                        .overlay(Capsule().stroke(agySelected ? Color.clear : AGYTheme.border, lineWidth: 1))
                        .clipShape(Capsule())
                }
                .buttonStyle(.plain)

                let claudeSelected = (activeEngineFilter == .claudeCode)
                Button {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    withAnimation(.easeInOut(duration: 0.15)) {
                        activeEngineFilter = claudeSelected ? nil : .claudeCode
                    }
                } label: {
                    Text("Claude Code")
                        .listFont(11.5, weight: claudeSelected ? .bold : .medium)
                        .foregroundStyle(claudeSelected ? Color.black : claudeBrandAccent)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(claudeSelected ? claudeBrandAccent : claudeBrandAccent.opacity(0.10))
                        .overlay(Capsule().stroke(claudeSelected ? Color.clear : claudeBrandAccent.opacity(0.38), lineWidth: 1))
                        .clipShape(Capsule())
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 14)
            .padding(.top, 9)
            .padding(.bottom, 3)
        }
    }

    @ViewBuilder
    private var activeLabelFilterStrip: some View {
        let labeledList = allLabeledChats
        let colorCounts: [(tag: ChatColorTag, count: Int)] = ChatColorTag.allCases.compactMap { tag in
            let count = labeledList.filter { $0.resolvedColorTag == tag }.count
            if count > 0 || activeLabelFilter == .color(tag) {
                return (tag, count)
            }
            return nil
        }

        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                let allSelected = (activeLabelFilter == .all && activeEngineFilter == nil)
                Button {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    withAnimation(.easeInOut(duration: 0.15)) {
                        activeLabelFilter = .all
                        activeEngineFilter = nil
                    }
                } label: {
                    Text("All")
                        .listFont(11.5, weight: allSelected ? .bold : .medium)
                        .foregroundStyle(allSelected ? Color.black : AGYTheme.textSecondary)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(allSelected ? AGYTheme.accent : AGYTheme.surface)
                        .overlay(Capsule().stroke(allSelected ? Color.clear : AGYTheme.border, lineWidth: 1))
                        .clipShape(Capsule())
                }
                .buttonStyle(.plain)

                let agySelected = (activeEngineFilter == .antigravity)
                Button {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    withAnimation(.easeInOut(duration: 0.15)) {
                        activeEngineFilter = agySelected ? nil : .antigravity
                    }
                } label: {
                    Text("AGY")
                        .listFont(11.5, weight: agySelected ? .bold : .medium)
                        .foregroundStyle(agySelected ? Color.black : AGYTheme.textSecondary)
                        .padding(.horizontal, 9.5)
                        .padding(.vertical, 5)
                        .background(agySelected ? AGYTheme.accent : AGYTheme.surface)
                        .overlay(Capsule().stroke(agySelected ? Color.clear : AGYTheme.border, lineWidth: 1))
                        .clipShape(Capsule())
                }
                .buttonStyle(.plain)

                let claudeSelected = (activeEngineFilter == .claudeCode)
                Button {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    withAnimation(.easeInOut(duration: 0.15)) {
                        activeEngineFilter = claudeSelected ? nil : .claudeCode
                    }
                } label: {
                    Text("Claude")
                        .listFont(11.5, weight: claudeSelected ? .bold : .medium)
                        .foregroundStyle(claudeSelected ? Color.black : claudeBrandAccent)
                        .padding(.horizontal, 9.5)
                        .padding(.vertical, 5)
                        .background(claudeSelected ? claudeBrandAccent : claudeBrandAccent.opacity(0.10))
                        .overlay(Capsule().stroke(claudeSelected ? Color.clear : claudeBrandAccent.opacity(0.38), lineWidth: 1))
                        .clipShape(Capsule())
                }
                .buttonStyle(.plain)

                let anyLabeledSelected = (activeLabelFilter == .anyLabel)
                Button {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    withAnimation(.easeInOut(duration: 0.15)) {
                        activeLabelFilter = anyLabeledSelected ? .all : .anyLabel
                    }
                } label: {
                    HStack(spacing: 4.5) {
                        Image(systemName: "tag.fill")
                            .listFont(9.5, weight: .semibold)
                        Text("Labeled (\(labeledList.count))")
                            .listFont(11.5, weight: anyLabeledSelected ? .bold : .medium)
                    }
                    .foregroundStyle(anyLabeledSelected ? Color.black : AGYTheme.textSecondary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(anyLabeledSelected ? AGYTheme.accent : AGYTheme.surface)
                    .overlay(Capsule().stroke(anyLabeledSelected ? Color.clear : AGYTheme.border, lineWidth: 1))
                    .clipShape(Capsule())
                }
                .buttonStyle(.plain)

                ForEach(colorCounts, id: \.tag.id) { pair in
                    let isSelected = (activeLabelFilter == .color(pair.tag))
                    Button {
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        withAnimation(.easeInOut(duration: 0.15)) {
                            activeLabelFilter = isSelected ? .all : .color(pair.tag)
                        }
                    } label: {
                        HStack(spacing: 5) {
                            Circle()
                                .fill(pair.tag.color)
                                .frame(width: 7.5, height: 7.5)
                            Text("\(pair.tag.label) (\(pair.count))")
                                .listFont(11.5, weight: isSelected ? .bold : .medium)
                        }
                        .foregroundStyle(isSelected ? AGYTheme.textPrimary : AGYTheme.textSecondary)
                        .padding(.horizontal, 9.5)
                        .padding(.vertical, 5)
                        .background(isSelected ? pair.tag.color.opacity(0.24) : AGYTheme.surface)
                        .overlay(
                            Capsule().stroke(
                                isSelected ? pair.tag.color.opacity(0.88) : AGYTheme.border,
                                lineWidth: 1
                            )
                        )
                        .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, 9)
            .padding(.bottom, 3)
        }
    }

    @ViewBuilder
    private var savedDraftNotesSectionView: some View {
        let newChatDrafts = client.unsentNewChatDrafts()
        if !newChatDrafts.isEmpty && searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            Text("Saved Draft Notes (\(newChatDrafts.count))")
                .listFont(11.5, weight: .semibold)
                .foregroundStyle(.orange.opacity(0.92))
                .padding(.horizontal, 16)
                .padding(.top, 10)
                .padding(.bottom, 4)

            ForEach(newChatDrafts) { item in
                HStack(spacing: 10) {
                    Image(systemName: "note.text")
                        .listFont(14, weight: .semibold)
                        .foregroundStyle(.orange)
                        .frame(width: 24)

                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(item.projectName)
                                .lineLimit(1)
                                .listFont(11, weight: .semibold)
                                .foregroundStyle(.orange)
                            Text("Unsent draft")
                                .lineLimit(1)
                                .listFont(10.5, weight: .medium)
                                .foregroundStyle(AGYTheme.textMuted)
                            if item.attachmentCount > 0 {
                                Text("· 📎 \(item.attachmentCount)")
                                    .keepsWidth()
                                    .listFont(10.5, weight: .medium)
                                    .foregroundStyle(AGYTheme.textSecondary)
                            }
                        }
                        Text(item.snippet)
                            .listFont(13.5)
                            .foregroundStyle(AGYTheme.textPrimary)
                            .listSummaryLines()
                    }

                    Spacer(minLength: 6)

                    Button {
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        client.clearDraft(for: item.key)
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .listFont(15)
                            .foregroundStyle(AGYTheme.textMuted)
                            .frame(width: 28, height: 28)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Discard draft note")
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 9)
                .background(Color.orange.opacity(0.07))
                .contentShape(Rectangle())
                .onTapGesture {
                    newChatRequest = NewChatSheetRequest(projectId: item.projectId, prompt: "")
                }

                Rectangle()
                    .fill(AGYTheme.divider)
                    .frame(height: 1)
                    .padding(.leading, 16)
            }
        }
    }

    @ViewBuilder
    private var activeLabeledSectionContentView: some View {
        let visibleLabeled = filteredLabeledChats
        let headerTitle: String = {
            switch activeLabelFilter {
            case .all, .anyLabel:
                return "Labeled (\(visibleLabeled.count))"
            case .color(let tag):
                return "\(tag.label) (\(visibleLabeled.count))"
            }
        }()

        HStack(spacing: 6) {
            if case .color(let tag) = activeLabelFilter {
                Circle()
                    .fill(tag.color)
                    .frame(width: 8, height: 8)
            } else {
                Image(systemName: "tag.fill")
                    .listFont(10.5, weight: .semibold)
                    .foregroundStyle(AGYTheme.accent)
            }
            Text(headerTitle)
                .lineLimit(1)
                .listFont(12, weight: .semibold)
                .foregroundStyle(AGYTheme.textSecondary)

            Spacer()

            Button {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                withAnimation(.easeInOut(duration: 0.15)) {
                    activeLabelFilter = .all
                }
            } label: {
                Text("Show all")
                    .keepsWidth()
                    .listFont(11, weight: .semibold)
                    .foregroundStyle(AGYTheme.accent)
                    .padding(.horizontal, 8.5)
                    .padding(.vertical, 3.5)
                    .background(AGYTheme.surface)
                    .overlay(Capsule().stroke(AGYTheme.border, lineWidth: 1))
                    .clipShape(Capsule())
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 16)
        .padding(.top, 10)
        .padding(.bottom, 4)
        .contentShape(Rectangle())
        .onTapGesture {
            if showSearch { closeSearch() }
        }

        if visibleLabeled.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Image(systemName: "tag")
                        .listFont(14, weight: .semibold)
                        .foregroundStyle(AGYTheme.textMuted)
                    Text(
                        {
                            if case .color(let tag) = activeLabelFilter {
                                return "No chats with \(tag.label) label"
                            }
                            return searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                ? "No color-labeled chats yet"
                                : "No labeled chats match your search"
                        }()
                    )
                    .listFont(13.5, weight: .medium)
                    .foregroundStyle(AGYTheme.textSecondary)
                }

                if searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                   activeLabelFilter == .anyLabel {
                    Text("Long-press any chat row or tap the color dot inside a chat to tag it.")
                        .listFont(12)
                        .foregroundStyle(AGYTheme.textMuted)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16)
            .padding(.vertical, 14)
        } else {
            let sectionName = "active-labeled-\(activeLabelFilter.sectionKey)"
            let labeledEntries = visibleLabeled.map {
                SectionedChatRowItem(section: sectionName, chat: $0)
            }
            ForEach(labeledEntries) { entry in
                let chat = entry.chat
                SwipeableChatRow(
                    onTap: { openChat(chat) },
                    isSelected: isOpenInSplitLayout(chat),
                    onPin: { Task { _ = await client.pinChat(chatId: chat.id, pinned: !chat.pinned) } },
                    onArchive: { Task { _ = await client.archiveChat(chatId: chat.id) } },
                    pinTitle: chat.pinned ? "Unpin" : "Pin",
                    pinIcon: chat.pinned ? "pin.slash.fill" : "pin.fill"
                ) {
                    flatChatRow(chat: chat, showProject: true)
                }

                Rectangle()
                    .fill(AGYTheme.divider)
                    .frame(height: 1)
                    .padding(.leading, 16)
            }
        }
    }

    private func flatChatRow(
        chat: WatchChatItem,
        showProject: Bool,
        leadingIndent: CGFloat? = nil,
        showPinBadge: Bool = true
    ) -> some View {
        let unsentCount = client.failedOutboxCount(for: chat.id)
        let draftBadge = client.draftBadgeLabel(for: chat.id)
        let hasDraft = (draftBadge != nil)
        let isDone = client.isChatDone(chat.id)
        let resolvedLeading = leadingIndent ?? (showProject ? 16 : 32)
        let summary = chat.displaySummary
        let actionNeeded = chat.displayActionNeeded
        let distinctSummary: String? = {
            guard let s = summary,
                  s.caseInsensitiveCompare(chat.title.trimmingCharacters(in: .whitespacesAndNewlines)) != .orderedSame else {
                return nil
            }
            return s
        }()
        let hasCompletedCallout = chat.isCompleted && (distinctSummary != nil || actionNeeded != nil)
        let hasIdlePreview = chat.isIdle && !hasDraft && ((!isDone && actionNeeded != nil) || distinctSummary != nil)
        let rowVisualIdentity = "\(chat.resolvedEngine.rawValue)|\(chat.id)|\(chat.phase)|\(chat.title)|\(chat.currentAction)|\(distinctSummary ?? "")|\(actionNeeded ?? "")|\(chat.activeSubagents)|\(chat.lastModifiedAt)|\(chat.pinned)|\(chat.colorTag ?? "")|\(isDone)|\(chat.errorText ?? "")|\(unsentCount)|\(draftBadge ?? "")"

        return HStack(alignment: hasCompletedCallout ? .top : .center, spacing: 8) {
            if chat.isLiveActive || chat.isCompleted {
                Circle()
                    .fill(chat.hasError ? Color.red : phaseColor(chat.phase))
                    .frame(width: 6, height: 6)
                    .padding(.top, hasCompletedCallout ? 6 : 0)
            }

            VStack(alignment: .leading, spacing: hasCompletedCallout ? 4 : 2.5) {
                HStack(spacing: 5) {
                    if let tag = chat.resolvedColorTag {
                        Circle()
                            .fill(tag.color)
                            .frame(width: 8, height: 8)
                    }
                    if showPinBadge && chat.pinned {
                        Image(systemName: "pin.fill")
                            .listFont(10, weight: .semibold)
                            .foregroundStyle(Color(red: 0.95, green: 0.62, blue: 0.16))
                    }
                    if isDone {
                        Image(systemName: "checkmark.circle.fill")
                            .listFont(10.5, weight: .semibold)
                            .foregroundStyle(Color.green.opacity(0.85))
                    }
                    if !showProject {
                        EngineBadge(engine: chat.resolvedEngine)
                    }
                    Text(chat.title)
                        .listFont(14, weight: chat.isCompleted ? .semibold : .regular)
                        .foregroundStyle(AGYTheme.textPrimary)
                        .lineLimit(1)

                    Spacer(minLength: 6)

                    if unsentCount > 0 {
                        HStack(spacing: 4) {
                            Image(systemName: "exclamationmark.circle.fill")
                                .listFont(10, weight: .bold)
                            Text(unsentCount > 1 ? "Unsent (\(unsentCount))" : "Unsent")
                                .keepsWidth()
                                .listFont(10, weight: .bold)
                        }
                        .foregroundStyle(.red)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2.5)
                        .background(Color.red.opacity(0.16))
                        .overlay(Capsule().stroke(Color.red.opacity(0.45), lineWidth: 1))
                        .clipShape(Capsule())
                    } else if chat.hasError {
                        Button {
                            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                            Task { _ = await client.retryChat(chatId: chat.id, projectId: chat.projectId) }
                        } label: {
                            HStack(spacing: 3.5) {
                                Image(systemName: "arrow.clockwise")
                                    .listFont(9.5, weight: .bold)
                                Text("Retry")
                                    .keepsWidth()
                                    .listFont(10.5, weight: .bold)
                            }
                            .foregroundStyle(.red)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(Color.red.opacity(0.16))
                            .overlay(Capsule().stroke(Color.red.opacity(0.45), lineWidth: 1))
                            .clipShape(Capsule())
                        }
                        .buttonStyle(.plain)
                    } else if chat.isWaiting {
                        // Carry the age: a bare "Waiting for reply" that never changes reads as a hung row.
                        Text({
                            let age = formatRelativeTime(chat.lastModifiedAt)
                            return age.isEmpty || age == "now" ? "Waiting for reply" : "Waiting \(age)"
                        }())
                            .keepsWidth()
                            .listFont(10, weight: .bold)
                            .foregroundStyle(.orange)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2.5)
                            .background(Color.orange.opacity(0.18))
                            .overlay(Capsule().stroke(Color.orange.opacity(0.4), lineWidth: 1))
                            .clipShape(Capsule())
                    } else {
                        Text(formatRelativeTime(chat.lastModifiedAt))
                            .keepsWidth()
                            .listFont(12)
                            .foregroundStyle(AGYTheme.textMuted)
                    }
                }

                if showProject || chat.isLiveActive || chat.isCompleted || hasDraft {
                    HStack(spacing: 5) {
                        if showProject {
                            Text(chat.projectName)
                                .lineLimit(1)
                                .listFont(11, weight: .medium)
                                .foregroundStyle(phaseColor(chat.phase))
                            EngineBadge(engine: chat.resolvedEngine)
                        }
                        if let badge = draftBadge, unsentCount == 0 {
                            Text(badge)
                                .lineLimit(1)
                                .listFont(11, weight: .medium)
                                .foregroundStyle(.orange)
                        } else if chat.isLiveActive {
                            Text(chat.phaseLabel)
                                .listFont(11, weight: chat.hasError ? .medium : .regular)
                                .foregroundStyle(chat.hasError ? Color(red: 0.98, green: 0.45, blue: 0.45) : AGYTheme.textSecondary)
                                .lineLimit(1)
                            if chat.activeSubagents > 0 {
                                Text("+\(chat.activeSubagents)")
                                    .keepsWidth()
                                    .listFont(9.5, weight: .bold, design: .rounded)
                                    .foregroundStyle(Color.purple)
                                    .padding(.horizontal, 4.5)
                                    .padding(.vertical, 1)
                                    .background(Color.purple.opacity(0.18))
                                    .clipShape(Capsule())
                            }
                        } else if chat.isCompleted {
                            Text("Done ✓")
                                .listFont(11, weight: .semibold)
                                .foregroundStyle(Color.green.opacity(0.92))
                                .lineLimit(1)
                            if actionNeeded != nil {
                                Text("· Action needed")
                                    .listFont(11, weight: .semibold)
                                    .foregroundStyle(Color.orange)
                                    .lineLimit(1)
                            }
                        }
                    }
                }

                if hasCompletedCallout {
                    VStack(alignment: .leading, spacing: 4) {
                        if let sum = distinctSummary {
                            HStack(alignment: .firstTextBaseline, spacing: 5) {
                                Text("TL;DR")
                                    .keepsWidth()
                                    .listFont(9.5, weight: .heavy, design: .rounded)
                                    .foregroundStyle(Color(red: 0.24, green: 0.88, blue: 0.54))
                                Text(sum)
                                    .listFont(12.5, weight: .regular)
                                    .foregroundStyle(AGYTheme.textPrimary.opacity(0.92))
                                    .listSummaryLines()
                            }
                        }
                        if let act = actionNeeded {
                            HStack(alignment: .firstTextBaseline, spacing: 4.5) {
                                Image(systemName: "bolt.fill")
                                    .listFont(9.5, weight: .bold)
                                    .foregroundStyle(Color.orange)
                                Text(act)
                                    .listFont(12, weight: .medium)
                                    .foregroundStyle(Color(red: 1.0, green: 0.84, blue: 0.60))
                                    .lineLimit(1)
                            }
                        }
                    }
                    .padding(.horizontal, 8.5)
                    .padding(.vertical, 5.5)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.green.opacity(0.08))
                    .overlay(alignment: .leading) {
                        RoundedRectangle(cornerRadius: 1.5)
                            .fill(actionNeeded != nil && distinctSummary == nil ? Color.orange : Color(red: 0.24, green: 0.86, blue: 0.54))
                            .frame(width: 2.5)
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                } else if hasIdlePreview {
                    if !isDone, let act = actionNeeded {
                        HStack(spacing: 4) {
                            Image(systemName: "bolt.fill")
                                .listFont(9.5, weight: .semibold)
                            Text(act)
                                .listFont(12, weight: .medium)
                                .lineLimit(1)
                        }
                        .foregroundStyle(Color.orange.opacity(0.92))
                    } else if let sum = distinctSummary {
                        Text(sum)
                            .listFont(12)
                            .foregroundStyle(AGYTheme.textSecondary)
                            .lineLimit(1)
                    }
                }
            }
        }
        .padding(.leading, resolvedLeading)
        .padding(.trailing, 16)
        .padding(.vertical, 8)
        .background {
            if let tag = chat.resolvedColorTag {
                LinearGradient(
                    colors: [tag.color.opacity(0.15), .clear],
                    startPoint: .leading,
                    endPoint: .center
                )
            }
        }
        .overlay(alignment: .leading) {
            if let tag = chat.resolvedColorTag {
                Rectangle()
                    .fill(tag.color)
                    .frame(width: 3)
            }
        }
        .contentShape(Rectangle())
        .contextMenu {
            if supportsMultipleWindows {
                Button {
                    openChatInNewWindow(chat)
                } label: {
                    Label("Open in New Window", systemImage: "macwindow.badge.plus")
                }
            }
            Button {
                markChatDoneWithUndo(chat, done: !isDone)
            } label: {
                Label(
                    isDone ? "Unmark Done" : "Mark as Done",
                    systemImage: isDone ? "arrow.uturn.backward.circle" : "checkmark.circle"
                )
            }
            Menu("Color Tag") {
                ForEach(ChatColorTag.allCases) { tag in
                    Button {
                        let next = (chat.resolvedColorTag == tag) ? nil : tag.rawValue
                        Task { _ = await client.setChatColor(chatId: chat.id, color: next) }
                    } label: {
                        Label {
                            Text(chat.resolvedColorTag == tag ? "\(tag.label) ✓" : tag.label)
                        } icon: {
                            Image(uiImage: tag.menuDotImage())
                        }
                    }
                }
                if chat.resolvedColorTag != nil {
                    Divider()
                    Button(role: .destructive) {
                        Task { _ = await client.setChatColor(chatId: chat.id, color: nil) }
                    } label: {
                        Label("Clear Color", systemImage: "xmark.circle")
                    }
                }
            }
            Button {
                Task { _ = await client.pinChat(chatId: chat.id, pinned: !chat.pinned) }
            } label: {
                Label(chat.pinned ? "Unpin" : "Pin", systemImage: chat.pinned ? "pin.slash" : "pin")
            }
            Button {
                handoffFromRow(chat)
            } label: {
                Label(
                    "Continue in \(chat.resolvedEngine.opposite.label)",
                    systemImage: "arrow.triangle.2.circlepath"
                )
            }
            if chat.hasError {
                Button {
                    Task { _ = await client.retryChat(chatId: chat.id, projectId: chat.projectId) }
                } label: {
                    Label("Retry", systemImage: "arrow.clockwise")
                }
            }
        }
        .id(rowVisualIdentity)
    }

    private func phaseColor(_ phase: String) -> Color {
        switch phase {
        case "waitingForUser": return .orange
        case "running":        return AGYTheme.accent
        case "completed":      return .green
        case "backgroundTask": return .purple
        default:               return AGYTheme.textMuted
        }
    }
}

// MARK: - New Chat Sheet (Choose Project or Global)

struct SlashCommandPopupView: View {
    let commands: [WatchSlashCommand]
    let onSelect: (WatchSlashCommand) -> Void

    var body: some View {
        ScrollView(.vertical, showsIndicators: true) {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(Array(commands.enumerated()), id: \.element.id) { idx, cmd in
                    Button {
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        onSelect(cmd)
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: cmd.sfSymbolName)
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(cmd.category == "command" ? AGYTheme.accent : AGYTheme.textSecondary)
                                .frame(width: 18, alignment: .center)

                            Text(cmd.name)
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(AGYTheme.textPrimary)
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)

                            Text(cmd.description)
                                .font(.system(size: 12))
                                .foregroundStyle(AGYTheme.textSecondary)
                                .lineLimit(1)
                                .truncationMode(.tail)

                            Spacer(minLength: 4)

                            if let src = cmd.source, !src.isEmpty {
                                Text(src)
                                    .font(.system(size: 10.5, weight: .medium))
                                    .foregroundStyle(AGYTheme.textMuted)
                                    .lineLimit(1)
                            }
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 9)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    if idx < commands.count - 1 {
                        Divider()
                            .background(AGYTheme.border.opacity(0.45))
                            .padding(.leading, 40)
                    }
                }
            }
            .padding(.vertical, 4)
        }
        .frame(maxHeight: min(CGFloat(commands.count) * 38 + 10, 240))
        .background(AGYTheme.surfaceElevated)
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(AGYTheme.border, lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .shadow(color: Color.black.opacity(0.45), radius: 12, x: 0, y: -4)
    }
}

struct SelectedSlashCommandChipView: View {
    let command: WatchSlashCommand
    let onClear: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: command.sfSymbolName)
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(AGYTheme.accent)

            Text("/\(command.name)")
                .font(.system(size: 12.5, weight: .bold, design: .monospaced))
                .foregroundStyle(AGYTheme.accent)
                .fixedSize(horizontal: true, vertical: false)

            if !command.description.isEmpty {
                Text(command.description)
                    .font(.system(size: 11.5))
                    .foregroundStyle(AGYTheme.textSecondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }

            Spacer(minLength: 4)

            Button {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                onClear()
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 14))
                    .foregroundStyle(AGYTheme.textSecondary)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(AGYTheme.accent.opacity(0.12))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(AGYTheme.accent.opacity(0.42), lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }
}

private let validSlashQueryScalars = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_.:")

private func slashCommandFilterQuery(for text: String) -> String? {
    guard text.hasPrefix("/") else { return nil }
    let afterSlash = text.dropFirst()
    // Once the user types a space/newline or non-ASCII text, hide the command filter
    if afterSlash.contains(where: { $0.isWhitespace || $0.isNewline }) {
        return nil
    }
    if !afterSlash.unicodeScalars.allSatisfy({ validSlashQueryScalars.contains($0) }) {
        return nil
    }
    return String(afterSlash).lowercased()
}

private func filteredSlashCommands(
    text: String,
    forceShow: Bool,
    commands: [WatchSlashCommand]
) -> [WatchSlashCommand] {
    if let query = slashCommandFilterQuery(for: text) {
        if query.isEmpty { return commands }
        return commands.filter {
            $0.name.lowercased().contains(query) || $0.description.lowercased().contains(query)
        }
    }
    if forceShow {
        return commands
    }
    return []
}

/// Strips only an active ASCII `/query` filter prefix (or an existing `/knownCmd ` prefix) when a command chip is chosen,
/// never erasing any prompt text the user has already written (including Cyrillic or multi-word text).
private func stripSlashFilterPrefix(from currentText: String, commands: [WatchSlashCommand]) -> String {
    guard currentText.hasPrefix("/") else { return currentText }
    let afterSlash = currentText.dropFirst()
    if afterSlash.isEmpty { return "" }

    // Pure ASCII filter token with no spaces (e.g. "/go") -> clear the filter token
    if !afterSlash.contains(where: { $0.isWhitespace || $0.isNewline }),
       afterSlash.unicodeScalars.allSatisfy({ validSlashQueryScalars.contains($0) }) {
        return ""
    }

    // Leading "/knownCommand rest" -> replace the old command while keeping `rest` intact
    if let spaceIdx = afterSlash.firstIndex(where: { $0.isWhitespace || $0.isNewline }) {
        let token = String(afterSlash[..<spaceIdx]).lowercased()
        if commands.contains(where: { $0.name.lowercased() == token }) {
            return String(afterSlash[spaceIdx...]).drop(while: { $0 == " " || $0 == "\t" }).description
        }
    }

    // Accidental leading "/" immediately before non-ASCII text -> keep all words intact
    if let first = afterSlash.first, !first.isASCII {
        return String(afterSlash)
    }

    return currentText
}

/// Detects when `text` begins with `/command ` (matching a known command followed by whitespace)
/// so typing `/goal ` on the keyboard automatically promotes `/goal` into a protected command chip.
private func extractTypedSlashCommand(
    from text: String,
    commands: [WatchSlashCommand],
    requireTrailingWhitespace: Bool
) -> (command: WatchSlashCommand, remainder: String)? {
    guard text.hasPrefix("/") else { return nil }
    let afterSlash = text.dropFirst()
    guard !afterSlash.isEmpty else { return nil }

    if let wsIdx = afterSlash.firstIndex(where: { $0.isWhitespace || $0.isNewline }) {
        let token = String(afterSlash[..<wsIdx]).lowercased()
        guard let matched = commands.first(where: { $0.name.lowercased() == token }) else { return nil }
        let remainder = String(afterSlash[wsIdx...]).drop(while: { $0 == " " || $0 == "\t" })
        return (matched, String(remainder))
    } else if !requireTrailingWhitespace {
        let token = String(afterSlash).lowercased()
        if let matched = commands.first(where: { $0.name.lowercased() == token }) {
            return (matched, "")
        }
    }
    return nil
}

private func composePromptWithSlashCommand(_ cmd: WatchSlashCommand?, text: String) -> String {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let cmd else { return trimmed }
    if trimmed.isEmpty {
        return "/\(cmd.name)"
    }
    let lower = trimmed.lowercased()
    let target = "/\(cmd.name.lowercased())"
    if lower == target || lower.hasPrefix(target + " ") {
        return trimmed
    }
    return "/\(cmd.name) \(trimmed)"
}

/// Half height like `.medium`, but never shorter than the whole composer while the window has room for it.
private struct NewChatDetent: CustomPresentationDetent {
    static func height(in context: Context) -> CGFloat? {
        min(max(context.maxDetentValue * 0.5, 430), context.maxDetentValue)
    }
}

struct iOSNewChatSheet: View {
    let initialProjectId: String
    var initialPrompt: String = ""
    var isInstantLaunch: Bool = false
    /// Set by the project launcher. Its engine and model apply to this chat only.
    var launchPreset: ProjectLaunchPreset? = nil
    var onCreated: ((String) -> Void)? = nil
    var onDismissOverride: (() -> Void)? = nil

    @ObservedObject var client = iOSBridgeClient.shared
    @Environment(\.dismiss) private var dismiss
    @FocusState private var isInputFocused: Bool

    @State private var selectedProjectId: String
    @State private var selectedEngine: AgentEngine
    @State private var presetModel: String
    @State private var promptText: String
    @State private var selectedSlashCommand: WatchSlashCommand? = nil
    @State private var isCreating = false
    @State private var errorText: String?
    @State private var pendingAttachments: [PendingAttachment] = []
    @State private var showPhotoPicker = false
    @State private var selectedPhotoItems: [PhotosPickerItem] = []
    @State private var showFileImporter = false
    @State private var showCamera = false
    @State private var previewMedia: WatchMessageMedia?
    @State private var showSlashMenu = false
    @StateObject private var voiceRecorder = iOSVoiceRecorder()
    @State private var isTranscribing = false
    @State private var showMicPermissionAlert = false

    init(
        initialProjectId: String,
        initialPrompt: String = "",
        isInstantLaunch: Bool = false,
        launchPreset: ProjectLaunchPreset? = nil,
        onCreated: ((String) -> Void)? = nil,
        onDismissOverride: (() -> Void)? = nil
    ) {
        self.initialProjectId = initialProjectId
        self.initialPrompt = initialPrompt
        self.isInstantLaunch = isInstantLaunch
        self.launchPreset = launchPreset
        self.onCreated = onCreated
        self.onDismissOverride = onDismissOverride
        let resolvedProjectId = initialProjectId.isEmpty ? "outside-of-project" : initialProjectId
        _selectedProjectId = State(initialValue: resolvedProjectId)
        _selectedEngine = State(initialValue: launchPreset?.engine ?? iOSBridgeClient.shared.selectedLaunchEngine)
        _presetModel = State(initialValue: launchPreset?.model ?? "")
        _promptText = State(initialValue: initialPrompt)
    }

    private var activeCommands: [WatchSlashCommand] {
        client.slashCommands(for: selectedEngine)
    }

    private var engineAccent: Color {
        selectedEngine == .claudeCode ? claudeBrandAccent : AGYTheme.accent
    }

    private var matchingSlashCommands: [WatchSlashCommand] {
        filteredSlashCommands(text: promptText, forceShow: showSlashMenu, commands: activeCommands)
    }

    private struct ProjectOption: Identifiable, Hashable {
        let id: String
        let name: String
        let isGlobal: Bool
    }

    private var projectOptions: [ProjectOption] {
        var list: [ProjectOption] = [
            ProjectOption(id: "outside-of-project", name: "Global", isGlobal: true)
        ]
        var seen = Set(["outside-of-project", "Global", ""])
        for p in client.projects {
            let pid = p.projectId.isEmpty ? p.name : p.projectId
            if seen.contains(pid) || p.name == "Global" { continue }
            seen.insert(pid)
            list.append(ProjectOption(id: pid, name: p.name, isGlobal: false))
        }
        return list
    }

    // Scrolls with a pinned button: a short window (iPad multitasking, landscape with the keyboard up)
    // would otherwise push the top rows under the navigation bar and the button off the sheet.
    private var newChatRootStack: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                // 1-Tap Runtime Engine Switcher (Antigravity <-> Claude Code)
                engineSwitcherBar

                projectPickerSection

                newChatComposerToolbar

                newChatAttachmentsStrip

                newChatSlashCommandPopup

                newChatSelectedCommandChip

                cloudRuntimeNotice

                promptTextField

                errorTextLine
            }
            .padding(.vertical, 12)
        }
        .scrollBounceBehavior(.basedOnSize)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            submitChatButton
                .padding(.top, 8)
                .background(AGYTheme.bg)
        }
        .background(AGYTheme.bg.ignoresSafeArea())
    }

    // Staged so no single expression carries the whole new-chat modifier list.
    private var newChatWithChrome: some View {
        newChatRootStack
            .navigationTitle("New Chat")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Cancel") { closeSheet() }
                }
            }
            .onAppear {
                selectedProjectId = initialProjectId.isEmpty ? "outside-of-project" : initialProjectId
                let projectKey = iOSBridgeClient.newChatDraftKey(for: selectedProjectId)
                if !initialPrompt.isEmpty && promptText.isEmpty {
                    promptText = initialPrompt
                } else if promptText.isEmpty && pendingAttachments.isEmpty && selectedSlashCommand == nil {
                    let savedProj = client.loadChatState(for: projectKey)
                    let savedLegacy = client.loadChatState(for: "__new_chat__")
                    let saved = (!savedProj.text.isEmpty || !savedProj.attachments.isEmpty || savedProj.slashCommandName != nil)
                        ? savedProj
                        : (selectedProjectId == "outside-of-project" ? savedLegacy : savedProj)
                    promptText = saved.text
                    pendingAttachments = saved.attachments
                    if let cmdName = saved.slashCommandName {
                        selectedSlashCommand = activeCommands.first(where: { $0.name == cmdName })
                    }
                }
                if isInstantLaunch {
                    // Instant zero-delay keyboard focus on Action Button launch
                    isInputFocused = true
                    DispatchQueue.main.async {
                        if !isInputFocused {
                            isInputFocused = true
                        }
                    }
                    Task(priority: .utility) {
                        await client.fetchSlashCommands(projectId: selectedProjectId, engine: selectedEngine)
                    }
                } else {
                    Task { await client.fetchSlashCommands(projectId: selectedProjectId, engine: selectedEngine) }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
                        isInputFocused = true
                    }
                }
            }
    }

    private var newChatWithDraftSync: some View {
        newChatWithChrome
            .onChange(of: client.quickNewChatFocusTrigger) { _, _ in
                if isInstantLaunch {
                    isInputFocused = true
                }
            }
            .onChange(of: client.didRestoreDrafts) { _, restored in
                if restored && initialPrompt.isEmpty && promptText.isEmpty && pendingAttachments.isEmpty && selectedSlashCommand == nil {
                    let projectKey = iOSBridgeClient.newChatDraftKey(for: selectedProjectId)
                    let saved = client.loadChatState(for: projectKey)
                    if !saved.text.isEmpty || !saved.attachments.isEmpty || saved.slashCommandName != nil {
                        promptText = saved.text
                        pendingAttachments = saved.attachments
                        if let cmdName = saved.slashCommandName {
                            selectedSlashCommand = activeCommands.first(where: { $0.name == cmdName })
                        }
                    }
                }
            }
            .onChange(of: promptText) { _, newValue in
                if selectedSlashCommand == nil,
                   let promoted = extractTypedSlashCommand(from: newValue, commands: activeCommands, requireTrailingWhitespace: true) {
                    selectedSlashCommand = promoted.command
                    promptText = promoted.remainder
                    return
                }
                let projectKey = iOSBridgeClient.newChatDraftKey(for: selectedProjectId)
                client.saveChatState(
                    chatId: projectKey,
                    projectId: selectedProjectId,
                    text: newValue,
                    slashCommandName: selectedSlashCommand?.name,
                    attachments: pendingAttachments
                )
            }
            .onChange(of: selectedSlashCommand) { _, newCmd in
                let projectKey = iOSBridgeClient.newChatDraftKey(for: selectedProjectId)
                client.saveChatState(
                    chatId: projectKey,
                    projectId: selectedProjectId,
                    text: promptText,
                    slashCommandName: newCmd?.name,
                    attachments: pendingAttachments
                )
            }
            .onChange(of: pendingAttachments) { _, _ in
                let projectKey = iOSBridgeClient.newChatDraftKey(for: selectedProjectId)
                client.saveChatState(
                    chatId: projectKey,
                    projectId: selectedProjectId,
                    text: promptText,
                    slashCommandName: selectedSlashCommand?.name,
                    attachments: pendingAttachments
                )
            }
            .onChange(of: selectedProjectId) { oldPid, newPid in
                // The composer travels with the project switch, so it must not stay behind
                // as a second copy on the project the user just left.
                client.clearDraft(for: iOSBridgeClient.newChatDraftKey(for: oldPid))
                let newKey = iOSBridgeClient.newChatDraftKey(for: newPid)
                let nextSaved = client.loadChatState(for: newKey)
                // Whatever is already typed or dictated follows the user to the new project:
                // only an empty composer falls back to that project's saved draft.
                if promptText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    promptText = nextSaved.text
                    selectedSlashCommand = nextSaved.slashCommandName.flatMap { name in
                        activeCommands.first(where: { $0.name == name })
                    }
                }
                if pendingAttachments.isEmpty {
                    pendingAttachments = nextSaved.attachments
                }
                client.saveChatState(
                    chatId: newKey,
                    projectId: newPid,
                    text: promptText,
                    slashCommandName: selectedSlashCommand?.name,
                    attachments: pendingAttachments,
                    immediate: true
                )
                Task { await client.fetchSlashCommands(projectId: newPid, engine: selectedEngine) }
            }
    }

    private var newChatWithPickers: some View {
        newChatWithDraftSync
            .photosPicker(isPresented: $showPhotoPicker, selection: $selectedPhotoItems, maxSelectionCount: 10, matching: .any(of: [.images, .videos]))
            .onChange(of: selectedPhotoItems) { _, newItems in
                guard !newItems.isEmpty else { return }
                Task { await loadPickedPhotos(newItems) }
            }
            .fileImporter(isPresented: $showFileImporter, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
                handleImportedFiles(result)
            }
            .fullScreenCover(isPresented: $showCamera) {
                CameraCaptureView { image in
                    if let image, let jpeg = image.jpegData(compressionQuality: 0.85) {
                        let name = "camera_\(Int(Date().timeIntervalSince1970)).jpg"
                        pendingAttachments.append(PendingAttachment(name: name, data: jpeg, thumbnail: image))
                        errorText = nil
                    }
                }
                .ignoresSafeArea()
            }
    }

    private var newChatWithTabletInput: some View {
        newChatWithPickers
            .acceptsAttachmentDrop(
                accent: engineAccent,
                onAttachment: { attachment in
                    pendingAttachments.append(attachment)
                    errorText = nil
                },
                onError: { message in
                    errorText = message
                }
            )
            .newChatSendAction(isEnabled: canSubmit && !isCreating) {
                // The instant variant is part of the main screen, the other one is a sheet itself.
                guard TabletKeyboard.modalDepth == (isInstantLaunch ? 0 : 1) else { return }
                Task { await submitNewChat() }
            }
    }

    var body: some View {
        NavigationStack {
            newChatWithTabletInput
        }
        .alert("Microphone Access Required", isPresented: $showMicPermissionAlert) {
            Button("Open Settings") {
                voiceRecorder.openAppSettings()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Enable microphone access in iPhone Settings to dictate a new task.")
        }
        .onDisappear {
            if voiceRecorder.isRecording {
                voiceRecorder.cancelRecording()
            }
        }
        .presentationDetents([.custom(NewChatDetent.self), .large])
    }

    private var engineSwitcherBar: some View {
        HStack(spacing: 4) {
            ForEach(AgentEngine.allCases) { eng in
                let isSelected = (selectedEngine == eng)
                let accent: Color = (eng == .claudeCode) ? claudeBrandAccent : AGYTheme.accent
                Button {
                    guard selectedEngine != eng else { return }
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    selectedEngine = eng
                    selectedSlashCommand = nil
                    presetModel = ""
                    Task {
                        if launchPreset == nil {
                            await client.selectDefaultEngine(eng)
                        }
                        await client.fetchSlashCommands(projectId: selectedProjectId, engine: eng)
                    }
                } label: {
                    HStack(spacing: 5.5) {
                        Image(systemName: eng == .claudeCode ? "terminal.fill" : "sparkles")
                            .font(.system(size: 11, weight: .semibold))
                        Text(eng.label)
                            .font(.system(size: 12.5, weight: isSelected ? .bold : .semibold))
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 7.5)
                    .background(
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .fill(isSelected ? accent : Color.clear)
                    )
                    .foregroundStyle(isSelected ? Color.black : AGYTheme.textSecondary)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(3)
        .background(AGYTheme.surface)
        .overlay(RoundedRectangle(cornerRadius: 11.5, style: .continuous).stroke(AGYTheme.border, lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 11.5, style: .continuous))
        .padding(.horizontal, 16)
    }

    private var projectPickerSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Project")
                .font(.caption.weight(.semibold))
                .foregroundStyle(AGYTheme.textSecondary)
                .padding(.horizontal, 16)

            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(projectOptions) { opt in
                            let isSelected = (selectedProjectId == opt.id)
                            Button {
                                selectedProjectId = opt.id
                                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                            } label: {
                                HStack(spacing: 5) {
                                    Image(systemName: opt.isGlobal ? "globe" : "folder")
                                        .font(.caption2)
                                    Text(opt.name)
                                        .font(.caption.weight(.semibold))
                                }
                                .padding(.horizontal, 11)
                                .padding(.vertical, 7)
                                .background(isSelected ? engineAccent : AGYTheme.surface)
                                .foregroundStyle(isSelected ? Color.black : AGYTheme.textPrimary)
                                .overlay(
                                    Capsule().stroke(AGYTheme.border, lineWidth: isSelected ? 0 : 1)
                                )
                                .clipShape(Capsule())
                            }
                            .id(opt.id)
                        }
                    }
                    .padding(.horizontal, 16)
                }
                .onAppear {
                    if selectedProjectId != "outside-of-project" {
                        DispatchQueue.main.async {
                            proxy.scrollTo(selectedProjectId, anchor: .center)
                        }
                    }
                }
            }
        }
    }

    private var newChatComposerToolbar: some View {
        HStack(spacing: 8) {
            Menu {
                if UIImagePickerController.isSourceTypeAvailable(.camera) {
                    Button {
                        showCamera = true
                    } label: {
                        Label("Take Photo", systemImage: "camera")
                    }
                }
                Button {
                    showPhotoPicker = true
                } label: {
                    Label("Photos / Videos (multi-select)", systemImage: "photo.on.rectangle.angled")
                }
                Button {
                    showFileImporter = true
                } label: {
                    Label("Choose Files", systemImage: "doc.badge.plus")
                }
            } label: {
                ZStack(alignment: .topTrailing) {
                    Image(systemName: "plus")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(pendingAttachments.isEmpty ? AGYTheme.textSecondary : AGYTheme.accent)
                        .frame(width: 28, height: 28)
                        .background(AGYTheme.surfaceElevated)
                        .overlay(Circle().stroke(AGYTheme.border, lineWidth: 1))
                        .clipShape(Circle())
                    if !pendingAttachments.isEmpty {
                        Text("\(pendingAttachments.count)")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(.black)
                            .frame(width: 14, height: 14)
                            .background(AGYTheme.accent)
                            .clipShape(Circle())
                            .offset(x: 4, y: -3)
                    }
                }
            }
            .disabled(isCreating)

            Button {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                if showSlashMenu || slashCommandFilterQuery(for: promptText) != nil {
                    showSlashMenu = false
                    if promptText == "/" { promptText = "" }
                } else {
                    showSlashMenu = true
                    Task { await client.fetchSlashCommands(projectId: selectedProjectId, engine: selectedEngine) }
                }
            } label: {
                let isSlashActive = showSlashMenu || selectedSlashCommand != nil || slashCommandFilterQuery(for: promptText) != nil
                Text("/")
                    .font(.system(size: 14, weight: .bold, design: .monospaced))
                    .foregroundStyle(isSlashActive ? Color.black : AGYTheme.textSecondary)
                    .frame(width: 28, height: 28)
                    .background(isSlashActive ? engineAccent : AGYTheme.surfaceElevated)
                    .overlay(Circle().stroke(AGYTheme.border, lineWidth: 1))
                    .clipShape(Circle())
            }
            .disabled(isCreating)

            Text("Model")
                .font(.caption.weight(.semibold))
                .foregroundStyle(AGYTheme.textSecondary)
            ModelPickerPill(engine: selectedEngine, chatModel: launchPreset == nil ? nil : $presetModel) { err in
                errorText = err
            }
            Spacer(minLength: 4)

            voiceDictationControls
        }
        .padding(.horizontal, 16)
    }

    @ViewBuilder
    private var newChatAttachmentsStrip: some View {
        if !pendingAttachments.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(pendingAttachments) { item in
                        HStack(spacing: 6) {
                            if let thumb = item.thumbnail {
                                Image(uiImage: thumb)
                                    .resizable()
                                    .scaledToFill()
                                    .frame(width: 26, height: 26)
                                    .clipShape(RoundedRectangle(cornerRadius: 5))
                            } else {
                                Image(systemName: "doc.fill")
                                    .font(.caption)
                                    .foregroundStyle(AGYTheme.accent)
                            }
                            VStack(alignment: .leading, spacing: 0) {
                                Text(item.name)
                                    .font(.caption2.weight(.medium))
                                    .foregroundStyle(AGYTheme.textPrimary)
                                    .lineLimit(1)
                                    .frame(maxWidth: 110, alignment: .leading)
                                Text(ByteCountFormatter.string(fromByteCount: Int64(item.data.count), countStyle: .file))
                                    .font(.system(size: 9))
                                    .foregroundStyle(AGYTheme.textSecondary)
                            }
                            Button {
                                pendingAttachments.removeAll { $0.id == item.id }
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.caption)
                                    .foregroundStyle(AGYTheme.textSecondary)
                            }
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(AGYTheme.surfaceElevated)
                        .overlay(RoundedRectangle(cornerRadius: 10).stroke(AGYTheme.border, lineWidth: 1))
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                    }
                }
                .padding(.horizontal, 16)
            }
        }
    }

    @ViewBuilder
    private var newChatSlashCommandPopup: some View {
        if !matchingSlashCommands.isEmpty {
            SlashCommandPopupView(commands: matchingSlashCommands) { cmd in
                selectedSlashCommand = cmd
                promptText = stripSlashFilterPrefix(from: promptText, commands: activeCommands)
                showSlashMenu = false
                isInputFocused = true
            }
            .padding(.horizontal, 16)
            .transition(.opacity.combined(with: .move(edge: .bottom)))
        }
    }

    @ViewBuilder
    private var newChatSelectedCommandChip: some View {
        if let cmd = selectedSlashCommand {
            SelectedSlashCommandChipView(command: cmd) {
                selectedSlashCommand = nil
            }
            .padding(.horizontal, 16)
        }
    }

    @ViewBuilder
    private var cloudRuntimeNotice: some View {
        if client.isUsingCloudFallback || (!client.isConnected && client.isCloudFallbackAllowed) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "icloud.bolt.fill")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(AGYTheme.accent)
                    .padding(.top, 1)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Launching on 24/7 Cloud Runtime (Mac Offline)")
                        .font(.system(size: 11.5, weight: .bold))
                        .foregroundStyle(AGYTheme.textPrimary)
                    Text("Paused until Mac wakes: \(client.activeUnavailableMacToolsSummary)")
                        .font(.system(size: 10.5))
                        .foregroundStyle(AGYTheme.textSecondary)
                        .lineLimit(2)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 8)
            .background(AGYTheme.accent.opacity(0.09))
            .overlay(
                RoundedRectangle(cornerRadius: 11)
                    .stroke(AGYTheme.accent.opacity(0.35), lineWidth: 1)
            )
            .clipShape(RoundedRectangle(cornerRadius: 11))
            .padding(.horizontal, 16)
        }
    }

    private var newChatPlaceholder: String {
        if let cmd = selectedSlashCommand {
            return "Message for /\(cmd.name)... (optional)"
        }
        return pendingAttachments.isEmpty ? "Write a task or /command..." : "Comment on files..."
    }

    private var promptTextField: some View {
        TextField(newChatPlaceholder, text: $promptText, axis: .vertical)
            .font(.subheadline)
            .foregroundStyle(AGYTheme.textPrimary)
            .lineLimit(4...10)
            .focused($isInputFocused)
            .onSubmit {
                guard TabletKeyboard.consumeHandledReturn() else { return }
                // The field drops its focus on its own, a moment after `onSubmit`.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                    if !isCreating { isInputFocused = true }
                }
            }
            .hardwareReturnInsertsLineBreak(into: $promptText, plainReturnSends: false)
            .padding(12)
            .background(AGYTheme.surface)
            .overlay(RoundedRectangle(cornerRadius: 14).stroke(AGYTheme.border, lineWidth: 1))
            .clipShape(RoundedRectangle(cornerRadius: 14))
            .padding(.horizontal, 16)
    }

    @ViewBuilder
    private var errorTextLine: some View {
        if let errorText {
            Text(errorText)
                .font(.caption)
                .foregroundStyle(.red)
                .padding(.horizontal, 18)
        }
    }

    private var willRunInCloud: Bool {
        client.isUsingCloudFallback || (!client.isConnected && client.isCloudFallbackAllowed)
    }

    private var submitButtonLabel: String {
        if isCreating { return "Starting..." }
        if willRunInCloud {
            return selectedEngine == .claudeCode ? "Create Cloud Claude Chat" : "Create Cloud Chat"
        }
        return selectedEngine == .claudeCode ? "Start Claude Code Chat" : "Create Chat"
    }

    private var submitChatButton: some View {
        Button {
            Task { await submitNewChat() }
        } label: {
            HStack(spacing: 8) {
                if isCreating {
                    ProgressView().tint(.black)
                } else {
                    Image(systemName: willRunInCloud ? "icloud.bolt.fill" : (selectedEngine == .claudeCode ? "terminal.fill" : "sparkles"))
                }
                Text(submitButtonLabel)
                    .font(.subheadline.weight(.bold))
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 13)
            .background(canSubmit ? engineAccent : AGYTheme.surfaceElevated)
            .foregroundStyle(canSubmit ? Color.black : AGYTheme.textMuted)
            .clipShape(RoundedRectangle(cornerRadius: 14))
        }
        .disabled(!canSubmit || isCreating)
        .padding(.horizontal, 16)
        .padding(.bottom, 12)
    }

    // Kept as its own view so the sheet body stays inside the Swift 6.1 type-checker budget.
    @ViewBuilder
    private var voiceDictationControls: some View {
        if voiceRecorder.isRecording {
            HStack(spacing: 6) {
                Button {
                    voiceRecorder.cancelRecording()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(AGYTheme.textSecondary)
                        .frame(width: 28, height: 28)
                        .background(AGYTheme.surfaceElevated)
                        .overlay(Circle().stroke(AGYTheme.border, lineWidth: 1))
                        .clipShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Discard recording")

                Button {
                    Task { await finishVoiceDictation() }
                } label: {
                    HStack(spacing: 5) {
                        Circle()
                            .fill(Color.white)
                            .frame(width: 6, height: 6)
                        Text(String(format: "%d:%02d", voiceRecorder.elapsedSeconds / 60, voiceRecorder.elapsedSeconds % 60))
                            .font(.system(size: 12, weight: .bold, design: .monospaced))
                        Image(systemName: "checkmark")
                            .font(.system(size: 11, weight: .bold))
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 10)
                    .frame(height: 30)
                    .background(Color.red)
                    .clipShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Stop recording and insert the transcript")
            }
        } else {
            Button {
                Task { await startVoiceDictation() }
            } label: {
                Group {
                    if isTranscribing {
                        ProgressView()
                            .controlSize(.mini)
                            .tint(engineAccent)
                    } else {
                        Image(systemName: "mic.fill")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(AGYTheme.textPrimary)
                    }
                }
                .frame(width: 30, height: 30)
                .background(AGYTheme.surfaceElevated)
                .overlay(Circle().stroke(AGYTheme.border, lineWidth: 1))
                .clipShape(Circle())
            }
            .buttonStyle(.plain)
            .disabled(isCreating || isTranscribing || !canDictate)
            .accessibilityLabel("Dictate the task")
        }
    }

    private var canDictate: Bool {
        client.isConnected || client.isCloudFallbackAllowed
    }

    private func startVoiceDictation() async {
        errorText = nil
        let ok = await voiceRecorder.startRecording()
        guard !ok else { return }
        errorText = voiceRecorder.errorMessage ?? "Cannot start recording"
        if voiceRecorder.permissionDenied {
            showMicPermissionAlert = true
        }
    }

    private func finishVoiceDictation() async {
        guard let audioData = voiceRecorder.stopAndReadData(), !audioData.isEmpty else {
            errorText = "Recording is empty"
            return
        }
        isTranscribing = true
        errorText = nil
        let res = await client.transcribeVoiceForNewChat(
            projectId: selectedProjectId,
            audioData: audioData,
            lang: dictationLanguage(near: promptText)
        )
        isTranscribing = false
        guard res.ok, let spoken = res.text, !spoken.isEmpty else {
            errorText = res.error ?? "Speech not recognized"
            return
        }
        let current = promptText.trimmingCharacters(in: .whitespacesAndNewlines)
        promptText = current.isEmpty ? spoken : "\(current) \(spoken)"
        isInputFocused = true
    }

    private func closeSheet() {
        if voiceRecorder.isRecording {
            voiceRecorder.cancelRecording()
        }
        isInputFocused = false
        if let onDismissOverride {
            onDismissOverride()
        } else {
            dismiss()
        }
    }

    private var canSubmit: Bool {
        selectedSlashCommand != nil || !pendingAttachments.isEmpty || !promptText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func loadPickedPhotos(_ items: [PhotosPickerItem]) async {
        defer { selectedPhotoItems = [] }
        for (idx, item) in items.enumerated() {
            let result = await preparePickedPhotoAttachment(from: item, index: idx)
            if let attachment = result.attachment {
                self.pendingAttachments.append(attachment)
                self.errorText = nil
            } else if let err = result.error {
                self.errorText = err
            }
        }
    }

    private func handleImportedFiles(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            Task.detached(priority: .userInitiated) {
                for url in urls {
                    let accessed = url.startAccessingSecurityScopedResource()
                    defer { if accessed { url.stopAccessingSecurityScopedResource() } }
                    if let data = try? Data(contentsOf: url), !data.isEmpty {
                        if data.count > 30 * 1024 * 1024 {
                            let fileName = url.lastPathComponent
                            await MainActor.run {
                                errorText = "File \"\(fileName)\" exceeds 30 MB"
                            }
                            continue
                        }
                        let thumb = makeDownsampledThumbnail(from: data, maxPixelSize: 180)
                        let fileName = url.lastPathComponent
                        await MainActor.run {
                            pendingAttachments.append(PendingAttachment(name: fileName, data: data, thumbnail: thumb))
                            errorText = nil
                        }
                    }
                }
            }
        case .failure:
            break
        }
    }

    private func finishCreating(chatId: String?, model: String?) {
        guard let chatId else { return }
        if let model { client.rememberModel(model, forChat: chatId) }
        onCreated?(chatId)
    }

    private func submitNewChat() async {
        isCreating = true
        errorText = nil
        let trimmedText = composePromptWithSlashCommand(selectedSlashCommand, text: promptText)
        let model = presetModel.isEmpty ? nil : presetModel
        var createdChatId: String?

        if !pendingAttachments.isEmpty {
            var allOK = true
            var lastErr: String?
            for (idx, item) in pendingAttachments.enumerated() {
                let isFirst = (idx == 0)
                let isLast = (idx == pendingAttachments.count - 1)
                let res = await client.uploadFileToNewChat(
                    projectId: selectedProjectId,
                    fileData: item.data,
                    filename: item.name,
                    caption: isLast ? trimmedText : "",
                    autoSend: isLast,
                    resetNewChat: isFirst,
                    model: model,
                    engine: selectedEngine
                )
                createdChatId = res.chatId ?? createdChatId
                if !res.ok {
                    allOK = false
                    lastErr = res.error
                    break
                }
            }
            isCreating = false
            if allOK {
                let projectKey = iOSBridgeClient.newChatDraftKey(for: selectedProjectId)
                selectedSlashCommand = nil
                promptText = ""
                pendingAttachments = []
                client.clearDraft(for: projectKey)
                client.clearDraft(for: "__new_chat__")
                closeSheet()
                finishCreating(chatId: createdChatId, model: model)
            } else {
                errorText = lastErr ?? "Failed to upload files"
            }
        } else {
            let res = await client.createChat(projectId: selectedProjectId, text: trimmedText, model: model, engine: selectedEngine)
            isCreating = false
            createdChatId = res.chatId
            if res.ok {
                let projectKey = iOSBridgeClient.newChatDraftKey(for: selectedProjectId)
                selectedSlashCommand = nil
                promptText = ""
                pendingAttachments = []
                client.clearDraft(for: projectKey)
                client.clearDraft(for: "__new_chat__")
                closeSheet()
                finishCreating(chatId: createdChatId, model: model)
            } else {
                errorText = res.error ?? "Failed to create chat"
            }
        }
    }
}

// MARK: - Single Project Full Chats Screen

struct iOSProjectChatsView: View {
    let project: WatchProjectGroup
    @ObservedObject var client = iOSBridgeClient.shared
    @State private var showNewChat = false
    @State private var selectedChat: WatchChatItem?

    private var liveProject: WatchProjectGroup {
        client.projects.first(where: { $0.id == project.id || $0.name == project.name }) ?? project
    }

    var body: some View {
        ZStack {
            AGYTheme.bg.ignoresSafeArea()
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(liveProject.chats) { chat in
                        SwipeableChatRow(
                            onTap: {
                                let latest = client.chat(byId: chat.id) ?? chat
                                if chat.isCompleted || latest.isCompleted {
                                    client.markCompletedAsSeenLocally(chatId: chat.id)
                                }
                                selectedChat = client.chat(byId: chat.id) ?? latest
                            },
                            onPin: { Task { _ = await client.pinChat(chatId: chat.id, pinned: !chat.pinned) } },
                            onArchive: { Task { _ = await client.archiveChat(chatId: chat.id) } },
                            pinTitle: chat.pinned ? "Unpin" : "Pin",
                            pinIcon: chat.pinned ? "pin.slash.fill" : "pin.fill"
                        ) {
                            HStack(spacing: 8) {
                                if chat.isLiveActive || chat.isCompleted || chat.hasError {
                                    Circle()
                                        .fill(
                                            chat.hasError ? Color(red: 0.96, green: 0.36, blue: 0.36) :
                                            (chat.isWaiting ? Color.orange :
                                            (chat.isRunning ? AGYTheme.accent :
                                            (chat.isBackgroundTask ? Color.purple : Color.green)))
                                        )
                                        .frame(width: 6, height: 6)
                                }
                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 5) {
                                        if let tag = chat.resolvedColorTag {
                                            Circle()
                                                .fill(tag.color)
                                                .frame(width: 8, height: 8)
                                        }
                                        if chat.pinned {
                                            Image(systemName: "pin.fill")
                                                .font(.system(size: 10, weight: .semibold))
                                                .foregroundStyle(Color(red: 0.95, green: 0.62, blue: 0.16))
                                        }
                                        EngineBadge(engine: chat.resolvedEngine)
                                        Text(chat.title)
                                            .font(.system(size: 14))
                                            .foregroundStyle(AGYTheme.textPrimary)
                                            .lineLimit(1)
                                    }
                                    if chat.isLiveActive || chat.isCompleted || chat.hasError {
                                        HStack(spacing: 5) {
                                            Text(chat.phaseLabel)
                                                .font(.system(size: 11, weight: (chat.isCompleted || chat.hasError) ? .medium : .regular))
                                                .foregroundStyle(
                                                    chat.hasError
                                                        ? Color(red: 0.96, green: 0.36, blue: 0.36)
                                                        : (chat.isCompleted ? Color.green.opacity(0.88) : AGYTheme.textSecondary)
                                                )
                                                .lineLimit(1)
                                            if chat.activeSubagents > 0 {
                                                Text("+\(chat.activeSubagents)")
                                                    .font(.system(size: 9.5, weight: .bold, design: .rounded))
                                                    .foregroundStyle(Color.purple)
                                                    .padding(.horizontal, 4.5)
                                                    .padding(.vertical, 1)
                                                    .background(Color.purple.opacity(0.18))
                                                    .clipShape(Capsule())
                                            }
                                        }
                                    }
                                }
                                Spacer()
                                if chat.hasError {
                                    Button {
                                        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                                        Task { _ = await client.retryChat(chatId: chat.id, projectId: chat.projectId) }
                                    } label: {
                                        HStack(spacing: 3.5) {
                                            Image(systemName: "arrow.clockwise")
                                                .font(.system(size: 9.5, weight: .bold))
                                            Text("Retry")
                                                .font(.system(size: 10.5, weight: .bold))
                                        }
                                        .foregroundStyle(.white)
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 4)
                                        .background(Color(red: 0.92, green: 0.28, blue: 0.28))
                                        .clipShape(Capsule())
                                    }
                                    .buttonStyle(.plain)
                                }
                                Text(formatRelativeTime(chat.lastModifiedAt))
                                    .font(.system(size: 12))
                                    .foregroundStyle(AGYTheme.textMuted)
                            }
                            .padding(.horizontal, 16)
                            .padding(.vertical, 10)
                            .background {
                                if let tag = chat.resolvedColorTag {
                                    LinearGradient(
                                        colors: [tag.color.opacity(0.15), .clear],
                                        startPoint: .leading,
                                        endPoint: .center
                                    )
                                }
                            }
                            .overlay(alignment: .leading) {
                                if let tag = chat.resolvedColorTag {
                                    Rectangle()
                                        .fill(tag.color)
                                        .frame(width: 3)
                                }
                            }
                            .contentShape(Rectangle())
                            .contextMenu {
                                if chat.hasError {
                                    Button {
                                        Task { _ = await client.retryChat(chatId: chat.id, projectId: chat.projectId) }
                                    } label: {
                                        Label("Retry", systemImage: "arrow.clockwise")
                                    }
                                }
                                Menu("Color Tag") {
                                    ForEach(ChatColorTag.allCases) { tag in
                                        Button {
                                            let next = (chat.resolvedColorTag == tag) ? nil : tag.rawValue
                                            Task { _ = await client.setChatColor(chatId: chat.id, color: next) }
                                        } label: {
                                            Label {
                                                Text(chat.resolvedColorTag == tag ? "\(tag.label) ✓" : tag.label)
                                            } icon: {
                                                Image(uiImage: tag.menuDotImage())
                                            }
                                        }
                                    }
                                    if chat.resolvedColorTag != nil {
                                        Divider()
                                        Button(role: .destructive) {
                                            Task { _ = await client.setChatColor(chatId: chat.id, color: nil) }
                                        } label: {
                                            Label("Clear Color", systemImage: "xmark.circle")
                                        }
                                    }
                                }
                                Button {
                                    Task { _ = await client.pinChat(chatId: chat.id, pinned: !chat.pinned) }
                                } label: {
                                    Label(chat.pinned ? "Unpin" : "Pin", systemImage: chat.pinned ? "pin.slash" : "pin")
                                }
                            }
                            .id("\(chat.id)|\(chat.phase)|\(chat.title)|\(chat.pinned)|\(chat.colorTag ?? "")|\(chat.hasError)")
                        }

                        Rectangle()
                            .fill(AGYTheme.divider)
                            .frame(height: 1)
                            .padding(.leading, 16)
                    }
                }
            }
            .refreshable { await client.refreshStatus() }
        }
        .navigationTitle(liveProject.name)
        .navigationBarTitleDisplayMode(.inline)
        .navigationDestination(item: $selectedChat) { chat in
            iOSChatDetailView(chat: chat)
                .id(chat.id)
        }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    showNewChat = true
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(AGYTheme.accent)
                }
            }
        }
        .sheet(isPresented: $showNewChat) {
            let pid = liveProject.projectId.isEmpty
                ? (liveProject.name == "Global" ? "outside-of-project" : liveProject.name)
                : liveProject.projectId
            iOSNewChatSheet(initialProjectId: pid)
        }
    }
}

// MARK: - Chat Detail Screen (Live Thinking + Queue + Multi-Files + Camera!)

struct iOSChatDetailView: View {
    let chat: WatchChatItem

    /// Live polls stay cheap at 14 turns; "Load earlier" walks back to the bridge ceiling.
    static let baseHistoryDepth = 14
    static let maxHistoryDepth = 60
    static let historyDepthStep = 20

    @ObservedObject var client = iOSBridgeClient.shared
    @FocusState private var isComposerFocused: Bool
    @State private var messages: [WatchMessage] = []
    @State private var historyDepth: Int = iOSChatDetailView.baseHistoryDepth
    @State private var isLoadingEarlier = false
    @State private var reachedHistoryStart = false
    @State private var liveThinking: String = ""
    @State private var liveTools: [String] = []
    @State private var isThinkingExpanded = true
    /// Work logs the reader opened or closed by hand, keyed by `WatchMessage.workLogId`.
    @State private var workLogOverrides: [String: Bool] = [:]
    @State private var queuedMessages: [QueuedMessage] = []
    @State private var cancellingQueuedId: String? = nil
    @State private var sendingQueuedId: String? = nil
    @State private var pendingQuestions: [PendingQuestion] = []
    @State private var agentError: AgentErrorInfo? = nil
    @State private var isRetryingError = false
    @State private var isHandingOff = false
    @State private var copiedErrorFeedback = false
    @State private var selectedOptionsByQ: [Int: Set<Int>] = [:]
    @State private var writeInByQ: [Int: String] = [:]
    @State private var isSubmittingAnswer = false
    @State private var isLoading = true
    @State private var draftText = ""
    @State private var selectedSlashCommand: WatchSlashCommand? = nil
    @State private var isSending = false
    @State private var statusBanner: String?
    @State private var bannerIsError = false
    @State private var copiedMessageId: String? = nil

    // Multi-file + Photo Library + Camera attachments
    @State private var pendingAttachments: [PendingAttachment] = []
    @State private var showPhotoPicker = false
    @State private var selectedPhotoItems: [PhotosPickerItem] = []
    @State private var showFileImporter = false
    @State private var showCamera = false
    @State private var previewMedia: WatchMessageMedia?
    @State private var previewGallery: [WatchMessageMedia] = []
    @State private var showSlashMenu = false
    @State private var showInlineColorBar = false
    @State private var hasLoadedDraft = false
    @State private var isStopping = false
    @State private var showArtifactsDiffSheet = false
    @State private var artifactsSheetTargetChatId: String? = nil
    @State private var artifactsSheetInitialName: String? = nil
    @AppStorage("isTabletFilesOpenV1") private var isTabletFilesOpen = false
    @AppStorage("isTabletSidebarHiddenV1") private var isTabletSidebarHidden = false
    @AppStorage(ChatTextScale.storageKey) private var storedTextScale = 1.0
    @State private var tabletChatWidth: CGFloat = 0
    @Environment(\.tabletWindowWidth) private var tabletWindowWidth
    @State private var showLivePreviewsHub = false
    @StateObject private var voiceRecorder = iOSVoiceRecorder()
    @StateObject private var scrollController = AGYChatScrollController()
    @State private var isSendingVoice = false
    @State private var showMicPermissionAlert = false
    @State private var awaitingAgentResponseSince: Date? = nil
    @State private var awaitingBaselineAssistantId: String? = nil
    @State private var awaitingObservedRunning = false

    // Interactive list-item selection across assistant messages (tap + finger-swipe + voice/text)
    @State private var selectingMessageIds: Set<String> = []
    @State private var selectedListItems: [AGYSelectableListItem] = []
    @State private var isSelectedItemsTrayExpanded = false
    @State private var didPositionInitialMessages = false

    init(chat: WatchChatItem) {
        self.chat = chat
        let client = iOSBridgeClient.shared
        let resolvedChat = client.chat(byId: chat.id) ?? chat
        if let stream = client.cachedChatStream(for: chat.id) {
            _messages = State(initialValue: stream.messages)
            _liveThinking = State(initialValue: resolvedChat.isWorking ? (stream.liveThinking ?? "") : "")
            _liveTools = State(initialValue: resolvedChat.isWorking ? (stream.liveTools ?? []) : [])
            _queuedMessages = State(initialValue: stream.queuedMessages ?? [])
            _pendingQuestions = State(initialValue: resolvedChat.isWaiting ? (stream.pendingQuestions ?? []) : [])
            _agentError = State(initialValue: resolvedChat.isWorking ? nil : stream.agentError)
            _isLoading = State(initialValue: stream.messages.isEmpty && (stream.pendingQuestions ?? []).isEmpty && stream.agentError == nil)
        } else if resolvedChat.hasError, let errTxt = resolvedChat.errorText {
            _agentError = State(initialValue: AgentErrorInfo(message: errTxt))
            _isLoading = State(initialValue: false)
        }
        let savedState = client.loadChatState(for: chat.id)
        let activeCmds = client.slashCommands(for: resolvedChat.resolvedEngine)
        let resolvedCmd = savedState.slashCommandName.flatMap { name in
            activeCmds.first(where: { $0.name == name })
        }
        var restoredText = savedState.text
        var finalCmd = resolvedCmd
        if finalCmd == nil,
           let promoted = extractTypedSlashCommand(from: restoredText, commands: activeCmds, requireTrailingWhitespace: false) {
            finalCmd = promoted.command
            restoredText = promoted.remainder
        }
        _draftText = State(initialValue: restoredText)
        _selectedSlashCommand = State(initialValue: finalCmd)
        _pendingAttachments = State(initialValue: savedState.attachments)
        _selectedListItems = State(initialValue: savedState.selectedListItems)
        _selectingMessageIds = State(initialValue: savedState.selectingMessageIds)
        _selectedOptionsByQ = State(initialValue: savedState.selectedOptionsByQ)
        _writeInByQ = State(initialValue: savedState.writeInByQ)
        _hasLoadedDraft = State(initialValue: client.didRestoreDrafts)
    }

    private var isOptimisticallyThinking: Bool {
        guard let since = awaitingAgentResponseSince else { return false }
        return Date().timeIntervalSince(since) < 25
    }

    private var shouldShowThinkingCard: Bool {
        guard pendingQuestions.isEmpty else {
            return liveChat.isWorking && (!liveThinking.isEmpty || !liveTools.isEmpty)
        }
        return liveChat.isWorking || isOptimisticallyThinking
    }

    /// The turn in progress when it has said nothing but working notes. Its notes live inside the
    /// working card, so nothing on screen looks like a reply until there is one.
    private var liveNotesMessage: WatchMessage? {
        guard shouldShowThinkingCard, !shouldShowThinkingAfterOutbox,
              let last = messages.last,
              !last.isUser, !last.hasText, !last.notes.isEmpty, last.attachments.isEmpty else {
            return nil
        }
        return last
    }

    private var shouldShowThinkingAfterOutbox: Bool {
        shouldShowThinkingCard && !liveChat.isWorking && liveThinking.isEmpty && liveTools.isEmpty
    }

    private var chatOutbox: [OutboxMessage] {
        client.outboxMessages(for: chat.id)
    }

    /// Unsent messages that the computer connected now may take. One pinned elsewhere is no news here.
    private var failedOutbox: [OutboxMessage] {
        chatOutbox.filter { $0.status == .failed && $0.pin.canRetry(on: client.connectedRuntime) }
    }

    private var activeSlashCommands: [WatchSlashCommand] {
        client.slashCommands(for: liveChat.resolvedEngine)
    }

    private var matchingSlashCommands: [WatchSlashCommand] {
        filteredSlashCommands(text: draftText, forceShow: showSlashMenu, commands: activeSlashCommands)
    }

    private var liveChat: WatchChatItem {
        client.chat(byId: chat.id) ?? chat
    }

    private var effectiveAgentError: AgentErrorInfo? {
        if liveChat.isWorking || isOptimisticallyThinking {
            return nil
        }
        if let agentError {
            return agentError
        }
        if liveChat.hasError, let errTxt = liveChat.errorText {
            return AgentErrorInfo(message: errTxt)
        }
        return nil
    }

    private func copyMessageText(_ msg: WatchMessage) {
        UIPasteboard.general.string = msg.hasText
            ? msg.text
            : msg.notes.map(\.text).joined(separator: "\n\n")
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        copiedMessageId = msg.id
        bannerIsError = false
        statusBanner = "Copied"
        let copiedId = msg.id
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) {
            if copiedMessageId == copiedId { copiedMessageId = nil }
            if statusBanner == "Copied" { statusBanner = nil }
        }
    }

    private var isFilesColumnVisible: Bool {
        isTabletFilesOpen && tabletWindowWidth > 0 && TabletSplitWidth.fitsFiles(container: tabletChatWidth)
    }

    /// Files and diff open next to the chat on iPad and as a sheet everywhere else.
    private func showFiles(chatId: String?, fileName: String?) {
        artifactsSheetTargetChatId = chatId
        artifactsSheetInitialName = fileName
        guard TabletSplitWidth.fitsFiles(container: tabletWindowWidth) else {
            showArtifactsDiffSheet = true
            return
        }
        withAnimation(tabletPaneAnimation) {
            // Upright, the list, the chat and the files do not fit together, so the list steps aside.
            if !TabletSplitWidth.fitsFiles(container: tabletChatWidth) { isTabletSidebarHidden = true }
            isTabletFilesOpen = true
        }
    }

    private func toggleFiles() {
        if isFilesColumnVisible {
            withAnimation(tabletPaneAnimation) { isTabletFilesOpen = false }
        } else {
            isComposerFocused = false
            dismissKeyboard()
            showFiles(chatId: nil, fileName: nil)
        }
    }

    private func addArtifactItemsToChat(_ addedItems: [AGYSelectableListItem]) {
        for item in addedItems where !selectedListItems.contains(where: { $0.key == item.key }) {
            selectedListItems.append(item)
        }
        persistCurrentChatDraftState(immediate: true)
        bannerIsError = false
        let n = addedItems.count
        let msg = "Added \(n) item\(n == 1 ? "" : "s") to chat"
        statusBanner = msg
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) {
            if statusBanner == msg { statusBanner = nil }
        }
    }

    private func handleFileLinkTap(_ url: URL) {
        let fileName = url.lastPathComponent
        guard !fileName.isEmpty else { return }

        let components = url.pathComponents
        var brainConvId: String?
        if let brainIndex = components.firstIndex(of: "brain"),
           brainIndex + 2 < components.count {
            let candidate = components[brainIndex + 1]
            if !candidate.isEmpty {
                brainConvId = candidate
            }
        }

        if AGYMediaHelper.isImagePath(url.path),
           let media = AGYMediaHelper.makeWatchMedia(
               src: url.path,
               alt: fileName,
               chatId: brainConvId ?? liveChat.id
           ) {
            isComposerFocused = false
            dismissKeyboard()
            previewGallery = [media]
            previewMedia = media
            return
        }

        if let targetConvId = brainConvId {
            isComposerFocused = false
            dismissKeyboard()
            showFiles(chatId: targetConvId, fileName: fileName)
            return
        }

        Task {
            let arts = await client.fetchArtifacts(chatId: liveChat.id)
            if let matched = arts.first(where: { $0.name == fileName })
                ?? arts.first(where: { $0.name.lowercased() == fileName.lowercased() }) {
                isComposerFocused = false
                dismissKeyboard()
                showFiles(chatId: nil, fileName: matched.name)
                return
            }

            UIPasteboard.general.string = url.path
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            bannerIsError = false
            let msg = "Copied path: \(fileName)"
            statusBanner = msg
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) {
                if statusBanner == msg { statusBanner = nil }
            }
        }
    }

    private var chatBodyCore: some View {
        ZStack {
            AGYTheme.bg.ignoresSafeArea()

            VStack(spacing: 0) {
                // Slim live status + 1-tap Triage Bar (Mark Done + Color Label right inside the chat!)
                chatHeaderBar

                cloudPausedBar

                // Fast 1-tap inline 7-color swatch bar inside the chat
                inlineColorBar

                Rectangle().fill(AGYTheme.divider).frame(height: 1)

                // Messages + Live Thinking + Queue (Antigravity editorial markdown style)
                messagesScroller

                VStack(spacing: 0) {
                    failedOutboxBar

                    statusBannerBar

                    // Selected list items tray (numbered chips + Insert / Copy / Clear)
                    selectedItemsTray

                    // Multi-attachment preview strip (thumbnails + filenames + individual remove)
                    chatAttachmentsStrip

                    chatSlashCommandPopup

                    // Floating Antigravity-style composer card (input + attachments + slash commands + model picker + send)
                    composerCard
                }
                .readableColumn()
            }
        }
    }

    /// Only for a chat that was started with its own model. The others show and switch the default.
    private var ownModelBinding: Binding<String>? {
        let chatId = liveChat.id
        guard let model = client.chatModels[chatId] else { return nil }
        return Binding(
            get: { client.chatModels[chatId] ?? model },
            set: { client.rememberModel($0, forChat: chatId) }
        )
    }

    @ToolbarContentBuilder
    private var chatToolbar: some ToolbarContent {
        ToolbarItemGroup(placement: .topBarTrailing) {
            Menu {
                let targetEng = liveChat.resolvedEngine.opposite
                Button {
                    Task { await performEngineHandoff() }
                } label: {
                    Label(
                        "Continue in \(targetEng.label)",
                        systemImage: targetEng == .claudeCode ? "terminal.fill" : "sparkles"
                    )
                }
                Divider()
                Button {
                    Task {
                        await client.openOnMac(chatId: liveChat.id, projectId: liveChat.projectId)
                    }
                } label: {
                    Label("Open on Mac", systemImage: "laptopcomputer")
                }
            } label: {
                if isHandingOff {
                    ProgressView()
                        .controlSize(.mini)
                } else {
                    Image(systemName: "arrow.triangle.2.circlepath")
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(liveChat.isClaudeCode ? AGYTheme.accent : claudeBrandAccent)
                }
            }
            .disabled(isHandingOff)
            .accessibilityLabel("Switch runtime engine")
            Menu {
                ForEach(ChatColorTag.allCases) { tag in
                    Button {
                        let next = (liveChat.resolvedColorTag == tag) ? nil : tag.rawValue
                        Task {
                            let res = await client.setChatColor(chatId: liveChat.id, color: next)
                            bannerIsError = !res.ok
                            let msg = res.ok
                                ? (res.color != nil ? "Tagged \(tag.label)" : "Color cleared")
                                : (res.error ?? "Failed to update color")
                            statusBanner = msg
                            DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) {
                                if statusBanner == msg { statusBanner = nil }
                            }
                        }
                    } label: {
                        Label {
                            Text(liveChat.resolvedColorTag == tag ? "\(tag.label) ✓" : tag.label)
                        } icon: {
                            Image(uiImage: tag.menuDotImage())
                        }
                    }
                }
                if liveChat.resolvedColorTag != nil {
                    Divider()
                    Button(role: .destructive) {
                        Task {
                            let res = await client.setChatColor(chatId: liveChat.id, color: nil)
                            bannerIsError = !res.ok
                            let msg = res.ok ? "Color cleared" : (res.error ?? "Failed to clear color")
                            statusBanner = msg
                            DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) {
                                if statusBanner == msg { statusBanner = nil }
                            }
                        }
                    } label: {
                        Label("Clear Color", systemImage: "xmark.circle")
                    }
                }
            } label: {
                if let tag = liveChat.resolvedColorTag {
                    Image(systemName: "circle.fill")
                        .font(.system(size: 13))
                        .foregroundStyle(tag.color)
                } else {
                    Image(systemName: "tag")
                        .font(.system(size: 14))
                        .foregroundStyle(AGYTheme.textPrimary)
                }
            }
            .accessibilityLabel("Color tag")
            Button {
                Task {
                    let res = await client.pinChat(chatId: liveChat.id, pinned: !liveChat.pinned)
                    bannerIsError = !res.ok
                    let msg = res.ok ? (res.pinned ? "Pinned" : "Unpinned") : (res.error ?? "Failed to update pin")
                    statusBanner = msg
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) {
                        if statusBanner == msg { statusBanner = nil }
                    }
                }
            } label: {
                Image(systemName: liveChat.pinned ? "pin.fill" : "pin")
                    .font(.system(size: 14))
                    .foregroundStyle(liveChat.pinned ? Color(red: 0.95, green: 0.62, blue: 0.16) : AGYTheme.textPrimary)
            }
            .accessibilityLabel(liveChat.pinned ? "Unpin chat" : "Pin chat")
            Button {
                isComposerFocused = false
                dismissKeyboard()
                showLivePreviewsHub = true
            } label: {
                Image(systemName: "network")
                    .font(.system(size: 14))
                    .foregroundStyle(client.localPortsCount > 0 ? Color(red: 0.24, green: 0.84, blue: 0.54) : AGYTheme.textPrimary)
            }
            .accessibilityLabel("Live Previews")
            Button {
                toggleFiles()
            } label: {
                Image(systemName: "doc.text.magnifyingglass")
                    .font(.system(size: 14))
                    .foregroundStyle(isFilesColumnVisible ? AGYTheme.accent : AGYTheme.textPrimary)
            }
            .accessibilityLabel(isFilesColumnVisible ? "Hide files and changes" : "Files and changes")
            Button {
                Task {
                    await client.openOnMac(chatId: liveChat.id, projectId: liveChat.projectId)
                }
            } label: {
                Image(systemName: "laptopcomputer")
                    .font(.system(size: 14))
            }
        }
    }

    // Staged so no single expression carries the whole chat detail modifier list:
    // Xcode 16 cannot type-check the full 28-modifier chain as one expression.
    @ViewBuilder
    private var chatBodyWithFilesColumn: some View {
        if UIDevice.current.userInterfaceIdiom == .pad {
            TabletFilesSplitView(
                isFilesOpen: isTabletFilesOpen && tabletWindowWidth > 0,
                availableWidth: $tabletChatWidth
            ) {
                chatBodyCore
            } files: {
                let targetChatId = artifactsSheetTargetChatId ?? liveChat.id
                AGYArtifactsAndDiffSheet(
                    chatId: targetChatId,
                    projectId: liveChat.projectId,
                    projectName: liveChat.projectName,
                    initialArtifactName: artifactsSheetInitialName,
                    onAddSelectedItemsToChat: addArtifactItemsToChat,
                    onCloseColumn: { withAnimation(tabletPaneAnimation) { isTabletFilesOpen = false } },
                    refreshKey: liveChat.phase
                )
                .id("\(targetChatId)|\(artifactsSheetInitialName ?? "")")
            }
            .background(AGYTheme.bg.ignoresSafeArea())
        } else {
            chatBodyCore
        }
    }

    private var chatBodyWithPickers: some View {
        chatBodyWithFilesColumn
            .environment(\.chatTextScale, ChatTextScale.clamp(storedTextScale))
            .focusedSceneValue(\.chatFilesAction, ChatFilesAction(isShown: isFilesColumnVisible, toggle: toggleFiles))
            .photosPicker(isPresented: $showPhotoPicker, selection: $selectedPhotoItems, maxSelectionCount: 10, matching: .any(of: [.images, .videos]))
            .onChange(of: selectedPhotoItems) { _, newItems in
                guard !newItems.isEmpty else { return }
                Task { await loadPickedPhotos(newItems) }
            }
            .fileImporter(isPresented: $showFileImporter, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
                handleImportedFiles(result)
            }
            .fullScreenCover(isPresented: $showCamera) {
                CameraCaptureView { image in
                    if let image {
                        Task.detached(priority: .userInitiated) {
                            guard let jpeg = image.jpegData(compressionQuality: 0.85) else { return }
                            let thumb = makeDownsampledThumbnail(from: jpeg, maxPixelSize: 180) ?? image
                            let name = "camera_\(Int(Date().timeIntervalSince1970)).jpg"
                            await MainActor.run {
                                pendingAttachments.append(PendingAttachment(name: name, data: jpeg, thumbnail: thumb))
                                statusBanner = nil
                            }
                        }
                    }
                }
                .ignoresSafeArea()
            }
            .fullScreenCover(item: $previewMedia) { media in
                AGYFullScreenImageSheet(media: media, gallery: previewGallery)
            }
    }

    private var chatBodyWithTabletInput: some View {
        chatBodyWithPickers
            .acceptsAttachmentDrop(
                accent: AGYTheme.accent,
                onAttachment: { attachment in
                    pendingAttachments.append(attachment)
                    statusBanner = nil
                },
                onError: { message in
                    bannerIsError = true
                    statusBanner = message
                }
            )
            .focusedSceneValue(\.chatSendAction, KeyboardAction(id: chat.id, isEnabled: canSend && !isSending) {
                guard TabletKeyboard.modalDepth == 0 else { return }
                triggerSendFromUI()
            })
    }

    private var chatBodyWithSheets: some View {
        chatBodyWithTabletInput
            .sheet(isPresented: $showArtifactsDiffSheet, onDismiss: {
                artifactsSheetTargetChatId = nil
                artifactsSheetInitialName = nil
            }) {
                AGYArtifactsAndDiffSheet(
                    chatId: artifactsSheetTargetChatId ?? liveChat.id,
                    projectId: liveChat.projectId,
                    projectName: liveChat.projectName,
                    initialArtifactName: artifactsSheetInitialName,
                    onAddSelectedItemsToChat: addArtifactItemsToChat
                )
            }
            .sheet(isPresented: $showLivePreviewsHub) {
                LivePreviewsHubSheet(sourceChatId: liveChat.id, sourceProjectId: liveChat.projectId)
            }
    }

    private var chatBodyWithChrome: some View {
        chatBodyWithSheets
            .navigationTitle(liveChat.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                chatToolbar
            }
    }

    private var chatBodyWithLifecycle: some View {
        chatBodyWithChrome
            .onAppear {
                client.currentlyViewedChatId = chat.id
                client.confirmDeepLinkChatOpened(chat.id)
                client.markCompletedAsSeenLocally(chatId: chat.id)
                restoreSavedChatStateIfNeeded()
                Task {
                    await client.fetchSlashCommands(projectId: liveChat.projectId, engine: liveChat.resolvedEngine)
                    if selectedSlashCommand == nil,
                       let savedCmdName = client.chatDrafts[chat.id]?.slashCommandName {
                        selectedSlashCommand = activeSlashCommands.first(where: { $0.name == savedCmdName })
                    }
                }
                if messages.isEmpty {
                    if let inMem = client.cachedChatStream(for: chat.id) {
                        messages = inMem.messages
                        if liveChat.isWorking {
                            liveThinking = inMem.liveThinking ?? ""
                            liveTools = inMem.liveTools ?? []
                        }
                        queuedMessages = inMem.queuedMessages ?? []
                        if liveChat.isWaiting {
                            pendingQuestions = inMem.pendingQuestions ?? []
                        }
                        if !liveChat.isWorking {
                            agentError = inMem.agentError
                        }
                        isLoading = inMem.messages.isEmpty && pendingQuestions.isEmpty && agentError == nil
                    } else {
                        Task {
                            if let diskStream = await client.loadCachedChatStreamAsync(for: chat.id),
                               self.messages.isEmpty {
                                self.messages = diskStream.messages
                                if self.liveChat.isWorking {
                                    self.liveThinking = diskStream.liveThinking ?? ""
                                    self.liveTools = diskStream.liveTools ?? []
                                }
                                self.queuedMessages = diskStream.queuedMessages ?? []
                                if self.liveChat.isWaiting && self.pendingQuestions.isEmpty {
                                    self.pendingQuestions = diskStream.pendingQuestions ?? []
                                }
                                if !self.liveChat.isWorking && self.agentError == nil {
                                    self.agentError = diskStream.agentError
                                }
                                if !diskStream.messages.isEmpty || !self.pendingQuestions.isEmpty || self.agentError != nil {
                                    self.isLoading = false
                                }
                            }
                        }
                    }
                }
            }
            .onChange(of: client.didRestoreDrafts) { _, restored in
                if restored {
                    restoreSavedChatStateIfNeeded()
                }
            }
            .alert("Microphone Access Required", isPresented: $showMicPermissionAlert) {
                Button("Open Settings") {
                    voiceRecorder.openAppSettings()
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Enable microphone access in iPhone Settings to record voice messages.")
            }
            .onChange(of: liveChat.phase) { _, newPhase in
                if newPhase == "completed" {
                    client.markCompletedAsSeenLocally(chatId: chat.id)
                }
            }
            .onChange(of: client.sceneActivationTick) { _, _ in
                client.currentlyViewedChatId = chat.id
                client.confirmDeepLinkChatOpened(chat.id)
            }
            .onChange(of: client.deepLinkNavigationRevision) { _, _ in
                showLivePreviewsHub = false
                showArtifactsDiffSheet = false
                previewMedia = nil
                showPhotoPicker = false
                showCamera = false
                showFileImporter = false
                client.confirmDeepLinkChatOpened(chat.id)
                Task {
                    await loadMessages(forceFresh: true)
                }
            }
    }

    private var chatBodyWithDraftSync: some View {
        chatBodyWithLifecycle
            .onChange(of: draftText) { _, newValue in
                if selectedSlashCommand == nil,
                   let promoted = extractTypedSlashCommand(from: newValue, commands: activeSlashCommands, requireTrailingWhitespace: true) {
                    selectedSlashCommand = promoted.command
                    draftText = promoted.remainder
                    return
                }
                persistCurrentChatDraftState(immediate: false)
            }
            .onChange(of: selectedSlashCommand) { _, _ in
                persistCurrentChatDraftState(immediate: false)
            }
            .onChange(of: pendingAttachments) { _, _ in
                persistCurrentChatDraftState(immediate: false)
            }
            .onChange(of: selectedListItems) { _, _ in
                persistCurrentChatDraftState(immediate: false)
            }
            .onChange(of: selectingMessageIds) { _, _ in
                persistCurrentChatDraftState(immediate: false)
            }
            .onChange(of: selectedOptionsByQ) { _, _ in
                persistCurrentChatDraftState(immediate: false)
            }
            .onChange(of: writeInByQ) { _, _ in
                persistCurrentChatDraftState(immediate: false)
            }
    }

    private var chatBodyWithTeardown: some View {
        chatBodyWithDraftSync
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)) { _ in
                persistCurrentChatDraftState(immediate: true)
            }
            .onDisappear {
                if voiceRecorder.isRecording {
                    voiceRecorder.cancelRecording()
                }
                persistCurrentChatDraftState(immediate: true)
                if liveChat.isCompleted {
                    client.markCompletedAsSeenLocally(chatId: chat.id)
                }
                if client.currentlyViewedChatId == chat.id {
                    client.currentlyViewedChatId = nil
                }
            }
            .task {
                let needsFullFetch = messages.isEmpty || liveChat.isWorking || liveChat.isWaiting
                await loadMessages(forceFresh: needsFullFetch)
                Task { await client.refreshStatus() }
                while !Task.isCancelled {
                    let isActive = liveChat.isWorking || liveChat.isWaiting || isOptimisticallyThinking || !liveThinking.isEmpty
                    let sleepNanos: UInt64 = isActive ? 850_000_000 : 2_500_000_000
                    try? await Task.sleep(nanoseconds: sleepNanos)
                    if Task.isCancelled { break }
                    await loadMessages(forceFresh: false)
                }
            }
    }

    var body: some View {
        chatBodyWithTeardown
    }

    @ViewBuilder
    private var chatHeaderBar: some View {
        let isChatDone = client.isChatDone(liveChat.id)
        HStack(spacing: 6) {
            Circle()
                .fill(client.isConnected ? (client.isUsingCloudFallback ? AGYTheme.accent : effectiveStatusColor) : Color.red)
                .frame(width: 7, height: 7)
            cloudHeaderBadge
            EngineBadge(engine: liveChat.resolvedEngine, hPadding: 5.5, vPadding: 1.5)
            // The inline navigation title never fits next to the toolbar icons, so the chat
            // title lives here: inside a chat you need its name, not just the project folder.
            chatHeaderTitleBlock
            Spacer(minLength: 4)

            stopGenerationPill

            // 1-tap Inline Color Swatch Toggle Pill
            colorLabelTogglePill

            // 1-tap Mark Done Toggle Pill
            markDonePill(isChatDone: isChatDone)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(AGYTheme.surface)
    }

    @ViewBuilder
    private var cloudHeaderBadge: some View {
        if client.isUsingCloudFallback {
            HStack(spacing: 3) {
                Image(systemName: "icloud.bolt.fill")
                    .font(.system(size: 8.5, weight: .bold))
                Text("Cloud")
                    .font(.system(size: 9.5, weight: .bold))
            }
            .foregroundStyle(AGYTheme.accent)
            .padding(.horizontal, 5.5)
            .padding(.vertical, 1.5)
            .background(AGYTheme.accent.opacity(0.16))
            .clipShape(Capsule())
        }
    }

    private var chatHeaderTitleBlock: some View {
        VStack(alignment: .leading, spacing: 1) {
            if let headerTitle = displayChatTitle {
                Text(headerTitle)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(AGYTheme.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            HStack(spacing: 4) {
                Text(client.isConnected ? "\(liveChat.projectName) · \(effectivePhaseLabel)" : "Offline · auto-saved")
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(client.isConnected ? AGYTheme.textSecondary : .orange)
                    .lineLimit(1)
                if client.isConnected && liveChat.activeSubagents > 0 {
                    Text("+\(liveChat.activeSubagents)")
                        .font(.system(size: 9.5, weight: .bold, design: .rounded))
                        .foregroundStyle(Color.purple)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1.5)
                        .background(Color.purple.opacity(0.18))
                        .clipShape(Capsule())
                }
            }
        }
    }

    @ViewBuilder
    private var stopGenerationPill: some View {
        if liveChat.isWorking && client.isConnected {
            Button {
                Task { await stopGenerationFromUI() }
            } label: {
                HStack(spacing: 4) {
                    if isStopping {
                        ProgressView()
                            .controlSize(.mini)
                            .tint(.white)
                    } else {
                        Image(systemName: "stop.fill")
                            .font(.system(size: 9, weight: .bold))
                    }
                    Text(isStopping ? "Stopping..." : "Stop")
                        .font(.system(size: 11, weight: .bold))
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 8.5)
                .padding(.vertical, 3.5)
                .background(Color.red.opacity(0.88))
                .clipShape(Capsule())
            }
            .buttonStyle(.plain)
            .disabled(isStopping)
        }
    }

    private var colorLabelTogglePill: some View {
        Button {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            withAnimation(.easeInOut(duration: 0.16)) {
                showInlineColorBar.toggle()
            }
        } label: {
            HStack(spacing: 4.5) {
                if let tag = liveChat.resolvedColorTag {
                    Circle()
                        .fill(tag.color)
                        .frame(width: 8.5, height: 8.5)
                    Text(tag.label)
                        .font(.system(size: 11, weight: .semibold))
                } else {
                    Image(systemName: "tag")
                        .font(.system(size: 10, weight: .semibold))
                    Text("Label")
                        .font(.system(size: 11, weight: .medium))
                        .lineLimit(1)
                        .fixedSize()
                }
            }
            .foregroundStyle(liveChat.resolvedColorTag != nil ? AGYTheme.textPrimary : AGYTheme.textSecondary)
            .padding(.horizontal, 8.5)
            .padding(.vertical, 4)
            .background(
                liveChat.resolvedColorTag != nil
                    ? liveChat.resolvedColorTag!.color.opacity(0.22)
                    : AGYTheme.surfaceElevated
            )
            .overlay(
                Capsule().stroke(
                    showInlineColorBar
                        ? AGYTheme.accent
                        : (liveChat.resolvedColorTag?.color.opacity(0.65) ?? AGYTheme.border),
                    lineWidth: 1
                )
            )
            .clipShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Toggle color label picker")
    }

    private func markDonePill(isChatDone: Bool) -> some View {
        Button {
            let targetDone = !isChatDone
            Task {
                let res = await client.setChatDone(chatId: liveChat.id, done: targetDone)
                bannerIsError = !res.ok
                let msg = res.ok
                    ? (res.done ? "✓ Marked as Done" : "Unmarked Done")
                    : (res.error ?? "Failed to update Done state")
                statusBanner = msg
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) {
                    if statusBanner == msg { statusBanner = nil }
                }
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: isChatDone ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 11.5, weight: .bold))
                Text("Done")
                    .font(.system(size: 11, weight: .bold))
                    .lineLimit(1)
                    .fixedSize()
            }
            .foregroundStyle(isChatDone ? Color.black : Color.green)
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(isChatDone ? Color.green : Color.green.opacity(0.14))
            .overlay(
                Capsule().stroke(isChatDone ? Color.clear : Color.green.opacity(0.45), lineWidth: 1)
            )
            .clipShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(isChatDone ? "Unmark chat as Done" : "Mark chat as Done")
    }

    @ViewBuilder
    private var cloudPausedBar: some View {
        if client.isUsingCloudFallback {
            HStack(spacing: 6) {
                Image(systemName: "pause.circle.fill")
                    .font(.system(size: 10))
                    .foregroundStyle(Color.orange.opacity(0.9))
                Text("Paused until Mac wakes: \(client.activeUnavailableMacToolsSummary)")
                    .font(.system(size: 10.5))
                    .foregroundStyle(AGYTheme.textSecondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 4)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 5)
            .background(AGYTheme.accent.opacity(0.07))
        }
    }

    @ViewBuilder
    private var inlineColorBar: some View {
        if showInlineColorBar {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    ForEach(ChatColorTag.allCases) { tag in
                        let isActive = (liveChat.resolvedColorTag == tag)
                        Button {
                            let next = isActive ? nil : tag.rawValue
                            withAnimation(.easeOut(duration: 0.14)) {
                                showInlineColorBar = false
                            }
                            Task {
                                let res = await client.setChatColor(chatId: liveChat.id, color: next)
                                bannerIsError = !res.ok
                                let msg = res.ok
                                    ? (res.color != nil ? "Tagged \(tag.label)" : "Color cleared")
                                    : (res.error ?? "Failed to update color")
                                statusBanner = msg
                                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                                    if statusBanner == msg { statusBanner = nil }
                                }
                            }
                        } label: {
                            HStack(spacing: 5) {
                                Circle()
                                    .fill(tag.color)
                                    .frame(width: 14, height: 14)
                                    .overlay(
                                        Circle().stroke(isActive ? Color.white : Color.white.opacity(0.28), lineWidth: isActive ? 2 : 0.8)
                                    )
                                Text(tag.label)
                                    .font(.system(size: 11.5, weight: isActive ? .bold : .medium))
                                    .foregroundStyle(isActive ? AGYTheme.textPrimary : AGYTheme.textSecondary)
                            }
                            .padding(.horizontal, 8.5)
                            .padding(.vertical, 5)
                            .background(isActive ? tag.color.opacity(0.24) : AGYTheme.surfaceElevated)
                            .overlay(
                                Capsule().stroke(isActive ? tag.color : AGYTheme.border, lineWidth: 1)
                            )
                            .clipShape(Capsule())
                        }
                        .buttonStyle(.plain)
                    }

                    if liveChat.resolvedColorTag != nil {
                        Button {
                            withAnimation(.easeOut(duration: 0.14)) {
                                showInlineColorBar = false
                            }
                            Task {
                                _ = await client.setChatColor(chatId: liveChat.id, color: nil)
                            }
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "xmark")
                                    .font(.system(size: 9.5, weight: .bold))
                                Text("Clear")
                                    .font(.system(size: 11.5, weight: .semibold))
                            }
                            .foregroundStyle(AGYTheme.textSecondary)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 5)
                            .background(AGYTheme.surfaceElevated)
                            .overlay(Capsule().stroke(AGYTheme.border, lineWidth: 1))
                            .clipShape(Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
            }
            .background(AGYTheme.surface)
            .overlay(Rectangle().fill(AGYTheme.divider).frame(height: 1), alignment: .top)
            .transition(.move(edge: .top).combined(with: .opacity))
        }
    }

    private func messagesScrollCore(proxy: ScrollViewProxy) -> some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 14) {
                if isLoading {
                    ProgressView()
                        .frame(maxWidth: .infinity)
                        .padding(.top, 24)
                } else if messages.isEmpty {
                    Text("No messages yet")
                        .font(.caption)
                        .foregroundStyle(AGYTheme.textMuted)
                        .frame(maxWidth: .infinity)
                        .padding(.top, 24)
                } else {
                    if canLoadEarlierMessages {
                        loadEarlierMessagesButton(proxy: proxy)
                    }
                    let lastAssistantMsgId = messages.last(where: {
                        !$0.isUser && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    })?.id
                    let liveNotesId = liveNotesMessage?.id
                    ForEach(messages) { msg in
                        if msg.id == liveNotesId {
                            // Shown inside the working card below
                            EmptyView()
                        } else if msg.isUser {
                            // Understated matte-dark user bubble (+ attached photos/files)
                            userMessageRow(msg)
                        } else {
                            // Full-width flat editorial Markdown response (no bubble, just like Antigravity!)
                            assistantMessageRow(msg, lastAssistantMsgId: lastAssistantMsgId)
                        }
                    }
                }

                // Live agent reasoning + active tools
                if shouldShowThinkingCard && !shouldShowThinkingAfterOutbox {
                    liveThinkingCard
                        .id("live-thinking")
                }

                // Interactive Pending Questions card (choose answer directly on iPhone!)
                if !pendingQuestions.isEmpty {
                    pendingQuestionsCard
                        .id("pending-questions-card")
                }

                // Agent Terminated Due to Error card + Retry button
                if let errInfo = effectiveAgentError {
                    agentErrorRetryCard(errInfo)
                        .id("agent-error-card")
                }

                // Queued messages
                if !queuedMessages.isEmpty {
                    ForEach(queuedMessages) { q in
                        queuedMessageBubble(q)
                    }
                }

                // Local Outbox (sending / unsent messages preserved across disconnects)
                if !chatOutbox.isEmpty {
                    ForEach(chatOutbox) { outMsg in
                        outboxBubbleView(outMsg)
                            .id("outbox-\(outMsg.id.uuidString)")
                    }
                }

                // Optimistic Thinking card immediately below newly sent message
                if shouldShowThinkingAfterOutbox {
                    liveThinkingCard
                        .id("live-thinking")
                }

                // Zero-height tail target for the jump-to-bottom button
                Color.clear
                    .frame(height: 1)
                    .id(AGYChatBottomAnchorID)
            }
            .padding(.leading, 12)
            .padding(.trailing, 14)
            .padding(.vertical, 10)
            .background(AGYScrollViewIntrospector(controller: scrollController))
            .readableColumn()
        }
    }

    // Staged like the chat body: the scroller chain plus its tree is one
    // expression Xcode 16 cannot solve, and the stages need `proxy`, so these
    // are functions rather than computed properties.
    private func messagesScrollWithGestures(proxy: ScrollViewProxy) -> some View {
        messagesScrollCore(proxy: proxy)
            .scrollDismissesKeyboard(.interactively)
            .contentShape(Rectangle())
            .pinchesText(onStep: { _ in scrollController.lockViewport() })
            .simultaneousGesture(
                TapGesture().onEnded {
                    isComposerFocused = false
                    dismissKeyboard()
                }
            )
            .overlay(alignment: .trailing) {
                AGYChatScrollbarOverlay(controller: scrollController)
            }
            .overlay(alignment: .bottomTrailing) {
                jumpToBottomButton(proxy: proxy)
            }
    }

    private func messagesScrollWithScrollSync(proxy: ScrollViewProxy) -> some View {
        messagesScrollWithGestures(proxy: proxy)
            .onAppear {
                performInitialScrollPositionIfNeeded(proxy: proxy)
            }
            .onChange(of: messages.count) { _, _ in
                performInitialScrollPositionIfNeeded(proxy: proxy)
            }
            .onChange(of: isLoading) { _, _ in
                performInitialScrollPositionIfNeeded(proxy: proxy)
            }
            .onChange(of: pendingQuestions.count) { _, _ in
                performInitialScrollPositionIfNeeded(proxy: proxy)
            }
            .onChange(of: effectiveAgentError) { _, _ in
                performInitialScrollPositionIfNeeded(proxy: proxy)
            }
            .onChange(of: liveChat.isWorking) { _, running in
                if running {
                    if awaitingAgentResponseSince != nil {
                        awaitingObservedRunning = true
                    }
                } else if awaitingObservedRunning && liveThinking.isEmpty && liveTools.isEmpty {
                    clearOptimisticThinking()
                }
            }
    }

    private var messagesScroller: some View {
        ScrollViewReader { proxy in
            messagesScrollWithScrollSync(proxy: proxy)
        }
    }

    private func userMessageRow(_ msg: WatchMessage) -> some View {
        HStack {
            Spacer(minLength: 36)
            VStack(alignment: .trailing, spacing: 6) {
                if !msg.attachments.isEmpty {
                    AGYMessageAttachmentsView(
                        attachments: msg.attachments,
                        alignTrailing: true
                    ) { media, gallery in
                        previewGallery = gallery
                        previewMedia = media
                    }
                }
                let trimmed = msg.text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    Text(msg.text)
                        .modifier(ScaledChatFont(size: 14.5))
                        .foregroundStyle(AGYTheme.textPrimary)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                        .padding(.horizontal, 13)
                        .padding(.vertical, 9)
                        .background(AGYTheme.surfaceElevated)
                        .overlay(
                            RoundedRectangle(cornerRadius: 14)
                                .stroke(AGYTheme.border, lineWidth: 1)
                        )
                        .clipShape(RoundedRectangle(cornerRadius: 14))

                    // Subtle timestamp + copy footer
                    HStack(spacing: 10) {
                        let rel = formatRelativeTime(msg.timestamp)
                        if !rel.isEmpty {
                            Text(rel == "now" ? "just now" : rel)
                                .font(.system(size: 11))
                                .foregroundStyle(AGYTheme.textMuted)
                        }
                        Button {
                            copyMessageText(msg)
                        } label: {
                            Image(systemName: copiedMessageId == msg.id ? "checkmark" : "doc.on.doc")
                                .font(.system(size: 12))
                                .foregroundStyle(copiedMessageId == msg.id ? Color.green : AGYTheme.textMuted)
                                .padding(.vertical, 2)
                                .padding(.horizontal, 4)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Copy message")
                    }
                    .padding(.trailing, 2)
                }
            }
        }
        .background(AGYMessageAnchorProbe(messageId: msg.id, controller: scrollController))
        .id(msg.id)
    }

    @ViewBuilder
    private func assistantMessageRow(_ msg: WatchMessage, lastAssistantMsgId: String?) -> some View {
        let msgListItems = AGYMarkdownListCache.shared.items(for: msg.text, messageId: msg.id)
        let isMsgSelecting = selectingMessageIds.contains(msg.id)
        let msgSelectionMap = selectionOrderMap(forMessageId: msg.id)
        let selectedInMsgCount = msgSelectionMap.count

        VStack(alignment: .leading, spacing: 8) {
            if !msg.notes.isEmpty {
                workLogSection(msg)
            }

            if isMsgSelecting && !msgListItems.isEmpty {
                messageListSelectionHeader(
                    msgId: msg.id,
                    items: msgListItems,
                    selectedCount: selectedInMsgCount
                )
            } else if msgListItems.count >= 3 {
                HStack {
                    Spacer()
                    messageSelectPillButton(
                        msgId: msg.id,
                        totalCount: msgListItems.count,
                        selectedCount: selectedInMsgCount,
                        isSelecting: false
                    )
                }
            }

            let isFinalAssistant = (msg.id == lastAssistantMsgId)
            if isFinalAssistant,
               !liveChat.isWorking,
               msg.text.count > 220,
               !ChatOutcomeFormatter.containsExplicitTLDR(msg.text),
               let autoTLDR = liveChat.displaySummary {
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 5) {
                        Image(systemName: "checkmark.seal.fill")
                            .font(.system(size: 11.5, weight: .semibold))
                        Text("TL;DR")
                            .font(.system(size: 12, weight: .bold))
                    }
                    .foregroundStyle(Color(red: 0.24, green: 0.86, blue: 0.54))

                    Text(autoTLDR)
                        .font(.system(size: 13.5, weight: .medium))
                        .foregroundStyle(AGYTheme.textPrimary)
                        .lineSpacing(2)
                        .fixedSize(horizontal: false, vertical: true)

                    if let act = liveChat.displayActionNeeded {
                        HStack(alignment: .firstTextBaseline, spacing: 5) {
                            Image(systemName: "bolt.fill")
                                .font(.system(size: 10, weight: .bold))
                                .foregroundStyle(Color.orange)
                            Text(act)
                                .font(.system(size: 12.5, weight: .medium))
                                .foregroundStyle(Color(red: 1.0, green: 0.84, blue: 0.60))
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(.top, 2)
                    }
                }
                .padding(.horizontal, 11)
                .padding(.vertical, 8.5)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color(red: 0.24, green: 0.86, blue: 0.54).opacity(0.09))
                .overlay(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 2)
                        .fill(Color(red: 0.24, green: 0.86, blue: 0.54))
                        .frame(width: 3)
                }
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .stroke(Color(red: 0.24, green: 0.86, blue: 0.54).opacity(0.24), lineWidth: 1)
                )
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            }

            if !msg.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                AGYMarkdownView(
                    markdown: msg.text,
                    messageId: msg.id,
                    chatId: liveChat.id,
                    isSelecting: isMsgSelecting,
                    selectionOrderByKey: msgSelectionMap,
                    hasSelectableList: !msgListItems.isEmpty,
                    onToggleItem: { item in
                        toggleSelectedListItem(item)
                    },
                    onSetItemSelected: { item, shouldSelect in
                        setListItemSelected(item, selected: shouldSelect)
                    },
                    onActivateSelectionWithBlock: { tappedBlockId in
                        activateSelectionForMessage(
                            msgId: msg.id,
                            items: msgListItems,
                            initialBlockId: tappedBlockId
                        )
                    },
                    onTapImage: { media, gallery in
                        previewGallery = gallery
                        previewMedia = media
                    },
                    onOpenFileLink: handleFileLinkTap,
                    textScale: ChatTextScale.clamp(storedTextScale)
                )
                .equatable()
            }
            let displayAttachments = AGYMediaHelper.filterOutInlineAttachments(
                msg.attachments,
                in: msg.text
            )
            if !displayAttachments.isEmpty {
                AGYMessageAttachmentsView(
                    attachments: displayAttachments,
                    alignTrailing: false
                ) { media, gallery in
                    previewGallery = gallery
                    previewMedia = media
                }
            }

            // Subtle timestamp + interactive list picker + copy footer
            HStack(spacing: 10) {
                if !msgListItems.isEmpty || isMsgSelecting || selectedInMsgCount > 0 {
                    messageSelectPillButton(
                        msgId: msg.id,
                        totalCount: msgListItems.count,
                        selectedCount: selectedInMsgCount,
                        isSelecting: isMsgSelecting
                    )
                }

                Spacer()
                let rel = formatRelativeTime(msg.timestamp)
                if !rel.isEmpty {
                    Text(rel == "now" ? "just now" : rel)
                        .font(.system(size: 11))
                        .foregroundStyle(AGYTheme.textMuted)
                }
                Button {
                    copyMessageText(msg)
                } label: {
                    Image(systemName: copiedMessageId == msg.id ? "checkmark" : "doc.on.doc")
                        .font(.system(size: 12))
                        .foregroundStyle(copiedMessageId == msg.id ? Color.green : AGYTheme.textMuted)
                        .padding(.vertical, 2)
                        .padding(.horizontal, 4)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Copy message")
            }
            .padding(.top, 2)
        }
        .padding(.horizontal, 2)
        .background(AGYMessageAnchorProbe(messageId: msg.id, controller: scrollController))
        .id(msg.id)
    }

    @ViewBuilder
    private func queuedMessageBubble(_ q: QueuedMessage) -> some View {
        let isReturning = (cancellingQueuedId == q.id)
        let isSendingNow = (sendingQueuedId == q.id)
        let isQueueBusy = (cancellingQueuedId != nil || sendingQueuedId != nil)
        HStack {
            Spacer(minLength: 32)
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Text("⏳ Queued")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.orange)
                    Spacer(minLength: 6)

                    queuedSendNowButton(q, isSendingNow: isSendingNow, isQueueBusy: isQueueBusy)

                    queuedReturnButton(q, isReturning: isReturning, isQueueBusy: isQueueBusy)
                }
                Text(q.text)
                    .font(.system(size: 14))
                    .foregroundStyle(AGYTheme.textPrimary)
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 8)
            .background(Color.orange.opacity(0.14))
            .overlay(
                RoundedRectangle(cornerRadius: 13)
                    .strokeBorder(Color.orange.opacity(0.45), style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
            )
            .clipShape(RoundedRectangle(cornerRadius: 13))
        }
        .id("queued-\(q.id)")
    }

    private func queuedSendNowButton(_ q: QueuedMessage, isSendingNow: Bool, isQueueBusy: Bool) -> some View {
        Button {
            guard !isQueueBusy else { return }
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            Task { await sendQueuedImmediately(q) }
        } label: {
            HStack(spacing: 4) {
                if isSendingNow {
                    ProgressView()
                        .controlSize(.mini)
                        .tint(.black)
                } else {
                    Image(systemName: "bolt.fill")
                        .font(.system(size: 9.5, weight: .bold))
                }
                Text(isSendingNow ? "Sending..." : "Send Now")
                    .font(.system(size: 10.5, weight: .bold))
            }
            .foregroundStyle(.black)
            .padding(.horizontal, 8.5)
            .padding(.vertical, 3.5)
            .background(Color.orange)
            .clipShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(isQueueBusy)
    }

    private func queuedReturnButton(_ q: QueuedMessage, isReturning: Bool, isQueueBusy: Bool) -> some View {
        Button {
            guard !isQueueBusy else { return }
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            Task { await returnQueuedToComposer(q) }
        } label: {
            HStack(spacing: 4) {
                if isReturning {
                    ProgressView()
                        .controlSize(.mini)
                        .tint(.orange)
                } else {
                    Image(systemName: "arrow.uturn.down")
                        .font(.system(size: 10, weight: .bold))
                }
                Text(isReturning ? "Returning..." : "Return")
                    .font(.system(size: 10.5, weight: .semibold))
            }
            .foregroundStyle(.orange)
            .padding(.horizontal, 8)
            .padding(.vertical, 3.5)
            .background(Color.orange.opacity(0.16))
            .overlay(
                Capsule().stroke(Color.orange.opacity(0.45), lineWidth: 0.8)
            )
            .clipShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(isQueueBusy)
    }

    @ViewBuilder
    private var failedOutboxBar: some View {
        if client.isConnected && !failedOutbox.isEmpty {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.circle.fill")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.red)
                Text(failedOutbox.count == 1
                     ? "Back online · 1 unsent message"
                     : "Back online · \(failedOutbox.count) unsent")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(AGYTheme.textPrimary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Button {
                    Task {
                        beginOptimisticThinking()
                        let sent = await client.retryAllFailedOutboxMessages(for: chat.id)
                        if sent > 0 {
                            bannerIsError = false
                            statusBanner = sent == 1 ? "✓ Message sent" : "✓ Sent: \(sent)"
                            try? await Task.sleep(nanoseconds: 150_000_000)
                            await loadMessages(forceFresh: true)
                        } else {
                            clearOptimisticThinking()
                        }
                    }
                } label: {
                    Text(failedOutbox.count == 1 ? "Send" : "Send All")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(.black)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(AGYTheme.accent)
                        .clipShape(Capsule())
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(Color.red.opacity(0.10))
            .overlay(Rectangle().fill(Color.red.opacity(0.28)).frame(height: 1), alignment: .top)
        }
    }

    @ViewBuilder
    private var statusBannerBar: some View {
        if let banner = statusBanner {
            HStack(spacing: 8) {
                Text(banner)
                    .font(.caption2)
                    .foregroundStyle(bannerIsError ? .red : .green)
                if bannerIsError && voiceRecorder.permissionDenied {
                    Button("Open Settings") {
                        voiceRecorder.openAppSettings()
                    }
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(AGYTheme.accent)
                    .clipShape(Capsule())
                }
            }
            .padding(.vertical, 3)
        }
    }

    @ViewBuilder
    private var selectedItemsTray: some View {
        if !selectedListItems.isEmpty {
            AGYSelectedItemsTrayView(
                items: selectedListItems,
                isExpanded: $isSelectedItemsTrayExpanded,
                onRemoveItem: { item in
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    selectedListItems.removeAll { $0.key == item.key }
                    if selectedListItems.isEmpty {
                        isSelectedItemsTrayExpanded = false
                    }
                },
                onInsertIntoComposer: {
                    insertSelectedItemsIntoComposer()
                },
                onCopyAll: {
                    copySelectedItemsToClipboard()
                },
                onClearAll: {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    scrollController.lockViewport(collapsingMessageIds: selectingMessageIds, duration: 0.5)
                    withAnimation(.easeInOut(duration: 0.16)) {
                        selectedListItems.removeAll()
                        selectingMessageIds.removeAll()
                        isSelectedItemsTrayExpanded = false
                    }
                }
            )
            .padding(.horizontal, 10)
            .padding(.top, 4)
            .transition(.opacity.combined(with: .move(edge: .bottom)))
        }
    }

    @ViewBuilder
    private var chatAttachmentsStrip: some View {
        if !pendingAttachments.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(pendingAttachments) { item in
                        HStack(spacing: 6) {
                            if let thumb = item.thumbnail {
                                Image(uiImage: thumb)
                                    .resizable()
                                    .scaledToFill()
                                    .frame(width: 26, height: 26)
                                    .clipShape(RoundedRectangle(cornerRadius: 5))
                            } else {
                                Image(systemName: "doc.fill")
                                    .font(.caption)
                                    .foregroundStyle(AGYTheme.accent)
                            }
                            VStack(alignment: .leading, spacing: 0) {
                                Text(item.name)
                                    .font(.caption2.weight(.medium))
                                    .foregroundStyle(AGYTheme.textPrimary)
                                    .lineLimit(1)
                                    .frame(maxWidth: 110, alignment: .leading)
                                Text(ByteCountFormatter.string(fromByteCount: Int64(item.data.count), countStyle: .file))
                                    .font(.system(size: 9))
                                    .foregroundStyle(AGYTheme.textSecondary)
                            }
                            Button {
                                pendingAttachments.removeAll { $0.id == item.id }
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.caption)
                                    .foregroundStyle(AGYTheme.textSecondary)
                            }
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(AGYTheme.surfaceElevated)
                        .overlay(RoundedRectangle(cornerRadius: 10).stroke(AGYTheme.border, lineWidth: 1))
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 5)
            }
        }
    }

    @ViewBuilder
    private var chatSlashCommandPopup: some View {
        if !matchingSlashCommands.isEmpty {
            SlashCommandPopupView(commands: matchingSlashCommands) { cmd in
                selectedSlashCommand = cmd
                draftText = stripSlashFilterPrefix(from: draftText, commands: activeSlashCommands)
                showSlashMenu = false
                isComposerFocused = true
            }
            .padding(.horizontal, 10)
            .padding(.bottom, 4)
            .transition(.opacity.combined(with: .move(edge: .bottom)))
        }
    }

    private var composerPlaceholder: String {
        if let cmd = selectedSlashCommand {
            if !selectedListItems.isEmpty {
                return "Instruction for /\(cmd.name) on \(selectedListItems.count) selected..."
            }
            return "Message for /\(cmd.name)... (optional)"
        }
        if !selectedListItems.isEmpty {
            return "Instruction for \(selectedListItems.count) selected (or tap mic)..."
        }
        return pendingAttachments.isEmpty ? "Ask anything or /command..." : "Comment on files..."
    }

    private var composerCard: some View {
        VStack(spacing: 8) {
            if let cmd = selectedSlashCommand {
                SelectedSlashCommandChipView(command: cmd) {
                    selectedSlashCommand = nil
                }
            }

            TextField(composerPlaceholder, text: $draftText, axis: .vertical)
                .font(.system(size: 14))
                .foregroundStyle(AGYTheme.textPrimary)
                .lineLimit(1...4)
                .focused($isComposerFocused)
                .submitLabel(.send)
                .onSubmit {
                    if TabletKeyboard.consumeHandledReturn() {
                        restoreComposerFocus()
                    } else {
                        triggerSendFromUI()
                    }
                }
                .hardwareReturnInsertsLineBreak(into: $draftText, plainReturnSends: true)

            HStack(spacing: 8) {
                composerAttachMenu

                composerSlashToggleButton

                ModelPickerPill(engine: liveChat.resolvedEngine, chatModel: ownModelBinding) { err in
                    bannerIsError = true
                    statusBanner = err
                }

                Spacer(minLength: 4)

                composerVoiceAndSendControls
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(AGYTheme.surface)
        .overlay(RoundedRectangle(cornerRadius: 16).stroke(AGYTheme.border, lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 16))
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(AGYTheme.bg)
    }

    private var composerAttachMenu: some View {
        Menu {
            if UIImagePickerController.isSourceTypeAvailable(.camera) {
                Button {
                    showCamera = true
                } label: {
                    Label("Take Photo", systemImage: "camera")
                }
            }
            Button {
                showPhotoPicker = true
            } label: {
                Label("Photos / Videos (multi-select)", systemImage: "photo.on.rectangle.angled")
            }
            Button {
                showFileImporter = true
            } label: {
                Label("Choose Files", systemImage: "doc.badge.plus")
            }
        } label: {
            ZStack(alignment: .topTrailing) {
                Image(systemName: "plus")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(pendingAttachments.isEmpty ? AGYTheme.textSecondary : AGYTheme.accent)
                    .frame(width: 28, height: 28)
                    .background(AGYTheme.surfaceElevated)
                    .clipShape(Circle())
                if !pendingAttachments.isEmpty {
                    Text("\(pendingAttachments.count)")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(.black)
                        .frame(width: 14, height: 14)
                        .background(AGYTheme.accent)
                        .clipShape(Circle())
                        .offset(x: 4, y: -3)
                }
            }
        }
        .disabled(isSending)
    }

    private var composerSlashToggleButton: some View {
        Button {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            if showSlashMenu || slashCommandFilterQuery(for: draftText) != nil {
                showSlashMenu = false
                if draftText == "/" { draftText = "" }
            } else {
                showSlashMenu = true
                Task { await client.fetchSlashCommands(projectId: liveChat.projectId, engine: liveChat.resolvedEngine) }
            }
        } label: {
            let isSlashActive = showSlashMenu || selectedSlashCommand != nil || slashCommandFilterQuery(for: draftText) != nil
            let slashAccent: Color = liveChat.isClaudeCode ? claudeBrandAccent : AGYTheme.accent
            Text("/")
                .font(.system(size: 14, weight: .bold, design: .monospaced))
                .foregroundStyle(isSlashActive ? Color.black : AGYTheme.textSecondary)
                .frame(width: 28, height: 28)
                .background(isSlashActive ? slashAccent : AGYTheme.surfaceElevated)
                .clipShape(Circle())
        }
        .disabled(isSending)
    }

    @ViewBuilder
    private var composerVoiceAndSendControls: some View {
        if voiceRecorder.isRecording {
            HStack(spacing: 6) {
                Button {
                    voiceRecorder.cancelRecording()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(AGYTheme.textSecondary)
                        .frame(width: 28, height: 28)
                        .background(AGYTheme.surfaceElevated)
                        .clipShape(Circle())
                }
                .buttonStyle(.plain)

                Button {
                    Task { await finishVoiceDictationIntoComposer() }
                } label: {
                    HStack(spacing: 5) {
                        Circle()
                            .fill(Color.white)
                            .frame(width: 6, height: 6)
                        Text(String(format: "%d:%02d", voiceRecorder.elapsedSeconds / 60, voiceRecorder.elapsedSeconds % 60))
                            .font(.system(size: 12, weight: .bold, design: .monospaced))
                        Image(systemName: "checkmark")
                            .font(.system(size: 11, weight: .bold))
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 10)
                    .frame(height: 30)
                    .background(Color.red)
                    .clipShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Stop recording and insert the transcript")
            }
        } else {
            let hasSelectedContext = !selectedListItems.isEmpty
            Button {
                Task {
                    let ok = await voiceRecorder.startRecording()
                    if !ok, let err = voiceRecorder.errorMessage {
                        bannerIsError = true
                        statusBanner = err
                        if voiceRecorder.permissionDenied {
                            showMicPermissionAlert = true
                        }
                    }
                }
            } label: {
                Group {
                    if isSendingVoice {
                        ProgressView()
                            .controlSize(.mini)
                            .tint(AGYTheme.accent)
                    } else {
                        Image(systemName: "mic.fill")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(hasSelectedContext ? AGYTheme.accent : AGYTheme.textPrimary)
                    }
                }
                .frame(width: 30, height: 30)
                .background(hasSelectedContext ? AGYTheme.accent.opacity(0.16) : AGYTheme.surfaceElevated)
                .overlay(
                    Circle()
                        .stroke(hasSelectedContext ? AGYTheme.accent.opacity(0.55) : Color.clear, lineWidth: 1)
                )
                .clipShape(Circle())
            }
            .buttonStyle(.plain)
            .disabled(isSending || isSendingVoice || !(client.isConnected || client.isCloudFallbackAllowed))
            .accessibilityLabel(hasSelectedContext ? "Record voice instruction for selected items" : "Record voice message")

            if liveChat.isWorking && canSend {
                Button {
                    UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                    triggerSendFromUI(forceSend: true)
                } label: {
                    HStack(spacing: 3.5) {
                        Image(systemName: "bolt.fill")
                            .font(.system(size: 10.5, weight: .bold))
                        Text("Now")
                            .font(.system(size: 11.5, weight: .bold))
                    }
                    .foregroundStyle(Color.black)
                    .padding(.horizontal, 9.5)
                    .frame(height: 30)
                    .background(Color.orange)
                    .clipShape(Capsule())
                }
                .buttonStyle(.plain)
                .disabled(isSending)
                .accessibilityLabel("Send immediately without queueing")
            }

            Button {
                triggerSendFromUI(forceSend: false)
            } label: {
                Group {
                    if isSending {
                        ProgressView()
                            .controlSize(.mini)
                            .tint(.white)
                    } else {
                        Image(systemName: "arrow.up")
                            .font(.system(size: 13, weight: .bold))
                            .foregroundStyle(canSend ? Color.black : AGYTheme.textMuted)
                    }
                }
                .frame(width: 30, height: 30)
                .background(canSend ? (liveChat.isClaudeCode ? claudeBrandAccent : AGYTheme.accent) : AGYTheme.surfaceElevated)
                .clipShape(Circle())
            }
            .disabled(isSending || !canSend)
            .contextMenu {
                if liveChat.isWorking && canSend {
                    Button {
                        triggerSendFromUI(forceSend: true)
                    } label: {
                        Label("Send Immediately", systemImage: "bolt.fill")
                    }
                    Button {
                        triggerSendFromUI(forceSend: false)
                    } label: {
                        Label("Queue After Turn", systemImage: "clock")
                    }
                }
            }
        }
    }

    private var canSubmitPendingAnswers: Bool {
        guard !pendingQuestions.isEmpty else { return false }
        for q in pendingQuestions {
            let hasOpt = !(selectedOptionsByQ[q.index] ?? []).isEmpty
            let hasWriteIn = !(writeInByQ[q.index] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            if hasOpt || hasWriteIn {
                return true
            }
        }
        return false
    }

    private func toolIconName(for label: String) -> String {
        let l = label.lowercased()
        if l.contains("read") || l.contains("view") { return "doc.text" }
        if l.contains("edit") || l.contains("write") || l.contains("creat") { return "pencil.line" }
        if l.contains("run") || l.contains("cmd") || l.contains("shell") { return "terminal" }
        if l.contains("search") || l.contains("grep") || l.contains("find") { return "magnifyingglass" }
        return "gearshape"
    }

    /// Finished turns keep their commentary behind one quiet line above the reply. A turn that
    /// stopped without a reply opens by itself, because the notes are all there is to read.
    private func workLogSection(_ msg: WatchMessage) -> some View {
        let key = msg.workLogId
        let isOpen = workLogOverrides[key] ?? !msg.hasText
        return VStack(alignment: .leading, spacing: 9) {
            Button {
                withAnimation(.easeInOut(duration: 0.18)) {
                    workLogOverrides[key] = !isOpen
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "list.bullet.indent")
                        .font(.system(size: 11, weight: .medium))
                    Text(workLogTitle(msg))
                        .font(.system(size: 12.5, weight: .medium))
                    Image(systemName: isOpen ? "chevron.down" : "chevron.right")
                        .font(.system(size: 9.5, weight: .semibold))
                    Spacer(minLength: 0)
                }
                .foregroundStyle(AGYTheme.textMuted)
                .padding(.vertical, 4)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint(isOpen ? "Hides the working notes" : "Shows the working notes")

            if isOpen {
                AGYWorkNotesList(notes: msg.notes, isLive: false)
            }
            if msg.hasText {
                Rectangle()
                    .fill(AGYTheme.divider)
                    .frame(height: 1)
                    .padding(.bottom, 3)
            }
        }
    }

    private func workLogTitle(_ msg: WatchMessage) -> String {
        let count = msg.notes.count
        var title = "Work log · \(count) \(count == 1 ? "note" : "notes")"
        if let first = msg.notes.first,
           let start = RelativeTimeParserCache.shared.date(from: first.timestamp),
           let end = RelativeTimeParserCache.shared.date(from: msg.timestamp) {
            let minutes = Int(end.timeIntervalSince(start) / 60)
            if minutes >= 60 {
                title += " · \(minutes / 60)h \(minutes % 60)m"
            } else if minutes >= 1 {
                title += " · \(minutes)m"
            }
        }
        return title
    }

    @ViewBuilder
    private var liveThinkingCard: some View {
        let liveNotes = liveNotesMessage?.notes ?? []
        let hasThinkingDetails = !liveThinking.isEmpty || !liveTools.isEmpty || !liveNotes.isEmpty
        VStack(alignment: .leading, spacing: 9) {
            Button {
                guard hasThinkingDetails else { return }
                withAnimation(.easeInOut(duration: 0.18)) {
                    isThinkingExpanded.toggle()
                }
            } label: {
                HStack(spacing: 8) {
                    let cardLabel: String = {
                        if liveChat.activeSubagents > 0 {
                            let noun = liveChat.activeSubagents == 1 ? "subagent" : "subagents"
                            return "Working · \(liveChat.activeSubagents) \(noun)"
                        }
                        if liveThinking.isEmpty && !liveChat.currentAction.isEmpty && liveChat.isWorking {
                            return liveChat.currentAction
                        }
                        return liveNotes.isEmpty ? "Thinking" : "Working"
                    }()
                    AGYShimmerLabel(text: cardLabel)
                        .lineLimit(1)

                    if !liveTools.isEmpty && !isThinkingExpanded {
                        Text("· \(liveTools.count)")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(AGYTheme.textMuted)
                    }

                    Spacer()

                    if hasThinkingDetails {
                        Image(systemName: isThinkingExpanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(AGYTheme.textMuted)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isThinkingExpanded && hasThinkingDetails {
                if !liveNotes.isEmpty {
                    AGYWorkNotesList(notes: liveNotes, isLive: true)
                }

                if !liveTools.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(Array(liveTools.enumerated()), id: \.offset) { _, tool in
                                HStack(spacing: 5) {
                                    Image(systemName: toolIconName(for: tool))
                                        .font(.system(size: 10, weight: .medium))
                                        .foregroundStyle(AGYTheme.textMuted)
                                    Text(tool)
                                        .font(.system(size: 11.5, weight: .medium))
                                        .foregroundStyle(AGYTheme.textPrimary.opacity(0.84))
                                        .lineLimit(1)
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(AGYTheme.surfaceElevated)
                                .overlay(
                                    RoundedRectangle(cornerRadius: 7)
                                        .stroke(AGYTheme.border, lineWidth: 1)
                                )
                                .clipShape(RoundedRectangle(cornerRadius: 7))
                            }
                        }
                    }
                }

                if !liveThinking.isEmpty {
                    HStack(alignment: .top, spacing: 10) {
                        Capsule()
                            .fill(
                                LinearGradient(
                                    colors: [AGYTheme.accent.opacity(0.42), Color.white.opacity(0.06)],
                                    startPoint: .top,
                                    endPoint: .bottom
                                )
                            )
                            .frame(width: 2)
                            .padding(.vertical, 2)

                        AGYLiveThinkingText(text: liveThinking)
                    }
                }
            }
        }
        .padding(.horizontal, 13)
        .padding(.vertical, 11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(AGYTheme.surface)
        .overlay(
            RoundedRectangle(cornerRadius: 14)
                .stroke(AGYTheme.border, lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 14))
    }

    @ViewBuilder
    private func agentErrorRetryCard(_ err: AgentErrorInfo) -> some View {
        let errorAccent = Color(red: 0.96, green: 0.36, blue: 0.36)
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 7) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(errorAccent)
                Text(err.title.isEmpty ? "Agent terminated due to error" : err.title)
                    .font(.system(size: 13.5, weight: .bold))
                    .foregroundStyle(AGYTheme.textPrimary)
                    .lineLimit(1)
                Spacer()
            }

            if !err.message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Text(err.message)
                    .font(.system(size: 13))
                    .foregroundStyle(AGYTheme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }

            HStack(spacing: 8) {
                Button {
                    UIPasteboard.general.string = err.message
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    copiedErrorFeedback = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) {
                        copiedErrorFeedback = false
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: copiedErrorFeedback ? "checkmark" : "doc.on.doc")
                            .font(.system(size: 11, weight: .semibold))
                        Text(copiedErrorFeedback ? "Copied!" : "Copy")
                            .font(.system(size: 12, weight: .semibold))
                    }
                    .foregroundStyle(copiedErrorFeedback ? Color.green : AGYTheme.textSecondary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .background(AGYTheme.surfaceElevated)
                    .overlay(
                        RoundedRectangle(cornerRadius: 10)
                            .stroke(AGYTheme.border, lineWidth: 1)
                    )
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                }
                .buttonStyle(.plain)

                Spacer(minLength: 4)

                let fallbackEngine = liveChat.resolvedEngine.opposite
                let fallbackAccent: Color = fallbackEngine == .claudeCode ? claudeBrandAccent : AGYTheme.accent
                Button {
                    guard !isHandingOff else { return }
                    Task { await performEngineHandoff() }
                } label: {
                    HStack(spacing: 5) {
                        if isHandingOff {
                            ProgressView()
                                .controlSize(.small)
                                .tint(.black)
                        } else {
                            Image(systemName: "arrow.triangle.2.circlepath")
                                .font(.system(size: 11.5, weight: .bold))
                        }
                        Text(isHandingOff ? "Switching..." : "Continue in \(fallbackEngine.shortLabel)")
                            .font(.system(size: 12.5, weight: .bold))
                            .lineLimit(1)
                    }
                    .foregroundStyle(Color.black)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8.5)
                    .background(fallbackAccent)
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                }
                .buttonStyle(.plain)
                .disabled(isHandingOff || isRetryingError)

                Button {
                    guard !isRetryingError else { return }
                    Task { await retryFromErrorCard() }
                } label: {
                    HStack(spacing: 5) {
                        if isRetryingError {
                            ProgressView()
                                .controlSize(.small)
                                .tint(.white)
                        } else {
                            Image(systemName: "arrow.clockwise")
                                .font(.system(size: 12, weight: .bold))
                        }
                        Text(isRetryingError ? "Retrying..." : "Retry")
                            .font(.system(size: 13, weight: .bold))
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8.5)
                    .background(errorAccent)
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                }
                .buttonStyle(.plain)
                .disabled(isRetryingError || isHandingOff)
            }
        }
        .padding(13)
        .background(errorAccent.opacity(0.10))
        .overlay(
            RoundedRectangle(cornerRadius: 14)
                .stroke(errorAccent.opacity(0.42), lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 14))
    }

    private func performEngineHandoff() async {
        guard !isHandingOff else { return }
        isHandingOff = true
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        let targetEngine = liveChat.resolvedEngine.opposite
        bannerIsError = false
        statusBanner = "Handing off to \(targetEngine.label)..."
        let res = await client.handoffChat(
            chatId: liveChat.id,
            projectId: liveChat.projectId,
            targetEngine: targetEngine
        )
        isHandingOff = false
        if res.ok, let newCid = res.newChatId, !newCid.isEmpty {
            statusBanner = nil
            client.routeToChat(chatId: newCid)
        } else {
            bannerIsError = true
            statusBanner = res.error ?? "Failed to hand off to \(targetEngine.label)"
        }
    }

    private func retryFromErrorCard() async {
        guard !isRetryingError else { return }
        isRetryingError = true
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        let baselineId = messages.last(where: { !$0.isUser })?.id
        let res = await client.retryChat(chatId: liveChat.id, projectId: liveChat.projectId)
        isRetryingError = false
        if res.ok {
            agentError = nil
            awaitingBaselineAssistantId = baselineId
            awaitingObservedRunning = false
            awaitingAgentResponseSince = Date()
            statusBanner = nil
            try? await Task.sleep(nanoseconds: 450_000_000)
            await loadMessages(forceFresh: true)
        } else {
            bannerIsError = true
            statusBanner = res.error ?? "Failed to retry"
        }
    }

    @ViewBuilder
    private var pendingQuestionsCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 7) {
                Image(systemName: "exclamationmark.bubble.fill")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.orange)
                Text(pendingQuestions.count > 1 ? "Agent is waiting for reply (\(pendingQuestions.count) questions)" : "Agent is waiting for your reply")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(.orange)
                Spacer()
            }

            ForEach(pendingQuestions) { q in
                VStack(alignment: .leading, spacing: 8) {
                    HStack(alignment: .top, spacing: 6) {
                        if pendingQuestions.count > 1 {
                            Text("\(q.index + 1).")
                                .font(.system(size: 13, weight: .bold))
                                .foregroundStyle(.orange)
                        }
                        Text(q.question)
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(AGYTheme.textPrimary)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    if q.isMultiSelect {
                        Text("Multiple options can be selected")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(AGYTheme.textSecondary)
                    }

                    VStack(spacing: 6) {
                        ForEach(Array(q.options.enumerated()), id: \.offset) { optIdx, optText in
                            let isSelected = (selectedOptionsByQ[q.index] ?? []).contains(optIdx)
                            Button {
                                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                var set = selectedOptionsByQ[q.index] ?? []
                                if q.isMultiSelect {
                                    if set.contains(optIdx) {
                                        set.remove(optIdx)
                                    } else {
                                        set.insert(optIdx)
                                    }
                                } else {
                                    set = [optIdx]
                                    writeInByQ[q.index] = ""
                                }
                                selectedOptionsByQ[q.index] = set
                            } label: {
                                HStack(alignment: .top, spacing: 9) {
                                    Image(systemName: q.isMultiSelect
                                        ? (isSelected ? "checkmark.square.fill" : "square")
                                        : (isSelected ? "largecircle.fill.circle" : "circle"))
                                        .font(.system(size: 15, weight: .semibold))
                                        .foregroundStyle(isSelected ? .orange : AGYTheme.textSecondary)
                                        .padding(.top, 1)

                                    Text(optText)
                                        .font(.system(size: 13.5, weight: isSelected ? .semibold : .regular))
                                        .foregroundStyle(isSelected ? AGYTheme.textPrimary : AGYTheme.textSecondary)
                                        .multilineTextAlignment(.leading)
                                        .fixedSize(horizontal: false, vertical: true)

                                    Spacer(minLength: 4)
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 9)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(isSelected ? Color.orange.opacity(0.18) : AGYTheme.surfaceElevated)
                                .overlay(
                                    RoundedRectangle(cornerRadius: 11)
                                        .stroke(isSelected ? Color.orange.opacity(0.7) : AGYTheme.border, lineWidth: 1)
                                )
                                .clipShape(RoundedRectangle(cornerRadius: 11))
                            }
                            .buttonStyle(.plain)
                            .disabled(isSubmittingAnswer)
                        }
                    }

                    // Custom write-in option
                    TextField("Or type your own answer...", text: Binding(
                        get: { writeInByQ[q.index] ?? "" },
                        set: { newVal in
                            writeInByQ[q.index] = newVal
                            if !newVal.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !q.isMultiSelect {
                                selectedOptionsByQ[q.index] = []
                            }
                        }
                    ), axis: .vertical)
                    .font(.system(size: 13))
                    .foregroundStyle(AGYTheme.textPrimary)
                    .lineLimit(1...3)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .background(AGYTheme.bg)
                    .overlay(RoundedRectangle(cornerRadius: 10).stroke(AGYTheme.border, lineWidth: 1))
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                    .disabled(isSubmittingAnswer)
                }

                if q.index < pendingQuestions.count - 1 {
                    Rectangle().fill(AGYTheme.divider).frame(height: 1)
                }
            }

            HStack(spacing: 8) {
                Button {
                    Task { await skipPendingQuestion() }
                } label: {
                    Text("Skip")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(AGYTheme.textSecondary)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 9)
                        .background(AGYTheme.surfaceElevated)
                        .overlay(RoundedRectangle(cornerRadius: 11).stroke(AGYTheme.border, lineWidth: 1))
                        .clipShape(RoundedRectangle(cornerRadius: 11))
                }
                .buttonStyle(.plain)
                .disabled(isSubmittingAnswer)

                Button {
                    Task { await submitPendingAnswers() }
                } label: {
                    HStack(spacing: 6) {
                        if isSubmittingAnswer {
                            ProgressView()
                                .controlSize(.mini)
                                .tint(.black)
                        } else {
                            Image(systemName: "paperplane.fill")
                                .font(.system(size: 12, weight: .bold))
                        }
                        Text(isSubmittingAnswer ? "Sending..." : "Submit Answer")
                            .font(.system(size: 13.5, weight: .bold))
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 9)
                    .background(canSubmitPendingAnswers ? Color.orange : AGYTheme.surfaceElevated)
                    .foregroundStyle(canSubmitPendingAnswers ? Color.black : AGYTheme.textMuted)
                    .clipShape(RoundedRectangle(cornerRadius: 11))
                }
                .buttonStyle(.plain)
                .disabled(isSubmittingAnswer || !canSubmitPendingAnswers)
            }
        }
        .padding(12)
        .background(Color.orange.opacity(0.08))
        .overlay(RoundedRectangle(cornerRadius: 15).stroke(Color.orange.opacity(0.45), lineWidth: 1.2))
        .clipShape(RoundedRectangle(cornerRadius: 15))
    }

    private func submitPendingAnswers() async {
        guard !pendingQuestions.isEmpty else { return }
        isComposerFocused = false
        isSubmittingAnswer = true
        statusBanner = nil

        let payload: [QuestionAnswerPayload] = pendingQuestions.map { q in
            let indices = Array((selectedOptionsByQ[q.index] ?? []).sorted())
            let writeIn = (writeInByQ[q.index] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let isSkip = indices.isEmpty && writeIn.isEmpty
            return QuestionAnswerPayload(optionIndices: indices, writeIn: writeIn, skip: isSkip)
        }

        let res = await client.answerQuestion(
            chatId: liveChat.id,
            projectId: liveChat.projectId,
            answers: payload,
            questionId: pendingQuestions.first?.questionId
        )

        isSubmittingAnswer = false
        if res.isAccepted {
            bannerIsError = false
            statusBanner = "✓ Answer sent to agent"
            pendingQuestions = []
            selectedOptionsByQ = [:]
            writeInByQ = [:]
            beginOptimisticThinking()
            try? await Task.sleep(nanoseconds: 150_000_000)
            await loadMessages(forceFresh: true)
        } else {
            bannerIsError = true
            statusBanner = QuestionApproval.message(for: res, action: .answer, onCloud: client.isUsingCloudFallback)
            await loadMessages(forceFresh: true)
        }
    }

    private func skipPendingQuestion() async {
        isSubmittingAnswer = true
        statusBanner = nil
        let res = await client.answerQuestion(
            chatId: liveChat.id,
            projectId: liveChat.projectId,
            answers: [],
            action: "skip",
            questionId: pendingQuestions.first?.questionId
        )
        isSubmittingAnswer = false
        if res.isAccepted {
            bannerIsError = false
            statusBanner = "✓ Question skipped"
            pendingQuestions = []
            selectedOptionsByQ = [:]
            writeInByQ = [:]
            beginOptimisticThinking()
            try? await Task.sleep(nanoseconds: 150_000_000)
            await loadMessages(forceFresh: true)
        } else {
            bannerIsError = true
            statusBanner = QuestionApproval.message(for: res, action: .skip, onCloud: client.isUsingCloudFallback)
            await loadMessages(forceFresh: true)
        }
    }

    private var statusColor: Color {
        if liveChat.hasError || effectiveAgentError != nil {
            return Color(red: 0.96, green: 0.36, blue: 0.36)
        }
        switch liveChat.phase {
        case "waitingForUser": return .orange
        case "running":        return AGYTheme.accent
        case "completed":      return .green
        case "backgroundTask": return .purple
        default:               return AGYTheme.textMuted
        }
    }

    private var effectiveStatusColor: Color {
        if isOptimisticallyThinking && !liveChat.isWorking {
            return AGYTheme.accent
        }
        return statusColor
    }

    /// Chat title for the slim header, dropped when it carries nothing the row does not already show.
    private var displayChatTitle: String? {
        let raw = liveChat.title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return nil }
        let placeholders = ["chat", "untitled", "claude code session", "new chat", "no title"]
        guard !placeholders.contains(raw.lowercased()) else { return nil }
        guard raw.caseInsensitiveCompare(liveChat.projectName) != .orderedSame else { return nil }
        return raw
    }

    private var effectivePhaseLabel: String {
        if isOptimisticallyThinking && !liveChat.isWorking {
            return "Thinking..."
        }
        return liveChat.phaseLabel
    }

    private func beginOptimisticThinking() {
        agentError = nil
        awaitingAgentResponseSince = Date()
        awaitingBaselineAssistantId = messages.last(where: { !$0.isUser })?.id
        awaitingObservedRunning = liveChat.isWorking
    }

    private func clearOptimisticThinking() {
        awaitingAgentResponseSince = nil
        awaitingBaselineAssistantId = nil
        awaitingObservedRunning = false
    }

    private var canSend: Bool {
        selectedSlashCommand != nil
            || !pendingAttachments.isEmpty
            || !selectedListItems.isEmpty
            || !draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func restoreSavedChatStateIfNeeded() {
        guard !hasLoadedDraft else { return }
        guard client.didRestoreDrafts else { return }
        hasLoadedDraft = true
        let saved = client.loadChatState(for: chat.id)
        if draftText.isEmpty && !saved.text.isEmpty {
            draftText = saved.text
        }
        if selectedSlashCommand == nil, let cmdName = saved.slashCommandName {
            selectedSlashCommand = activeSlashCommands.first(where: { $0.name == cmdName })
        }
        if pendingAttachments.isEmpty && !saved.attachments.isEmpty {
            pendingAttachments = saved.attachments
        }
        if selectedListItems.isEmpty && !saved.selectedListItems.isEmpty {
            selectedListItems = saved.selectedListItems
        }
        if selectingMessageIds.isEmpty && !saved.selectingMessageIds.isEmpty {
            selectingMessageIds = saved.selectingMessageIds
        }
        if selectedOptionsByQ.isEmpty && !saved.selectedOptionsByQ.isEmpty {
            selectedOptionsByQ = saved.selectedOptionsByQ
        }
        if writeInByQ.isEmpty && !saved.writeInByQ.isEmpty {
            writeInByQ = saved.writeInByQ
        }
    }

    private func persistCurrentChatDraftState(immediate: Bool) {
        guard hasLoadedDraft || client.didRestoreDrafts else { return }
        hasLoadedDraft = true
        client.saveChatState(
            chatId: chat.id,
            projectId: liveChat.projectId,
            text: draftText,
            slashCommandName: selectedSlashCommand?.name,
            attachments: pendingAttachments,
            selectedListItems: selectedListItems,
            selectingMessageIds: selectingMessageIds,
            selectedOptionsByQ: selectedOptionsByQ,
            writeInByQ: writeInByQ,
            immediate: immediate
        )
    }

    private func stopGenerationFromUI() async {
        isStopping = true
        statusBanner = nil
        clearOptimisticThinking()
        let res = await client.stopChat(chatId: liveChat.id, projectId: liveChat.projectId)
        isStopping = false
        if res.ok {
            bannerIsError = false
            statusBanner = "✓ Generation stopped"
            try? await Task.sleep(nanoseconds: 180_000_000)
            await loadMessages(forceFresh: true)
        } else {
            bannerIsError = true
            statusBanner = res.error ?? "Failed to stop"
        }
    }

    private func sendQueuedImmediately(_ q: QueuedMessage) async {
        sendingQueuedId = q.id
        statusBanner = nil
        let res = await client.sendQueuedMessageNow(
            chatId: liveChat.id,
            projectId: liveChat.projectId,
            text: q.text
        )
        sendingQueuedId = nil
        if res.ok {
            queuedMessages.removeAll { $0.id == q.id }
            bannerIsError = false
            statusBanner = "✓ Sent immediately"
            beginOptimisticThinking()
            try? await Task.sleep(nanoseconds: 300_000_000)
            await loadMessages(forceFresh: true)
        } else {
            bannerIsError = true
            statusBanner = res.error ?? "Failed to force-send queued message"
            await loadMessages(forceFresh: true)
        }
    }

    private func returnQueuedToComposer(_ q: QueuedMessage) async {
        cancellingQueuedId = q.id
        statusBanner = nil
        let res = await client.cancelQueuedMessage(
            chatId: liveChat.id,
            projectId: liveChat.projectId,
            text: q.text
        )
        cancellingQueuedId = nil
        if res.ok {
            queuedMessages.removeAll { $0.id == q.id }
            if !q.text.isEmpty {
                if draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    draftText = q.text
                } else {
                    draftText = "\(q.text)\n\(draftText)"
                }
            }
            persistCurrentChatDraftState(immediate: true)
            isComposerFocused = true
            try? await Task.sleep(nanoseconds: 250_000_000)
            await loadMessages(forceFresh: true)
        } else {
            bannerIsError = true
            statusBanner = res.error ?? "Failed to return queued message"
            await loadMessages(forceFresh: true)
        }
    }

    private func preferredVoiceLanguage() -> String {
        let cyrillicContext = selectedListItems.map(\.plainText).joined(separator: " ")
            + " " + draftText
            + " " + (messages.suffix(4).map(\.text).joined(separator: " "))
        if cyrillicContext.range(of: #"\p{Cyrillic}"#, options: .regularExpression) != nil {
            return "ru-RU"
        }
        return Locale.preferredLanguages.first ?? "en-US"
    }

    private func selectionOrderMap(forMessageId msgId: String) -> [String: Int] {
        guard !selectedListItems.isEmpty else { return [:] }
        var map: [String: Int] = [:]
        for (idx, item) in selectedListItems.enumerated() where item.messageId == msgId {
            map[item.key] = idx + 1
        }
        return map
    }

    private func toggleSelectedListItem(_ item: AGYSelectableListItem) {
        if let existingIdx = selectedListItems.firstIndex(where: { $0.key == item.key }) {
            selectedListItems.remove(at: existingIdx)
            if selectedListItems.isEmpty {
                isSelectedItemsTrayExpanded = false
            }
        } else {
            selectedListItems.append(item)
        }
    }

    private func setListItemSelected(_ item: AGYSelectableListItem, selected: Bool) {
        if selected {
            if !selectedListItems.contains(where: { $0.key == item.key }) {
                selectedListItems.append(item)
            }
        } else {
            selectedListItems.removeAll { $0.key == item.key }
            if selectedListItems.isEmpty {
                isSelectedItemsTrayExpanded = false
            }
        }
    }

    private func activateSelectionForMessage(msgId: String, items: [AGYSelectableListItem], initialBlockId: Int?) {
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        withAnimation(.easeOut(duration: 0.16)) {
            selectingMessageIds.insert(msgId)
            if let blockId = initialBlockId,
               let target = items.first(where: { $0.blockId == blockId }) {
                setListItemSelected(target, selected: true)
            }
        }
    }

    @ViewBuilder
    private func messageListSelectionHeader(
        msgId: String,
        items: [AGYSelectableListItem],
        selectedCount: Int
    ) -> some View {
        let allSelected = !items.isEmpty && selectedCount == items.count
        HStack(spacing: 8) {
            Image(systemName: "checklist")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(AGYTheme.accent)
            Text("Tap or slide checkboxes")
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(AGYTheme.textSecondary)
                .lineLimit(1)

            Spacer(minLength: 4)

            Button {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                if allSelected {
                    let msgKeys = Set(items.map(\.key))
                    selectedListItems.removeAll { msgKeys.contains($0.key) }
                    if selectedListItems.isEmpty {
                        isSelectedItemsTrayExpanded = false
                    }
                } else {
                    for item in items where !selectedListItems.contains(where: { $0.key == item.key }) {
                        selectedListItems.append(item)
                    }
                }
            } label: {
                Text(allSelected ? "None" : "All (\(items.count))")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(AGYTheme.textPrimary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(AGYTheme.surfaceElevated)
                    .overlay(Capsule().stroke(AGYTheme.border, lineWidth: 1))
                    .clipShape(Capsule())
            }
            .buttonStyle(.plain)

            Button {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                scrollController.lockViewport(collapsingMessageIds: [msgId], duration: 0.45)
                withAnimation(.easeInOut(duration: 0.16)) {
                    selectingMessageIds.remove(msgId)
                }
            } label: {
                Text("Done")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(.black)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(AGYTheme.accent)
                    .clipShape(Capsule())
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 6)
        .background(AGYTheme.surface)
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(AGYTheme.accent.opacity(0.32), lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }

    @ViewBuilder
    private func messageSelectPillButton(
        msgId: String,
        totalCount: Int,
        selectedCount: Int,
        isSelecting: Bool
    ) -> some View {
        let isHighlighted = isSelecting || selectedCount > 0
        Button {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            if selectingMessageIds.contains(msgId) {
                scrollController.lockViewport(collapsingMessageIds: [msgId], duration: 0.45)
            }
            withAnimation(.easeInOut(duration: 0.16)) {
                if selectingMessageIds.contains(msgId) {
                    selectingMessageIds.remove(msgId)
                } else {
                    selectingMessageIds.insert(msgId)
                }
            }
        } label: {
            HStack(spacing: 4.5) {
                Image(systemName: isSelecting ? "checkmark" : "checklist")
                    .font(.system(size: 10.5, weight: .semibold))
                Text(
                    isSelecting
                        ? "Done"
                        : (selectedCount > 0 ? "\(selectedCount) selected" : "Select (\(totalCount))")
                )
                .font(.system(size: 11, weight: .semibold))
            }
            .foregroundStyle(isSelecting ? Color.black : (isHighlighted ? AGYTheme.accent : AGYTheme.textSecondary))
            .padding(.horizontal, 8.5)
            .padding(.vertical, 4)
            .background(
                isSelecting
                    ? AGYTheme.accent
                    : (isHighlighted ? AGYTheme.accent.opacity(0.14) : AGYTheme.surfaceElevated)
            )
            .overlay(
                Capsule().stroke(
                    isSelecting ? Color.clear : (isHighlighted ? AGYTheme.accent.opacity(0.45) : AGYTheme.border),
                    lineWidth: 1
                )
            )
            .clipShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(isSelecting ? "Finish item selection" : "Select list items")
    }

    private func formatSelectedItemsMarkdown(_ items: [AGYSelectableListItem]) -> String {
        guard !items.isEmpty else { return "" }
        let lines = items.enumerated().map { idx, item in
            "\(idx + 1). \(item.plainText)"
        }
        return "Selected items:\n" + lines.joined(separator: "\n")
    }

    private func composePromptWithSelectedItems(
        slashCommand: WatchSlashCommand?,
        selectedItems: [AGYSelectableListItem],
        userInstruction: String
    ) -> String {
        let trimmedInstruction = userInstruction.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !selectedItems.isEmpty else {
            return composePromptWithSlashCommand(slashCommand, text: trimmedInstruction)
        }
        let itemsBlock = formatSelectedItemsMarkdown(selectedItems)
        if let cmd = slashCommand {
            let head = composePromptWithSlashCommand(cmd, text: trimmedInstruction)
            return "\(head)\n\n\(itemsBlock)"
        }
        if trimmedInstruction.hasPrefix("/") {
            return "\(trimmedInstruction)\n\n\(itemsBlock)"
        }
        if trimmedInstruction.isEmpty {
            return itemsBlock
        }
        return "\(itemsBlock)\n\n\(trimmedInstruction)"
    }

    private func insertSelectedItemsIntoComposer() {
        guard !selectedListItems.isEmpty else { return }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        let count = selectedListItems.count
        let formatted = formatSelectedItemsMarkdown(selectedListItems)
        let current = draftText.trimmingCharacters(in: .whitespacesAndNewlines)
        if current.isEmpty {
            draftText = formatted + "\n\n"
        } else {
            draftText = "\(formatted)\n\n\(current)"
        }
        scrollController.lockViewport(collapsingMessageIds: selectingMessageIds, duration: 0.5)
        selectedListItems.removeAll()
        selectingMessageIds.removeAll()
        isSelectedItemsTrayExpanded = false
        isComposerFocused = true
        bannerIsError = false
        let msg = "Inserted \(count) item\(count == 1 ? "" : "s")"
        statusBanner = msg
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            if statusBanner == msg { statusBanner = nil }
        }
    }

    private func copySelectedItemsToClipboard() {
        guard !selectedListItems.isEmpty else { return }
        let count = selectedListItems.count
        let lines = selectedListItems.enumerated().map { idx, item in
            "\(idx + 1). \(item.plainText)"
        }.joined(separator: "\n")
        UIPasteboard.general.string = lines
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        bannerIsError = false
        let msg = "Copied \(count) item\(count == 1 ? "" : "s")"
        statusBanner = msg
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            if statusBanner == msg { statusBanner = nil }
        }
    }

    /// Dictation inside an open chat: the transcript lands in the composer as text so it can be
    /// edited, appended to or combined with selected items before the user taps send.
    private func finishVoiceDictationIntoComposer() async {
        guard let audioData = voiceRecorder.stopAndReadData(), !audioData.isEmpty else {
            bannerIsError = true
            statusBanner = "Recording is empty"
            return
        }

        isSendingVoice = true
        statusBanner = nil
        let res = await client.sendVoice(
            chatId: liveChat.id,
            projectId: liveChat.projectId,
            audioData: audioData,
            lang: preferredVoiceLanguage(),
            command: nil,
            transcribeOnly: true
        )
        isSendingVoice = false

        let spoken = (res.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard res.ok, !spoken.isEmpty else {
            bannerIsError = true
            statusBanner = res.error ?? "Speech not recognized"
            return
        }

        guard res.transcribedOnly else {
            // An older runtime ignored transcribeOnly and already delivered the message.
            bannerIsError = false
            statusBanner = "✓ \"\(spoken)\""
            didPositionInitialMessages = true
            await loadMessages(forceFresh: true)
            return
        }

        let current = draftText.trimmingCharacters(in: .whitespacesAndNewlines)
        draftText = current.isEmpty ? spoken : "\(current) \(spoken)"
        isComposerFocused = true
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }

    private static func mergeSessionMessages(existing: [WatchMessage], incoming: [WatchMessage]) -> [WatchMessage] {
        guard !existing.isEmpty, let firstIncoming = incoming.first else {
            return incoming
        }
        let secondIncomingId = incoming.dropFirst().first?.id
        var overlapIdx: Int?
        if let secondId = secondIncomingId {
            for idx in existing.indices where existing[idx].id == firstIncoming.id {
                if idx + 1 < existing.count {
                    if existing[idx + 1].id == secondId {
                        overlapIdx = idx
                        break
                    }
                } else {
                    overlapIdx = idx
                    break
                }
            }
        }
        if overlapIdx == nil {
            overlapIdx = existing.firstIndex(where: { $0.id == firstIncoming.id })
        }
        guard let matchIdx = overlapIdx, matchIdx > 0 else {
            return incoming
        }
        let preservedHead = existing[..<matchIdx]
        var merged = Array(preservedHead) + incoming
        let maxInSessionMessages = 120
        if merged.count > maxInSessionMessages {
            merged.removeFirst(merged.count - maxInSessionMessages)
        }
        return merged
    }

    private var canLoadEarlierMessages: Bool {
        // A short thread came back whole, so only offer history once a full window is on screen
        !reachedHistoryStart && messages.count >= Self.baseHistoryDepth
    }

    @ViewBuilder
    private func loadEarlierMessagesButton(proxy: ScrollViewProxy) -> some View {
        Button {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            Task { await loadEarlierMessages(proxy: proxy) }
        } label: {
            HStack(spacing: 7) {
                if isLoadingEarlier {
                    ProgressView().controlSize(.mini)
                } else {
                    Image(systemName: "clock.arrow.circlepath")
                        .font(.system(size: 12, weight: .semibold))
                }
                Text(isLoadingEarlier ? "Loading history" : "Load earlier messages")
                    .font(.system(size: 12.5, weight: .semibold))
            }
            .foregroundStyle(AGYTheme.textSecondary)
            .padding(.horizontal, 13)
            .padding(.vertical, 7)
            .background(AGYTheme.surfaceElevated)
            .overlay(Capsule().stroke(AGYTheme.border, lineWidth: 1))
            .clipShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(isLoadingEarlier)
        .frame(maxWidth: .infinity)
        .padding(.bottom, 2)
        .id("load-earlier-history")
    }

    /// Pulls an older slice of the same thread and splices it above what is already on screen,
    /// keeping the reader's position on the message that used to be at the top.
    private func loadEarlierMessages(proxy: ScrollViewProxy) async {
        guard !isLoadingEarlier, !reachedHistoryStart else { return }
        let nextDepth = min(historyDepth + Self.historyDepthStep, Self.maxHistoryDepth)
        guard nextDepth > historyDepth else {
            reachedHistoryStart = true
            return
        }
        isLoadingEarlier = true
        defer { isLoadingEarlier = false }

        guard let stream = await client.fetchChatStream(chatId: chat.id, limit: nextDepth) else { return }
        let deeper = stream.messages
        historyDepth = nextDepth
        if deeper.count < nextDepth || nextDepth >= Self.maxHistoryDepth {
            reachedHistoryStart = true
        }
        let anchorId = messages.first?.id
        let merged = Self.mergeSessionMessages(existing: deeper, incoming: messages)
        guard merged != messages else { return }
        didPositionInitialMessages = true
        messages = merged
        guard let anchorId else { return }
        DispatchQueue.main.async {
            var tx = Transaction()
            tx.disablesAnimations = true
            withTransaction(tx) {
                proxy.scrollTo(anchorId, anchor: .top)
            }
        }
    }

    private func loadMessages(forceFresh: Bool = false) async {
        let result = await client.fetchChatStreamDelta(chatId: chat.id, limit: Self.baseHistoryDepth, useETag: !forceFresh)
        switch result {
        case .notModified:
            if let since = self.awaitingAgentResponseSince {
                let isCurrentlyActive = self.liveChat.isWorking || !self.liveThinking.isEmpty || !self.liveTools.isEmpty
                if isCurrentlyActive {
                    self.awaitingObservedRunning = true
                }
                if (self.awaitingObservedRunning && !isCurrentlyActive)
                    || Date().timeIntervalSince(since) >= 25 {
                    self.clearOptimisticThinking()
                }
            }
            if isLoading {
                isLoading = false
            }
            return
        case .failed:
            return
        case .updated(let stream):
            let mergedMessages = Self.mergeSessionMessages(existing: self.messages, incoming: stream.messages)
            if self.messages != mergedMessages {
                self.messages = mergedMessages
            }
            let nextThinking = stream.liveThinking ?? ""
            if self.liveThinking != nextThinking {
                self.liveThinking = nextThinking
            }
            let nextTools = stream.liveTools ?? []
            if self.liveTools != nextTools {
                self.liveTools = nextTools
            }
            let nextQueued = stream.queuedMessages ?? []
            if self.queuedMessages != nextQueued {
                self.queuedMessages = nextQueued
            }
            let incoming = stream.pendingQuestions ?? []
            if incoming != self.pendingQuestions {
                // Options ticked for the previous question must not carry over to the next one.
                let shownId = self.pendingQuestions.first?.questionId
                let isAnotherQuestion = shownId != nil && !incoming.isEmpty && incoming.first?.questionId != shownId
                self.pendingQuestions = incoming
                if isAnotherQuestion || (incoming.isEmpty && !self.liveChat.isWaiting) {
                    self.selectedOptionsByQ = [:]
                    self.writeInByQ = [:]
                }
            }
            let nextError = self.liveChat.isWorking ? nil : stream.agentError
            if nextError != self.agentError {
                self.agentError = nextError
            }
            if let since = self.awaitingAgentResponseSince {
                let latestAssistantId = stream.messages.last(where: { !$0.isUser })?.id
                let gotNewAssistantReply = (latestAssistantId != nil && latestAssistantId != self.awaitingBaselineAssistantId)
                let isCurrentlyActive = self.liveChat.isWorking || !self.liveThinking.isEmpty || !self.liveTools.isEmpty
                if isCurrentlyActive {
                    self.awaitingObservedRunning = true
                }
                if !incoming.isEmpty
                    || nextError != nil
                    || gotNewAssistantReply
                    || (self.awaitingObservedRunning && !isCurrentlyActive)
                    || Date().timeIntervalSince(since) >= 25 {
                    self.clearOptimisticThinking()
                }
            }
            if self.isLoading {
                self.isLoading = false
            }
        }
    }

    private func loadPickedPhotos(_ items: [PhotosPickerItem]) async {
        defer { selectedPhotoItems = [] }
        for (idx, item) in items.enumerated() {
            let result = await preparePickedPhotoAttachment(from: item, index: idx)
            if let attachment = result.attachment {
                self.pendingAttachments.append(attachment)
                self.bannerIsError = false
                self.statusBanner = nil
            } else if let err = result.error {
                self.bannerIsError = true
                self.statusBanner = err
            }
        }
    }

    private func handleImportedFiles(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            Task.detached(priority: .userInitiated) {
                for url in urls {
                    let accessed = url.startAccessingSecurityScopedResource()
                    defer { if accessed { url.stopAccessingSecurityScopedResource() } }
                    if let data = try? Data(contentsOf: url), !data.isEmpty {
                        if data.count > 30 * 1024 * 1024 {
                            let fileName = url.lastPathComponent
                            await MainActor.run {
                                bannerIsError = true
                                statusBanner = "File \"\(fileName)\" exceeds 30 MB"
                            }
                            continue
                        }
                        let thumb = makeDownsampledThumbnail(from: data, maxPixelSize: 180)
                        let fileName = url.lastPathComponent
                        await MainActor.run {
                            pendingAttachments.append(PendingAttachment(name: fileName, data: data, thumbnail: thumb))
                            statusBanner = nil
                        }
                    }
                }
            }
        case .failure:
            break
        }
    }

    @ViewBuilder
    private func outboxBubbleView(_ msg: OutboxMessage) -> some View {
        let isFailed = (msg.status == .failed)

        HStack {
            Spacer(minLength: 36)
            VStack(alignment: .trailing, spacing: 6) {
                if !msg.attachments.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(msg.attachments) { ref in
                                if let thumb = client.outboxThumbnail(for: ref) {
                                    Image(uiImage: thumb)
                                        .resizable()
                                        .scaledToFill()
                                        .frame(width: 72, height: 72)
                                        .clipShape(RoundedRectangle(cornerRadius: 10))
                                        .overlay(
                                            RoundedRectangle(cornerRadius: 10)
                                                .stroke(isFailed ? Color.red.opacity(0.6) : AGYTheme.border, lineWidth: 1)
                                        )
                                } else {
                                    HStack(spacing: 5) {
                                        Image(systemName: "doc.fill")
                                            .font(.caption)
                                            .foregroundStyle(isFailed ? .red : AGYTheme.accent)
                                        VStack(alignment: .leading, spacing: 1) {
                                            Text(ref.name)
                                                .font(.caption2.weight(.medium))
                                                .foregroundStyle(AGYTheme.textPrimary)
                                                .lineLimit(1)
                                                .frame(maxWidth: 120, alignment: .leading)
                                            Text(ByteCountFormatter.string(fromByteCount: Int64(ref.byteCount), countStyle: .file))
                                                .font(.system(size: 9))
                                                .foregroundStyle(AGYTheme.textSecondary)
                                        }
                                    }
                                    .padding(.horizontal, 9)
                                    .padding(.vertical, 7)
                                    .background(AGYTheme.surfaceElevated)
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 10)
                                            .stroke(isFailed ? Color.red.opacity(0.5) : AGYTheme.border, lineWidth: 1)
                                    )
                                    .clipShape(RoundedRectangle(cornerRadius: 10))
                                }
                            }
                        }
                    }
                }

                if !msg.text.isEmpty {
                    Text(msg.text)
                        .modifier(ScaledChatFont(size: 14.5))
                        .foregroundStyle(AGYTheme.textPrimary)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                        .padding(.horizontal, 13)
                        .padding(.vertical, 9)
                        .background(isFailed ? Color.red.opacity(0.12) : AGYTheme.surfaceElevated)
                        .overlay(
                            RoundedRectangle(cornerRadius: 14)
                                .stroke(isFailed ? Color.red.opacity(0.5) : AGYTheme.accent.opacity(0.35), lineWidth: 1)
                        )
                        .clipShape(RoundedRectangle(cornerRadius: 14))
                }

                if isFailed {
                    VStack(alignment: .trailing, spacing: 5) {
                        HStack(spacing: 5) {
                            Image(systemName: "exclamationmark.circle.fill")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(.red)
                            Text(OutboxNotice.text(
                                pinnedTo: msg.unconfirmedRuntime,
                                reason: msg.lastError,
                                isConnected: client.isConnected
                            ))
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(.red)
                                .multilineTextAlignment(.trailing)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        if client.canOfferCloud(for: msg) {
                            SendToCloudButton { sendOutboxToCloud(msg) }
                        }

                        HStack(spacing: 6) {
                            Button {
                                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                Task {
                                    beginOptimisticThinking()
                                    let ok = await client.retryOutboxMessage(id: msg.id)
                                    if ok {
                                        bannerIsError = false
                                        statusBanner = "✓ Sent to chat"
                                        try? await Task.sleep(nanoseconds: 450_000_000)
                                        await loadMessages()
                                        await client.refreshStatus()
                                    } else {
                                        clearOptimisticThinking()
                                    }
                                }
                            } label: {
                                HStack(spacing: 4) {
                                    Image(systemName: "arrow.clockwise")
                                        .font(.system(size: 10, weight: .bold))
                                    Text("Retry")
                                        .font(.system(size: 11.5, weight: .semibold))
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .background(client.isConnected ? AGYTheme.accent : AGYTheme.surfaceElevated)
                                .foregroundStyle(client.isConnected ? Color.black : AGYTheme.textPrimary)
                                .overlay(
                                    Capsule().stroke(client.isConnected ? Color.clear : AGYTheme.border, lineWidth: 1)
                                )
                                .clipShape(Capsule())
                            }
                            .buttonStyle(.plain)

                            Button {
                                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                restoreOutboxToComposer(msg)
                            } label: {
                                Image(systemName: "pencil")
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(AGYTheme.textSecondary)
                                    .frame(width: 26, height: 24)
                                    .background(AGYTheme.surfaceElevated)
                                    .overlay(Circle().stroke(AGYTheme.border, lineWidth: 1))
                                    .clipShape(Circle())
                            }
                            .buttonStyle(.plain)

                            Button {
                                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                client.removeOutboxMessage(id: msg.id)
                            } label: {
                                Image(systemName: "trash")
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(.red.opacity(0.85))
                                    .frame(width: 26, height: 24)
                                    .background(Color.red.opacity(0.12))
                                    .overlay(Circle().stroke(Color.red.opacity(0.3), lineWidth: 1))
                                    .clipShape(Circle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                } else {
                    HStack(spacing: 5) {
                        ProgressView()
                            .controlSize(.mini)
                            .tint(AGYTheme.accent)
                        Text("Sending...")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(AGYTheme.textSecondary)
                    }
                }
            }
        }
    }

    private func sendOutboxToCloud(_ msg: OutboxMessage) {
        Task {
            beginOptimisticThinking()
            guard await client.sendOutboxMessageToCloud(id: msg.id) else {
                clearOptimisticThinking()
                return
            }
            bannerIsError = false
            statusBanner = "Sent to the cloud"
            try? await Task.sleep(nanoseconds: 450_000_000)
            await loadMessages()
        }
    }

    private func restoreOutboxToComposer(_ msg: OutboxMessage) {
        let restoredFiles = client.loadOutboxAttachments(for: msg)
        if !msg.text.isEmpty {
            if draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                draftText = msg.text
            } else {
                draftText = "\(msg.text)\n\(draftText)"
            }
        }
        if !restoredFiles.isEmpty {
            let existingIds = Set(pendingAttachments.map(\.id))
            let newFiles = restoredFiles.filter { !existingIds.contains($0.id) }
            pendingAttachments.append(contentsOf: newFiles)
        }
        persistCurrentChatDraftState(immediate: true)
        client.removeOutboxMessage(id: msg.id, cleanupFiles: false)
        isComposerFocused = true
    }

    private var hasInitialDisplayableContent: Bool {
        !messages.isEmpty
            || !pendingQuestions.isEmpty
            || effectiveAgentError != nil
            || !queuedMessages.isEmpty
            || !chatOutbox.isEmpty
    }

    /// Floating round button that drops the chat straight to the newest message.
    @ViewBuilder
    private func jumpToBottomButton(proxy: ScrollViewProxy) -> some View {
        let shouldShow = scrollController.isScrollable && scrollController.distanceFromBottom > 160

        Button {
            scrollChatToBottom(proxy: proxy)
        } label: {
            Image(systemName: "chevron.down")
                .font(.system(size: 15, weight: .bold))
                .foregroundStyle(AGYTheme.textPrimary)
                .frame(width: 38, height: 38)
                .background(Circle().fill(AGYTheme.surfaceElevated.opacity(0.97)))
                .overlay(Circle().strokeBorder(AGYTheme.border, lineWidth: 1))
                .shadow(color: .black.opacity(0.45), radius: 8, y: 3)
        }
        .buttonStyle(.plain)
        .padding(.trailing, 16)
        .padding(.bottom, 12)
        .opacity(shouldShow ? 1 : 0)
        .scaleEffect(shouldShow ? 1 : 0.72)
        .allowsHitTesting(shouldShow)
        .animation(.spring(response: 0.3, dampingFraction: 0.78), value: shouldShow)
        .accessibilityLabel("Scroll to newest message")
    }

    private func scrollChatToBottom(proxy: ScrollViewProxy) {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        scrollController.noteUserInteraction()
        withAnimation(.easeOut(duration: 0.26)) {
            proxy.scrollTo(AGYChatBottomAnchorID, anchor: .bottom)
        }
        // Lazy rows below the viewport may still be measuring, so settle on the real end after the animation.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            guard scrollController.distanceFromBottom > 2 else { return }
            proxy.scrollTo(AGYChatBottomAnchorID, anchor: .bottom)
            scrollController.scrollTo(fraction: 1)
        }
    }

    private func scrollToInitialTarget(proxy: ScrollViewProxy) {
        var tx = Transaction()
        tx.disablesAnimations = true
        withTransaction(tx) {
            if let selectedMsgId = selectedListItems.first?.messageId ?? selectingMessageIds.first,
               messages.contains(where: { $0.id == selectedMsgId }) {
                proxy.scrollTo(selectedMsgId, anchor: .top)
            } else if !pendingQuestions.isEmpty {
                proxy.scrollTo("pending-questions-card", anchor: .bottom)
            } else if effectiveAgentError != nil {
                proxy.scrollTo("agent-error-card", anchor: .bottom)
            } else if shouldShowThinkingAfterOutbox {
                proxy.scrollTo("live-thinking", anchor: .bottom)
            } else if let lastOut = chatOutbox.last {
                proxy.scrollTo("outbox-\(lastOut.id.uuidString)", anchor: .bottom)
            } else if let lastQ = queuedMessages.last {
                proxy.scrollTo("queued-\(lastQ.id)", anchor: .bottom)
            } else if shouldShowThinkingCard {
                proxy.scrollTo("live-thinking", anchor: .bottom)
            } else if let last = messages.last {
                let anchor: UnitPoint = (!last.isUser && !liveChat.isWorking && last.text.count > 700) ? .top : .bottom
                proxy.scrollTo(last.id, anchor: anchor)
            }
        }
    }

    private func performInitialScrollPositionIfNeeded(proxy: ScrollViewProxy) {
        guard !didPositionInitialMessages else { return }
        if hasInitialDisplayableContent {
            didPositionInitialMessages = true
            guard !scrollController.hasUserInteracted else { return }
            scrollToInitialTarget(proxy: proxy)
            DispatchQueue.main.async {
                guard !scrollController.hasUserInteracted else { return }
                scrollToInitialTarget(proxy: proxy)
            }
        } else if !isLoading {
            didPositionInitialMessages = true
        }
    }

    /// A submitted field drops its focus on its own, a moment after `onSubmit`.
    private func restoreComposerFocus() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
            isComposerFocused = true
        }
    }

    private func triggerSendFromUI(forceSend: Bool = false) {
        let rawTrimmed = draftText.trimmingCharacters(in: .whitespacesAndNewlines)
        let capturedAttachments = pendingAttachments
        guard !capturedAttachments.isEmpty || selectedSlashCommand != nil || !selectedListItems.isEmpty || !rawTrimmed.isEmpty else { return }

        let capturedText = composePromptWithSelectedItems(
            slashCommand: selectedSlashCommand,
            selectedItems: selectedListItems,
            userInstruction: draftText
        )

        didPositionInitialMessages = true
        scrollController.lockViewport(collapsingMessageIds: selectingMessageIds, duration: 1.15)

        guard let outboxId = client.enqueueOutboxMessage(
            chatId: liveChat.id,
            projectId: liveChat.projectId,
            text: capturedText,
            attachments: capturedAttachments,
            forceSend: forceSend
        ) else { return }

        // With a physical keyboard the next message starts right away, without reaching for the screen.
        let sentDraft = draftText
        let keepsFocus = TabletKeyboard.isHardwareKeyboardAttached
        if !keepsFocus { isComposerFocused = false }
        selectedSlashCommand = nil
        selectedListItems.removeAll()
        selectingMessageIds.removeAll()
        isSelectedItemsTrayExpanded = false
        draftText = ""
        pendingAttachments = []
        statusBanner = nil
        beginOptimisticThinking()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
            // A field that kept its focus may already hold the start of the next message.
            if !self.isComposerFocused || (keepsFocus && self.draftText == sentDraft) { self.draftText = "" }
        }
        if keepsFocus { restoreComposerFocus() }

        Task {
            let ok = await client.sendOutboxMessage(id: outboxId)
            if ok {
                await MainActor.run {
                    bannerIsError = false
                    if forceSend {
                        statusBanner = "✓ Sent immediately"
                    } else if !capturedAttachments.isEmpty {
                        statusBanner = capturedAttachments.count == 1
                            ? "✓ File sent to chat"
                            : "✓ Files sent: \(capturedAttachments.count)"
                    } else {
                        statusBanner = "✓ Sent to chat"
                    }
                }
                try? await Task.sleep(nanoseconds: 450_000_000)
                await loadMessages()
                await client.refreshStatus()
            } else {
                await MainActor.run {
                    clearOptimisticThinking()
                }
            }
        }
    }
}

// MARK: - Live Thinking Presentation

/// Status line for an agent that is mid-turn: a light sweep runs across the word instead of a
/// spinner sitting next to it, which reads as "still going" without the mechanical look.
private struct AGYShimmerLabel: View {
    let text: String
    var font: Font = .system(size: 12.5, weight: .semibold)

    @State private var phase: CGFloat = 0

    var body: some View {
        Text(text)
            .font(font)
            .foregroundStyle(AGYTheme.textSecondary)
            .overlay {
                GeometryReader { geo in
                    let width = max(geo.size.width, 1)
                    let band = max(width * 0.42, 44)
                    LinearGradient(
                        colors: [.clear, AGYTheme.textPrimary, .clear],
                        startPoint: .leading,
                        endPoint: .trailing
                    )
                    .frame(width: band)
                    .offset(x: -band + phase * (width + band))
                }
                .mask(Text(text).font(font))
                .allowsHitTesting(false)
            }
            .onAppear {
                phase = 0
                withAnimation(.linear(duration: 1.9).repeatForever(autoreverses: false)) {
                    phase = 1
                }
            }
    }
}

/// The agent's running commentary as a small dimmed timeline, so it never reads as the reply.
/// While the turn runs only the newest lines show, with the latest one lit.
private struct AGYWorkNotesList: View {
    let notes: [WatchWorkNote]
    let isLive: Bool

    @State private var showAll = false

    private static let liveTail = 3

    private var hiddenCount: Int {
        (isLive && !showAll) ? max(0, notes.count - Self.liveTail) : 0
    }

    private func styled(_ text: String) -> AttributedString {
        let options = AttributedString.MarkdownParsingOptions(
            interpretedSyntax: .inlineOnlyPreservingWhitespace
        )
        return (try? AttributedString(markdown: text, options: options)) ?? AttributedString(text)
    }

    private func row(_ note: WatchWorkNote, isCurrent: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 9) {
            Circle()
                .fill(isCurrent ? AGYTheme.accent : AGYTheme.textMuted.opacity(0.6))
                .frame(width: 5, height: 5)
                .offset(y: -2.5)
            Text(styled(note.text))
                .font(.system(size: 12.5))
                .foregroundStyle(isCurrent ? AGYTheme.textPrimary.opacity(0.84) : AGYTheme.textSecondary)
                .lineSpacing(2.5)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    var body: some View {
        let hidden = hiddenCount
        VStack(alignment: .leading, spacing: 8) {
            if isLive && notes.count > Self.liveTail {
                Button {
                    withAnimation(.easeInOut(duration: 0.18)) { showAll.toggle() }
                } label: {
                    Text(hidden > 0 ? "Show \(hidden) earlier" : "Show less")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(AGYTheme.textMuted)
                        .padding(.leading, 14)
                        .padding(.vertical, 2)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            ForEach(hidden..<notes.count, id: \.self) { idx in
                row(notes[idx], isCurrent: isLive && idx == notes.count - 1)
            }
        }
        .textSelection(.enabled)
    }
}

/// Streaming reasoning text. Paragraphs are split apart and inline markdown is rendered, and while
/// the turn is long only its tail is shown under a soft fade so the card stops growing without end.
private struct AGYLiveThinkingText: View {
    let text: String

    @State private var showFull = false

    private static let tailLimit = 520

    private var trimmed: String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var canCollapse: Bool {
        trimmed.count > Self.tailLimit
    }

    private var isTruncated: Bool {
        canCollapse && !showFull
    }

    private var visibleText: String {
        guard isTruncated else { return trimmed }
        var tail = String(trimmed.suffix(Self.tailLimit))
        if let paragraph = tail.range(of: "\n\n") {
            tail = String(tail[paragraph.upperBound...])
        } else if let boundary = tail.firstIndex(where: { $0 == " " || $0 == "\n" }) {
            tail = String(tail[tail.index(after: boundary)...])
        }
        return tail.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var paragraphs: [String] {
        visibleText
            .components(separatedBy: "\n\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    private func styled(_ paragraph: String) -> AttributedString {
        if let parsed = try? AttributedString(
            markdown: paragraph,
            options: AttributedString.MarkdownParsingOptions(
                interpretedSyntax: .inlineOnlyPreservingWhitespace
            )
        ) {
            return parsed
        }
        return AttributedString(paragraph)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 7) {
                ForEach(Array(paragraphs.enumerated()), id: \.offset) { _, paragraph in
                    Text(styled(paragraph))
                        .font(.system(size: 12.5))
                        .foregroundStyle(AGYTheme.textSecondary)
                        .lineSpacing(3.5)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .textSelection(.enabled)
            .mask(
                LinearGradient(
                    stops: isTruncated
                        ? [
                            .init(color: .clear, location: 0),
                            .init(color: .black, location: 0.18),
                            .init(color: .black, location: 1)
                        ]
                        : [
                            .init(color: .black, location: 0),
                            .init(color: .black, location: 1)
                        ],
                    startPoint: .top,
                    endPoint: .bottom
                )
            )

            if canCollapse {
                Button {
                    withAnimation(.easeInOut(duration: 0.18)) {
                        showFull.toggle()
                    }
                } label: {
                    Text(showFull ? "Show less" : "Show full reasoning")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(AGYTheme.textMuted)
                }
                .buttonStyle(.plain)
            }
        }
    }
}

// MARK: - Smooth Swipe-Left Chat Row (Pin + Archive / Restore)

private struct SwipeableChatRow<Content: View>: View {
    let onTap: () -> Void
    let onPin: (() -> Void)?
    let onArchive: () -> Void
    let pinTitle: String
    let pinIcon: String
    let pinColor: Color
    let archiveTitle: String
    let archiveIcon: String
    let archiveColor: Color
    let isSelected: Bool
    let content: Content

    @State private var offsetX: CGFloat = 0
    @State private var isOpen = false
    @Environment(\.isPinchingText) private var isPinchingText
    /// Where the drag started that turned out to be a pinch. The rest of it is ignored.
    @State private var pinchedDragStart: CGPoint?
    private var actionsWidth: CGFloat { onPin != nil ? 132 : 76 }

    init(
        onTap: @escaping () -> Void,
        isSelected: Bool = false,
        onPin: (() -> Void)?,
        onArchive: @escaping () -> Void,
        pinTitle: String = "Pin",
        pinIcon: String = "pin.fill",
        pinColor: Color = Color(red: 0.90, green: 0.56, blue: 0.12),
        archiveTitle: String = "Archive",
        archiveIcon: String = "archivebox.fill",
        archiveColor: Color = Color(red: 0.82, green: 0.24, blue: 0.26),
        @ViewBuilder content: () -> Content
    ) {
        self.onTap = onTap
        self.onPin = onPin
        self.onArchive = onArchive
        self.pinTitle = pinTitle
        self.pinIcon = pinIcon
        self.pinColor = pinColor
        self.archiveTitle = archiveTitle
        self.archiveIcon = archiveIcon
        self.archiveColor = archiveColor
        self.isSelected = isSelected
        self.content = content()
    }

    var body: some View {
        ZStack(alignment: .trailing) {
            // Trailing Pin / Restore & Archive / Delete buttons
            HStack(spacing: 0) {
                if let onPin {
                    Button {
                        closeRow()
                        onPin()
                    } label: {
                        VStack(spacing: 3) {
                            Image(systemName: pinIcon)
                                .font(.system(size: 13, weight: .semibold))
                            Text(pinTitle)
                                .font(.system(size: 10, weight: .semibold))
                        }
                        .foregroundStyle(.white)
                        .frame(width: actionsWidth / 2)
                        .frame(maxHeight: .infinity)
                        .background(pinColor)
                    }
                    .buttonStyle(.plain)
                }

                Button {
                    closeRow()
                    onArchive()
                } label: {
                    VStack(spacing: 3) {
                        Image(systemName: archiveIcon)
                            .font(.system(size: 13, weight: .semibold))
                        Text(archiveTitle)
                            .font(.system(size: 10, weight: .semibold))
                    }
                    .foregroundStyle(.white)
                    .frame(width: onPin != nil ? actionsWidth / 2 : actionsWidth)
                    .frame(maxHeight: .infinity)
                    .background(archiveColor)
                }
                .buttonStyle(.plain)
            }
            .frame(width: actionsWidth)
            .opacity(offsetX < -4 ? 1 : 0)
            .allowsHitTesting(offsetX < -20)
            .zIndex(isOpen ? 2 : 0)

            // Foreground row
            content
                .background(isSelected ? AGYTheme.surfaceElevated : AGYTheme.bg)
                .contentShape(Rectangle())
                .hoverEffect(.highlight)
                .accessibilityAddTraits(isSelected ? .isSelected : [])
                .onTapGesture {
                    if isOpen {
                        closeRow()
                    } else {
                        onTap()
                    }
                }
                .offset(x: offsetX)
                .zIndex(1)
                .simultaneousGesture(
                    DragGesture(minimumDistance: 14, coordinateSpace: .local)
                        .onChanged { value in
                            if isPinchingText { pinchedDragStart = value.startLocation }
                            guard value.startLocation != pinchedDragStart else { return }
                            // Only respond to predominantly horizontal drags so vertical scrolling stays silky smooth
                            guard abs(value.translation.width) > abs(value.translation.height) * 1.2 else { return }
                            let base: CGFloat = isOpen ? -actionsWidth : 0
                            let proposed = base + value.translation.width
                            offsetX = min(0, max(-actionsWidth - 18, proposed))
                        }
                        .onEnded { value in
                            guard abs(value.translation.width) > abs(value.translation.height) else {
                                withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) {
                                    offsetX = isOpen ? -actionsWidth : 0
                                }
                                return
                            }
                            let shouldOpen = offsetX < -actionsWidth * 0.42
                            withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) {
                                isOpen = shouldOpen
                                offsetX = shouldOpen ? -actionsWidth : 0
                            }
                            if shouldOpen {
                                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                            }
                        }
                )
        }
        .clipped()
        .holdsPlaceInPinch()
        .onChange(of: isPinchingText) { _, isPinching in
            // The first finger may have moved the row before the second one came down.
            let resting: CGFloat = isOpen ? -actionsWidth : 0
            guard isPinching, offsetX != resting else { return }
            withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) { offsetX = resting }
        }
    }

    private func closeRow() {
        withAnimation(.spring(response: 0.22, dampingFraction: 0.88)) {
            isOpen = false
            offsetX = 0
        }
    }
}

// MARK: - Archived Chats Screen

struct iOSArchivedChatsView: View {
    @Binding var navPath: [iOSContentView.iOSNavRoute]
    @ObservedObject var client = iOSBridgeClient.shared
    @State private var searchText = ""
    @State private var chatPendingDelete: WatchChatItem?
    @State private var hasLoadedOnce = false
    @State private var searchTask: Task<Void, Never>?

    var body: some View {
        ZStack {
            AGYTheme.bg.ignoresSafeArea()

            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .font(.caption)
                        .foregroundStyle(AGYTheme.textSecondary)
                    TextField("Search archived chats...", text: $searchText)
                        .font(.subheadline)
                        .foregroundStyle(AGYTheme.textPrimary)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .submitLabel(.search)
                        .onSubmit { dismissKeyboard() }
                    if !searchText.isEmpty {
                        Button {
                            searchText = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.caption)
                                .foregroundStyle(AGYTheme.textSecondary)
                        }
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(AGYTheme.surface)
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .padding(.horizontal, 14)
                .padding(.top, 8)
                .padding(.bottom, 10)

                Rectangle()
                    .fill(AGYTheme.divider)
                    .frame(height: 1)

                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        if client.archivedChats.isEmpty && client.isLoadingArchivedChats {
                            HStack(spacing: 8) {
                                Spacer()
                                ProgressView()
                                    .tint(AGYTheme.textSecondary)
                                    .scaleEffect(0.85)
                                Text("Loading archived chats...")
                                    .font(.caption)
                                    .foregroundStyle(AGYTheme.textMuted)
                                Spacer()
                            }
                            .padding(.vertical, 36)
                        } else if client.archivedChats.isEmpty {
                            VStack(spacing: 10) {
                                Image(systemName: "archivebox")
                                    .font(.system(size: 30))
                                    .foregroundStyle(AGYTheme.textMuted)
                                Text(searchText.isEmpty ? "No archived chats" : "No matching archived chats")
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(AGYTheme.textSecondary)
                                if searchText.isEmpty {
                                    Text("Swipe left on any chat to archive it. Archived chats will appear here.")
                                        .font(.caption)
                                        .foregroundStyle(AGYTheme.textMuted)
                                        .multilineTextAlignment(.center)
                                        .padding(.horizontal, 32)
                                }
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 48)
                        } else {
                            let countLabel = searchText.isEmpty && client.archivedChatsTotal > 0
                                ? "Archived Chats (\(client.archivedChatsTotal))"
                                : "Archived Chats (\(client.archivedChats.count))"
                            Text(countLabel)
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(AGYTheme.textSecondary)
                                .padding(.horizontal, 16)
                                .padding(.top, 12)
                                .padding(.bottom, 4)

                            let list = client.archivedChats
                            let prefetchThreshold = max(0, list.count - 5)
                            let archivedEntries = list.enumerated().map {
                                iOSContentView.SectionedChatRowItem(section: "archived", index: $0.offset, chat: $0.element)
                            }

                            ForEach(archivedEntries) { entry in
                                let chat = entry.chat
                                SwipeableChatRow(
                                    onTap: { navPath.append(.chat(chat.id)) },
                                    onPin: {
                                        Task { _ = await client.unarchiveChat(chatId: chat.id) }
                                    },
                                    onArchive: {
                                        chatPendingDelete = chat
                                    },
                                    pinTitle: "Restore",
                                    pinIcon: "tray.and.arrow.up.fill",
                                    pinColor: AGYTheme.accent,
                                    archiveTitle: "Delete",
                                    archiveIcon: "trash.fill",
                                    archiveColor: Color(red: 0.85, green: 0.22, blue: 0.24)
                                ) {
                                    HStack(alignment: .center, spacing: 8) {
                                        VStack(alignment: .leading, spacing: 2) {
                                            HStack(spacing: 5) {
                                                if let tag = chat.resolvedColorTag {
                                                    Circle()
                                                        .fill(tag.color)
                                                        .frame(width: 8, height: 8)
                                                }
                                                Text(chat.title)
                                                    .font(.system(size: 14, weight: .regular))
                                                    .foregroundStyle(AGYTheme.textPrimary)
                                                    .lineLimit(1)
                                            }
                                            Text(chat.projectName)
                                                .font(.system(size: 11, weight: .medium))
                                                .foregroundStyle(AGYTheme.textMuted)
                                                .lineLimit(1)
                                        }
                                        Spacer(minLength: 8)
                                        Text(formatRelativeTime(chat.lastModifiedAt))
                                            .font(.system(size: 12))
                                            .foregroundStyle(AGYTheme.textMuted)
                                    }
                                    .padding(.horizontal, 16)
                                    .padding(.vertical, 9)
                                    .contentShape(Rectangle())
                                }
                                .onAppear {
                                    if entry.index >= prefetchThreshold && client.hasMoreArchivedChats && !client.isLoadingArchivedChats {
                                        let q = searchText
                                        Task { await client.fetchArchivedChats(reset: false, query: q) }
                                    }
                                }

                                Rectangle()
                                    .fill(AGYTheme.divider)
                                    .frame(height: 1)
                                    .padding(.leading, 16)
                            }

                            if client.hasMoreArchivedChats && client.isLoadingArchivedChats {
                                HStack(spacing: 8) {
                                    Spacer()
                                    ProgressView()
                                        .tint(AGYTheme.textSecondary)
                                        .scaleEffect(0.85)
                                    Text("Loading more...")
                                        .font(.caption)
                                        .foregroundStyle(AGYTheme.textMuted)
                                    Spacer()
                                }
                                .padding(.vertical, 14)
                            }
                        }
                    }
                    .padding(.bottom, 24)
                }
                .scrollDismissesKeyboard(.interactively)
                .refreshable {
                    await client.fetchArchivedChats(reset: true, query: searchText)
                }
            }
        }
        .navigationTitle("Archived")
        .navigationBarTitleDisplayMode(.inline)
        .alert(
            "Delete Chat Permanently?",
            isPresented: Binding(
                get: { chatPendingDelete != nil },
                set: { if !$0 { chatPendingDelete = nil } }
            ),
            presenting: chatPendingDelete
        ) { chat in
            Button("Delete", role: .destructive) {
                let targetId = chat.id
                chatPendingDelete = nil
                Task { _ = await client.deleteChat(chatId: targetId) }
            }
            Button("Cancel", role: .cancel) {
                chatPendingDelete = nil
            }
        } message: { chat in
            Text("“\(chat.title)” will be permanently deleted from Antigravity. This cannot be undone.")
        }
        .task {
            if !hasLoadedOnce {
                hasLoadedOnce = true
                await client.fetchArchivedChats(reset: true, query: searchText)
            }
        }
        .onChange(of: searchText) { _, newValue in
            searchTask?.cancel()
            searchTask = Task {
                try? await Task.sleep(nanoseconds: 220_000_000)
                if Task.isCancelled { return }
                await client.fetchArchivedChats(reset: true, query: newValue)
            }
        }
    }
}

// MARK: - In-App Safari Sheet for Localhost Dev Previews

struct InAppSafariSheet: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> SFSafariViewController {
        let cfg = SFSafariViewController.Configuration()
        cfg.entersReaderIfAvailable = false
        cfg.barCollapsingEnabled = true
        let vc = SFSafariViewController(url: url, configuration: cfg)
        vc.preferredBarTintColor = UIColor(AGYTheme.bg)
        vc.preferredControlTintColor = UIColor(AGYTheme.accent)
        return vc
    }

    func updateUIViewController(_ uiViewController: SFSafariViewController, context: Context) {}
}

// MARK: - Antigravity Rich Markdown Renderer (Tables, Headings, Interactive Selectable Lists, Inline Code Chips, Code Blocks)

private let agyListBlockIdAttributeKey = NSAttributedString.Key("AGYListBlockId")

private final class AGYMarkdownListBox: NSObject {
    let items: [AGYSelectableListItem]
    init(_ items: [AGYSelectableListItem]) {
        self.items = items
    }
}

fileprivate final class AGYMarkdownListCache {
    static let shared = AGYMarkdownListCache()
    private let cache: NSCache<NSString, AGYMarkdownListBox> = {
        let c = NSCache<NSString, AGYMarkdownListBox>()
        c.countLimit = 120
        return c
    }()

    func items(for markdown: String, messageId: String) -> [AGYSelectableListItem] {
        let cacheKey = "\(messageId)::\(markdown.hashValue)::\(markdown.count)" as NSString
        if let hit = cache.object(forKey: cacheKey) {
            return hit.items
        }
        let extracted = AGYMarkdownView.extractSelectableListItems(from: markdown, messageId: messageId)
        cache.setObject(AGYMarkdownListBox(extracted), forKey: cacheKey)
        return extracted
    }
}

private struct AGYSelectedItemsTrayView: View {
    let items: [AGYSelectableListItem]
    @Binding var isExpanded: Bool
    let onRemoveItem: (AGYSelectableListItem) -> Void
    let onInsertIntoComposer: () -> Void
    let onCopyAll: () -> Void
    let onClearAll: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Button {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    withAnimation(.easeInOut(duration: 0.16)) {
                        isExpanded.toggle()
                    }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(AGYTheme.accent)
                        Text("\(items.count) selected")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(AGYTheme.textPrimary)
                        Image(systemName: isExpanded ? "chevron.down" : "chevron.up")
                            .font(.system(size: 9.5, weight: .bold))
                            .foregroundStyle(AGYTheme.textSecondary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                Spacer(minLength: 4)

                Button(action: onInsertIntoComposer) {
                    HStack(spacing: 3.5) {
                        Image(systemName: "arrow.down.doc")
                            .font(.system(size: 10, weight: .semibold))
                        Text("Insert")
                            .font(.system(size: 11, weight: .semibold))
                    }
                    .foregroundStyle(AGYTheme.textPrimary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(AGYTheme.surfaceElevated)
                    .overlay(Capsule().stroke(AGYTheme.border, lineWidth: 1))
                    .clipShape(Capsule())
                }
                .buttonStyle(.plain)

                Button(action: onCopyAll) {
                    HStack(spacing: 3.5) {
                        Image(systemName: "doc.on.doc")
                            .font(.system(size: 10, weight: .semibold))
                        Text("Copy")
                            .font(.system(size: 11, weight: .semibold))
                    }
                    .foregroundStyle(AGYTheme.textPrimary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(AGYTheme.surfaceElevated)
                    .overlay(Capsule().stroke(AGYTheme.border, lineWidth: 1))
                    .clipShape(Capsule())
                }
                .buttonStyle(.plain)

                Button(action: onClearAll) {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(AGYTheme.textSecondary)
                        .frame(width: 22, height: 22)
                        .background(AGYTheme.surfaceElevated)
                        .overlay(Circle().stroke(AGYTheme.border, lineWidth: 1))
                        .clipShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear selected items")
            }

            if isExpanded {
                ScrollView(.vertical, showsIndicators: true) {
                    VStack(alignment: .leading, spacing: 5) {
                        ForEach(Array(items.enumerated()), id: \.element.key) { idx, item in
                            HStack(alignment: .top, spacing: 7) {
                                Text("\(idx + 1)")
                                    .font(.system(size: 10.5, weight: .bold, design: .rounded))
                                    .foregroundStyle(.black)
                                    .frame(width: 18, height: 18)
                                    .background(AGYTheme.accent)
                                    .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                                    .padding(.top, 1)

                                Text(item.plainText)
                                    .font(.system(size: 12.5))
                                    .foregroundStyle(AGYTheme.textPrimary)
                                    .lineLimit(2)
                                    .frame(maxWidth: .infinity, alignment: .leading)

                                Button {
                                    onRemoveItem(item)
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .font(.system(size: 13))
                                        .foregroundStyle(AGYTheme.textMuted)
                                }
                                .buttonStyle(.plain)
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5.5)
                            .background(AGYTheme.surfaceElevated)
                            .overlay(RoundedRectangle(cornerRadius: 9).stroke(AGYTheme.border, lineWidth: 1))
                            .clipShape(RoundedRectangle(cornerRadius: 9))
                        }
                    }
                }
                .frame(maxHeight: 132)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(Array(items.enumerated()), id: \.element.key) { idx, item in
                            HStack(spacing: 5) {
                                Text("\(idx + 1)")
                                    .font(.system(size: 10, weight: .bold, design: .rounded))
                                    .foregroundStyle(.black)
                                    .frame(width: 16, height: 16)
                                    .background(AGYTheme.accent)
                                    .clipShape(RoundedRectangle(cornerRadius: 4.5, style: .continuous))

                                Text(item.plainText)
                                    .font(.system(size: 12, weight: .medium))
                                    .foregroundStyle(AGYTheme.textPrimary)
                                    .lineLimit(1)
                                    .frame(maxWidth: 185, alignment: .leading)

                                Button {
                                    onRemoveItem(item)
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .font(.system(size: 12))
                                        .foregroundStyle(AGYTheme.textSecondary)
                                }
                                .buttonStyle(.plain)
                            }
                            .padding(.horizontal, 7.5)
                            .padding(.vertical, 4.5)
                            .background(AGYTheme.surfaceElevated)
                            .overlay(RoundedRectangle(cornerRadius: 9).stroke(AGYTheme.border, lineWidth: 1))
                            .clipShape(RoundedRectangle(cornerRadius: 9))
                        }
                    }
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7.5)
        .background(AGYTheme.surface)
        .overlay(RoundedRectangle(cornerRadius: 13).stroke(AGYTheme.accent.opacity(0.32), lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 13))
    }
}

private struct AGYListRowFramesPreferenceKey: PreferenceKey {
    static var defaultValue: [String: CGRect] = [:]
    static func reduce(value: inout [String: CGRect], nextValue: () -> [String: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, latest in latest })
    }
}

private struct AGYInteractiveListGroupView: View {
    let groupId: String
    let items: [AGYSelectableListItem]
    let selectionOrderByKey: [String: Int]
    let renderInline: (String) -> Text
    let onToggleItem: (AGYSelectableListItem) -> Void
    let onSetItemSelected: (AGYSelectableListItem, Bool) -> Void
    let onOpenFileLink: ((URL) -> Void)?

    @State private var rowFrames: [String: CGRect] = [:]
    @State private var dragStartItem: AGYSelectableListItem? = nil
    @State private var scrubTargetSelect: Bool? = nil
    @State private var didCrossDragThreshold = false
    @State private var lastScrubY: CGFloat = 0

    private let selectionFeedback = UISelectionFeedbackGenerator()
    private var coordSpaceName: String { "agy-list-scrub-\(groupId)" }

    private func item(atY y: CGFloat) -> AGYSelectableListItem? {
        if let exact = items.first(where: { item in
            guard let rect = rowFrames[item.key] else { return false }
            return y >= rect.minY - 3 && y <= rect.maxY + 3
        }) {
            return exact
        }
        return items.min(by: { lhs, rhs in
            let lMid = rowFrames[lhs.key]?.midY ?? .greatestFiniteMagnitude
            let rMid = rowFrames[rhs.key]?.midY ?? .greatestFiniteMagnitude
            return abs(lMid - y) < abs(rMid - y)
        })
    }

    private func applyScrub(from y1: CGFloat, to y2: CGFloat, targetSelect: Bool) {
        let low = min(y1, y2)
        let high = max(y1, y2)
        let movingDown = y2 >= y1

        let hitItems = items.filter { item in
            guard let rect = rowFrames[item.key] else { return false }
            let paddedMin = rect.minY + 2
            let paddedMax = max(paddedMin, rect.maxY - 2)
            return paddedMax >= low && paddedMin <= high
        }.sorted { lhs, rhs in
            let ly = rowFrames[lhs.key]?.minY ?? 0
            let ry = rowFrames[rhs.key]?.minY ?? 0
            return movingDown ? (ly < ry) : (ly > ry)
        }

        for hit in hitItems {
            let currentlySelected = (selectionOrderByKey[hit.key] != nil)
            if currentlySelected != targetSelect {
                onSetItemSelected(hit, targetSelect)
                selectionFeedback.selectionChanged()
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            ForEach(items) { item in
                let orderNumber = selectionOrderByKey[item.key]
                let isSelected = (orderNumber != nil)

                Button {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    onToggleItem(item)
                } label: {
                    HStack(alignment: .top, spacing: 9) {
                        ZStack {
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(isSelected ? AGYTheme.accent : AGYTheme.surfaceElevated)
                                .frame(width: 21, height: 21)
                                .overlay(
                                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                                        .stroke(
                                            isSelected ? AGYTheme.accent : Color.white.opacity(0.24),
                                            lineWidth: 1.2
                                        )
                                )

                            if let orderNumber {
                                Text("\(orderNumber)")
                                    .font(.system(size: orderNumber >= 10 ? 10 : 11.5, weight: .bold, design: .rounded))
                                    .foregroundStyle(.black)
                            }
                        }
                        .padding(.top, 1)

                        HStack(alignment: .top, spacing: 5) {
                            if item.marker != "•" {
                                Text(item.marker)
                                    .font(.system(size: 13.5, weight: .semibold))
                                    .foregroundStyle(isSelected ? AGYTheme.accent : AGYTheme.textSecondary)
                                    .padding(.top, 0.5)
                            }

                            renderInline(item.rawMarkdown)
                                .lineSpacing(2.5)
                                .multilineTextAlignment(.leading)
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .padding(.leading, item.indentLevel > 0 ? 12 : 0)
                    }
                    .padding(.horizontal, 9)
                    .padding(.vertical, 8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(isSelected ? AGYTheme.accent.opacity(0.13) : AGYTheme.surface.opacity(0.62))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .stroke(
                                isSelected ? AGYTheme.accent.opacity(0.55) : AGYTheme.border,
                                lineWidth: isSelected ? 1.1 : 0.8
                            )
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .background(
                    GeometryReader { geo in
                        Color.clear.preference(
                            key: AGYListRowFramesPreferenceKey.self,
                            value: [item.key: geo.frame(in: .named(coordSpaceName))]
                        )
                    }
                )
            }
        }
        .coordinateSpace(name: coordSpaceName)
        .onPreferenceChange(AGYListRowFramesPreferenceKey.self) { updated in
            rowFrames = updated
        }
        // Continuous left-gutter finger-swipe zone: slide vertically across checkboxes to multi-select
        // while keeping the right ~88% of the screen completely free for smooth chat scrolling.
        .overlay(alignment: .leading) {
            Color.white.opacity(0.001)
                .frame(width: 42)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0, coordinateSpace: .named(coordSpaceName))
                        .onChanged { value in
                            if scrubTargetSelect == nil {
                                if let start = item(atY: value.startLocation.y) {
                                    dragStartItem = start
                                    scrubTargetSelect = (selectionOrderByKey[start.key] == nil)
                                    lastScrubY = value.startLocation.y
                                    selectionFeedback.prepare()
                                }
                            }
                            guard let targetSelect = scrubTargetSelect else { return }

                            if !didCrossDragThreshold && abs(value.translation.height) >= 6 {
                                didCrossDragThreshold = true
                                if let start = dragStartItem,
                                   (selectionOrderByKey[start.key] != nil) != targetSelect {
                                    onSetItemSelected(start, targetSelect)
                                    selectionFeedback.selectionChanged()
                                }
                            }

                            if didCrossDragThreshold {
                                applyScrub(from: lastScrubY, to: value.location.y, targetSelect: targetSelect)
                                lastScrubY = value.location.y
                            }
                        }
                        .onEnded { value in
                            if !didCrossDragThreshold,
                               abs(value.translation.width) < 14,
                               let start = dragStartItem {
                                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                onToggleItem(start)
                            }
                            dragStartItem = nil
                            scrubTargetSelect = nil
                            didCrossDragThreshold = false
                            lastScrubY = 0
                        }
                )
        }
        .environment(\.openURL, OpenURLAction { url in
            if url.isFileURL {
                onOpenFileLink?(url)
                return .handled
            }
            if iOSBridgeClient.extractLocalhostPort(from: url) != nil {
                Task { @MainActor in
                    iOSBridgeClient.shared.openMacLocalhostURL(url)
                }
                return .handled
            }
            return .systemAction
        })
    }
}

private extension NSAttributedString {
    func scalingFonts(by scale: CGFloat) -> NSAttributedString {
        let copy = NSMutableAttributedString(attributedString: self)
        copy.enumerateAttribute(.font, in: NSRange(location: 0, length: length)) { value, range, _ in
            guard let font = value as? UIFont else { return }
            copy.addAttribute(.font, value: font.withSize(font.pointSize * scale), range: range)
        }
        return copy
    }
}

private struct ScaledChatFont: ViewModifier {
    let size: CGFloat
    @Environment(\.chatTextScale) private var scale

    func body(content: Content) -> some View {
        content.font(.system(size: size * scale))
    }
}

private struct SelectableAttributedTextView: UIViewRepresentable {
    let attributedText: NSAttributedString
    var onDoubleTapListBlock: ((Int?) -> Void)? = nil
    var onOpenFileLink: ((URL) -> Void)? = nil

    func makeCoordinator() -> Coordinator {
        Coordinator(onDoubleTapListBlock: onDoubleTapListBlock, onOpenFileLink: onOpenFileLink)
    }

    func makeUIView(context: Context) -> UITextView {
        let tv = UITextView()
        tv.isEditable = false
        tv.isSelectable = true
        tv.isScrollEnabled = false
        tv.backgroundColor = .clear
        tv.textContainerInset = .zero
        tv.textContainer.lineFragmentPadding = 0
        tv.tintColor = UIColor(AGYTheme.accent)
        tv.linkTextAttributes = [.foregroundColor: UIColor(AGYTheme.accent)]
        context.coordinator.onDoubleTapListBlock = onDoubleTapListBlock
        context.coordinator.onOpenFileLink = onOpenFileLink
        context.coordinator.attachDoubleTapIfNeeded(to: tv)
        tv.delegate = context.coordinator
        tv.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        tv.setContentHuggingPriority(.required, for: .vertical)
        context.coordinator.show(attributedText, scale: context.environment.chatTextScale, in: tv)
        return tv
    }

    func updateUIView(_ uiView: UITextView, context: Context) {
        context.coordinator.onDoubleTapListBlock = onDoubleTapListBlock
        context.coordinator.onOpenFileLink = onOpenFileLink
        context.coordinator.attachDoubleTapIfNeeded(to: uiView)
        context.coordinator.show(attributedText, scale: context.environment.chatTextScale, in: uiView)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UITextView, context: Context) -> CGSize? {
        let targetWidth = proposal.width ?? (min(UIScreen.main.bounds.width, 820) - 32)
        guard targetWidth > 0 else { return nil }
        let fitted = uiView.sizeThatFits(CGSize(width: targetWidth, height: .greatestFiniteMagnitude))
        return CGSize(width: targetWidth, height: ceil(fitted.height))
    }

    final class Coordinator: NSObject, UITextViewDelegate {
        var onDoubleTapListBlock: ((Int?) -> Void)?
        var onOpenFileLink: ((URL) -> Void)?
        private weak var attachedDoubleTapRecognizer: UITapGestureRecognizer?
        private var shown: (source: NSAttributedString, scale: CGFloat)?

        /// The text arrives in the normal size, only the copy on screen is scaled. Assigning it drops
        /// the reader's selection, so an unchanged text is left alone.
        func show(_ source: NSAttributedString, scale: CGFloat, in textView: UITextView) {
            if let shown, shown.scale == scale, shown.source.isEqual(to: source) { return }
            shown = (source, scale)
            textView.attributedText = scale == 1 ? source : source.scalingFonts(by: scale)
        }

        init(onDoubleTapListBlock: ((Int?) -> Void)?, onOpenFileLink: ((URL) -> Void)?) {
            self.onDoubleTapListBlock = onDoubleTapListBlock
            self.onOpenFileLink = onOpenFileLink
        }

        func attachDoubleTapIfNeeded(to textView: UITextView) {
            if onDoubleTapListBlock != nil {
                guard attachedDoubleTapRecognizer == nil else { return }
                let doubleTap = UITapGestureRecognizer(target: self, action: #selector(handleDoubleTap(_:)))
                doubleTap.numberOfTapsRequired = 2
                doubleTap.cancelsTouchesInView = false
                textView.addGestureRecognizer(doubleTap)
                attachedDoubleTapRecognizer = doubleTap
            } else if let existing = attachedDoubleTapRecognizer {
                textView.removeGestureRecognizer(existing)
                attachedDoubleTapRecognizer = nil
            }
        }

        @objc private func handleDoubleTap(_ recognizer: UITapGestureRecognizer) {
            guard recognizer.state == .ended,
                  let callback = onDoubleTapListBlock,
                  let tv = recognizer.view as? UITextView else { return }

            let location = recognizer.location(in: tv)
            let containerPoint = CGPoint(
                x: location.x - tv.textContainerInset.left,
                y: location.y - tv.textContainerInset.top
            )
            var hitBlockId: Int? = nil
            if tv.attributedText.length > 0 {
                let layoutManager = tv.layoutManager
                let charIdx = layoutManager.characterIndex(
                    for: containerPoint,
                    in: tv.textContainer,
                    fractionOfDistanceBetweenInsertionPoints: nil
                )
                if charIdx < tv.attributedText.length {
                    hitBlockId = tv.attributedText.attribute(agyListBlockIdAttributeKey, at: charIdx, effectiveRange: nil) as? Int
                }
            }
            Task { @MainActor in
                callback(hitBlockId)
            }
        }

        @available(iOS 17.0, *)
        func textView(_ textView: UITextView, primaryActionFor textItem: UITextItem, defaultAction: UIAction) -> UIAction? {
            if case .link(let url) = textItem.content {
                if url.isFileURL {
                    return UIAction { [weak self] _ in
                        Task { @MainActor in
                            self?.onOpenFileLink?(url)
                        }
                    }
                }
                if iOSBridgeClient.extractLocalhostPort(from: url) != nil {
                    return UIAction { _ in
                        Task { @MainActor in
                            iOSBridgeClient.shared.openMacLocalhostURL(url)
                        }
                    }
                }
            }
            return defaultAction
        }

        func textView(_ textView: UITextView, shouldInteractWith URL: URL, in characterRange: NSRange, interaction: UITextItemInteraction) -> Bool {
            if URL.isFileURL {
                if interaction == .invokeDefaultAction {
                    Task { @MainActor in
                        self.onOpenFileLink?(URL)
                    }
                }
                return false
            }
            if iOSBridgeClient.extractLocalhostPort(from: URL) != nil {
                Task { @MainActor in
                    iOSBridgeClient.shared.openMacLocalhostURL(URL)
                }
                return false
            }
            return true
        }
    }
}

private struct AGYCodeBlockView: View {
    let code: String
    @State private var copied = false
    @Environment(\.chatTextScale) private var textScale

    var body: some View {
        ZStack(alignment: .topTrailing) {
            ScrollView(.horizontal, showsIndicators: false) {
                Text(code)
                    .font(.system(size: 12.5 * textScale, design: .monospaced))
                    .foregroundStyle(Color(red: 0.88, green: 0.90, blue: 0.94))
                    .textSelection(.enabled)
                    .padding(.top, 10)
                    .padding(.bottom, 10)
                    .padding(.leading, 10)
                    .padding(.trailing, 38)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Button {
                UIPasteboard.general.string = code
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                copied = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) {
                    copied = false
                }
            } label: {
                Image(systemName: copied ? "checkmark" : "doc.on.doc")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(copied ? Color.green : AGYTheme.textSecondary)
                    .frame(width: 26, height: 26)
                    .background(AGYTheme.surfaceElevated.opacity(0.9))
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            }
            .buttonStyle(.plain)
            .padding(6)
        }
        .background(Color(red: 0.082, green: 0.088, blue: 0.106))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(AGYTheme.border, lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }
}

private enum AGYMediaHelper {
    private static let imageExtensions: Set<String> = [
        "jpg", "jpeg", "png", "webp", "gif", "heic", "heif", "bmp", "tiff", "tif"
    ]

    static func isImagePath(_ rawPath: String) -> Bool {
        let base = rawPath.components(separatedBy: "#").first?
            .components(separatedBy: "?").first ?? rawPath
        let ext = (base as NSString).pathExtension.lowercased()
        return imageExtensions.contains(ext)
    }

    static func encodeQueryValue(_ value: String) -> String {
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "&+=#?")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }

    static func normalizedLocalFilePath(from rawSrc: String) -> String? {
        let trimmed = rawSrc.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.hasPrefix("http://") || trimmed.hasPrefix("https://") || trimmed.hasPrefix("/api/") {
            return nil
        }
        let noFragment = trimmed.components(separatedBy: "#").first ?? trimmed
        if noFragment.hasPrefix("file://") {
            if let url = URL(string: noFragment) {
                return url.path
            }
            let stripped = String(noFragment.dropFirst("file://".count))
            return stripped.removingPercentEncoding ?? stripped
        }
        if noFragment.hasPrefix("/") {
            return noFragment.removingPercentEncoding ?? noFragment
        }
        if !noFragment.contains("://") {
            return noFragment.removingPercentEncoding ?? noFragment
        }
        return nil
    }

    static func makeWatchMedia(src: String, alt: String = "", chatId: String) -> WatchMessageMedia? {
        let trimmed = src.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let cleanedAlt = alt.trimmingCharacters(in: .whitespacesAndNewlines)

        if trimmed.hasPrefix("/api/") {
            return WatchMessageMedia(
                name: cleanedAlt.isEmpty ? "Image" : cleanedAlt,
                mimeType: "image/jpeg",
                url: trimmed
            )
        }
        if trimmed.hasPrefix("http://") || trimmed.hasPrefix("https://") {
            let fileName = URL(string: trimmed)?.lastPathComponent ?? ""
            let displayName = !cleanedAlt.isEmpty ? cleanedAlt : (fileName.isEmpty ? "Image" : fileName)
            return WatchMessageMedia(name: displayName, mimeType: "image/jpeg", url: trimmed)
        }
        guard !chatId.isEmpty, let filePath = normalizedLocalFilePath(from: trimmed) else {
            return nil
        }
        let fileName = (filePath as NSString).lastPathComponent
        let displayName = !cleanedAlt.isEmpty ? cleanedAlt : (fileName.isEmpty ? "Image" : fileName)
        let encoded = encodeQueryValue(filePath)
        let mediaURL = "/api/chat/\(chatId)/media?path=\(encoded)"
        return WatchMessageMedia(name: displayName, mimeType: "image/jpeg", url: mediaURL)
    }

    static func inlineRenderedPaths(in markdown: String) -> Set<String> {
        guard markdown.contains("![") else { return [] }
        let chars = Array(markdown)
        var out = Set<String>()
        var i = 0
        while i + 3 < chars.count {
            if chars[i] == "!" && chars[i + 1] == "[" {
                var j = i + 2
                var bracketDepth = 1
                while j < chars.count && bracketDepth > 0 {
                    if chars[j] == "[" { bracketDepth += 1 }
                    else if chars[j] == "]" { bracketDepth -= 1 }
                    j += 1
                }
                if bracketDepth == 0 && j < chars.count && chars[j] == "(" {
                    var k = j + 1
                    var parenDepth = 1
                    while k < chars.count && parenDepth > 0 {
                        if chars[k] == "(" { parenDepth += 1 }
                        else if chars[k] == ")" { parenDepth -= 1 }
                        k += 1
                    }
                    if parenDepth == 0 {
                        let rawSrc = String(chars[(j + 1)..<(k - 1)]).trimmingCharacters(in: .whitespacesAndNewlines)
                        if let local = normalizedLocalFilePath(from: rawSrc) {
                            out.insert(local)
                            out.insert((local as NSString).lastPathComponent)
                        } else if !rawSrc.isEmpty {
                            out.insert(rawSrc)
                        }
                        i = k
                        continue
                    }
                }
            }
            i += 1
        }
        return out
    }

    static func filterOutInlineAttachments(_ attachments: [WatchMessageMedia], in markdown: String) -> [WatchMessageMedia] {
        guard !attachments.isEmpty else { return [] }
        let inlinePaths = inlineRenderedPaths(in: markdown)
        guard !inlinePaths.isEmpty else { return attachments }
        return attachments.filter { att in
            if inlinePaths.contains(att.url) { return false }
            if let comps = URLComponents(string: "http://localhost\(att.url)"),
               let pathParam = comps.queryItems?.first(where: { $0.name == "path" })?.value {
                if inlinePaths.contains(pathParam) || inlinePaths.contains((pathParam as NSString).lastPathComponent) {
                    return false
                }
            }
            return true
        }
    }
}

private struct AGYCarouselSlide: Identifiable, Equatable {
    let id: Int
    let index: Int
    let imageAlt: String
    let imageSrc: String
    let caption: String
}

private enum AGYMarkdownSegment: Identifiable {
    case richText(id: Int, attributed: NSAttributedString)
    case listGroup(id: Int, items: [AGYSelectableListItem])
    case codeBlock(id: Int, code: String)
    case table(id: Int, rows: [[String]])
    case image(id: Int, alt: String, src: String)
    case carousel(id: Int, slides: [AGYCarouselSlide])
    case callout(id: Int, kind: String, text: String)
    case divider(id: Int)

    var id: Int {
        switch self {
        case .richText(let id, _),
             .listGroup(let id, _),
             .codeBlock(let id, _),
             .table(let id, _),
             .image(let id, _, _),
             .carousel(let id, _),
             .callout(let id, _, _),
             .divider(let id):
            return id
        }
    }
}

private final class AGYMarkdownSegmentBox: NSObject {
    let segments: [AGYMarkdownSegment]
    init(_ segments: [AGYMarkdownSegment]) {
        self.segments = segments
    }
}

private final class AGYMarkdownSegmentCache {
    static let shared = AGYMarkdownSegmentCache()
    private let cache: NSCache<NSString, AGYMarkdownSegmentBox> = {
        let c = NSCache<NSString, AGYMarkdownSegmentBox>()
        c.countLimit = 120
        return c
    }()

    func segments(for cacheKey: String, builder: () -> [AGYMarkdownSegment]) -> [AGYMarkdownSegment] {
        let key = cacheKey as NSString
        if let hit = cache.object(forKey: key) {
            return hit.segments
        }
        let built = builder()
        cache.setObject(AGYMarkdownSegmentBox(built), forKey: key)
        return built
    }
}

private struct AGYMarkdownView: View, Equatable {
    let markdown: String
    var messageId: String = ""
    var chatId: String = ""
    var isSelecting: Bool = false
    var selectionOrderByKey: [String: Int] = [:]
    var hasSelectableList: Bool = false
    var onToggleItem: ((AGYSelectableListItem) -> Void)? = nil
    var onSetItemSelected: ((AGYSelectableListItem, Bool) -> Void)? = nil
    var onActivateSelectionWithBlock: ((Int?) -> Void)? = nil
    var onTapImage: ((WatchMessageMedia, [WatchMessageMedia]) -> Void)? = nil
    var onOpenFileLink: ((URL) -> Void)? = nil
    /// A parameter and not read from the environment, because `equatable()` hides such a change.
    var textScale: CGFloat = 1

    static func == (lhs: AGYMarkdownView, rhs: AGYMarkdownView) -> Bool {
        lhs.markdown == rhs.markdown
            && lhs.messageId == rhs.messageId
            && lhs.chatId == rhs.chatId
            && lhs.isSelecting == rhs.isSelecting
            && lhs.selectionOrderByKey == rhs.selectionOrderByKey
            && lhs.hasSelectableList == rhs.hasSelectableList
            && lhs.textScale == rhs.textScale
    }

    fileprivate static func extractSelectableListItems(from markdown: String, messageId: String) -> [AGYSelectableListItem] {
        let blocks = parseBlocksStatic(markdown)
        var out: [AGYSelectableListItem] = []
        for block in blocks {
            switch block {
            case .bullet(let id, let indent, let text):
                let cleanRaw = stripLeadingMarkdownCheckbox(text)
                let plain = stripInlineMarkdownToPlain(cleanRaw)
                guard !plain.isEmpty else { continue }
                out.append(
                    AGYSelectableListItem(
                        key: "\(messageId)#\(id)",
                        messageId: messageId,
                        blockId: id,
                        marker: "•",
                        indentLevel: indent,
                        rawMarkdown: cleanRaw,
                        plainText: plain
                    )
                )
            case .numbered(let id, let indent, let number, let text):
                let cleanRaw = stripLeadingMarkdownCheckbox(text)
                let plain = stripInlineMarkdownToPlain(cleanRaw)
                guard !plain.isEmpty else { continue }
                out.append(
                    AGYSelectableListItem(
                        key: "\(messageId)#\(id)",
                        messageId: messageId,
                        blockId: id,
                        marker: "\(number).",
                        indentLevel: indent,
                        rawMarkdown: cleanRaw,
                        plainText: plain
                    )
                )
            default:
                break
            }
        }
        return out
    }

    private static func stripLeadingMarkdownCheckbox(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        for prefix in ["[ ] ", "[x] ", "[X] "] where trimmed.hasPrefix(prefix) {
            return String(trimmed.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
        }
        return trimmed
    }

    private static func stripInlineMarkdownToPlain(_ raw: String) -> String {
        let chars = Array(raw)
        var out = ""
        var i = 0
        while i < chars.count {
            if chars[i] == "*" && i + 1 < chars.count && chars[i + 1] == "*" {
                var j = i + 2
                while j + 1 < chars.count && !(chars[j] == "*" && chars[j + 1] == "*") { j += 1 }
                if j + 1 < chars.count {
                    let inner = String(chars[(i + 2)..<j])
                    out += stripInlineMarkdownToPlain(inner)
                    i = j + 2
                    continue
                }
            }
            if chars[i] == "[" {
                var closeBracket = i + 1
                while closeBracket < chars.count && chars[closeBracket] != "]" { closeBracket += 1 }
                if closeBracket + 1 < chars.count && chars[closeBracket + 1] == "(" {
                    var closeParen = closeBracket + 2
                    while closeParen < chars.count && chars[closeParen] != ")" { closeParen += 1 }
                    if closeParen < chars.count {
                        let label = String(chars[(i + 1)..<closeBracket])
                        out += label
                        i = closeParen + 1
                        continue
                    }
                }
            }
            out.append(chars[i])
            i += 1
        }
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func parseMarkdownLinkURL(_ rawURL: String) -> URL? {
        let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.hasPrefix("http://") || trimmed.hasPrefix("https://") {
            return URL(string: trimmed)
                ?? trimmed.addingPercentEncoding(withAllowedCharacters: .urlFragmentAllowed).flatMap(URL.init(string:))
        }
        if trimmed.hasPrefix("file://") {
            if let url = URL(string: trimmed) {
                return url
            }
            if let encoded = trimmed.addingPercentEncoding(withAllowedCharacters: .urlFragmentAllowed),
               let url = URL(string: encoded) {
                return url
            }
            let stripped = String(trimmed.dropFirst("file://".count))
            let pathOnly = stripped.components(separatedBy: "#").first ?? stripped
            return URL(fileURLWithPath: pathOnly)
        }
        if trimmed.hasPrefix("/") {
            let pathOnly = trimmed.components(separatedBy: "#").first ?? trimmed
            return URL(fileURLWithPath: pathOnly)
        }
        let lower = trimmed.lowercased()
        let baseWithoutFragment = lower.components(separatedBy: "#").first ?? lower
        if !trimmed.contains("://"),
           (baseWithoutFragment.hasSuffix(".md")
            || baseWithoutFragment.hasSuffix(".txt")
            || baseWithoutFragment.hasSuffix(".json")
            || AGYMediaHelper.isImagePath(baseWithoutFragment)) {
            let pathOnly = trimmed.components(separatedBy: "#").first ?? trimmed
            return URL(fileURLWithPath: "/\(pathOnly)")
        }
        return nil
    }

    private static let primaryUIColor = UIColor(red: 0.90, green: 0.91, blue: 0.94, alpha: 1.0)
    private static let headingUIColor = UIColor(red: 0.94, green: 0.95, blue: 0.97, alpha: 1.0)
    private static let secondaryUIColor = UIColor(red: 0.56, green: 0.58, blue: 0.63, alpha: 1.0)
    private static let boldUIColor = UIColor(red: 0.96, green: 0.97, blue: 0.99, alpha: 1.0)
    private static let codeFgUIColor = UIColor(red: 0.87, green: 0.77, blue: 0.56, alpha: 1.0)
    private static let codeBgUIColor = UIColor(red: 0.13, green: 0.14, blue: 0.17, alpha: 1.0)
    private static let accentUIColor = UIColor(AGYTheme.accent)

    private enum Block: Identifiable {
        case heading(id: Int, level: Int, text: String)
        case paragraph(id: Int, text: String)
        case bullet(id: Int, indent: Int, text: String)
        case numbered(id: Int, indent: Int, number: String, text: String)
        case codeBlock(id: Int, code: String)
        case table(id: Int, rows: [[String]])
        case image(id: Int, alt: String, src: String)
        case carousel(id: Int, slides: [AGYCarouselSlide])
        case callout(id: Int, kind: String, text: String)
        case divider(id: Int)

        var id: Int {
            switch self {
            case .heading(let id, _, _),
                 .paragraph(let id, _),
                 .bullet(let id, _, _),
                 .numbered(let id, _, _, _),
                 .codeBlock(let id, _),
                 .table(let id, _),
                 .image(let id, _, _),
                 .carousel(let id, _),
                 .callout(let id, _, _),
                 .divider(let id):
                return id
            }
        }
    }

    var body: some View {
        let segments: [AGYMarkdownSegment] = {
            if isSelecting {
                return buildInteractiveSegments(from: Self.parseBlocksStatic(markdown))
            }
            if !selectionOrderByKey.isEmpty {
                return buildSegments(from: Self.parseBlocksStatic(markdown))
            }
            return AGYMarkdownSegmentCache.shared.segments(for: "\(chatId)|\(markdown)") {
                buildSegments(from: Self.parseBlocksStatic(markdown))
            }
        }()

        VStack(alignment: .leading, spacing: 8) {
            ForEach(segments) { seg in
                switch seg {
                case .richText(_, let attributed):
                    SelectableAttributedTextView(
                        attributedText: attributed,
                        onDoubleTapListBlock: (!isSelecting && hasSelectableList) ? onActivateSelectionWithBlock : nil,
                        onOpenFileLink: onOpenFileLink
                    )
                    .frame(maxWidth: .infinity, alignment: .leading)

                case .listGroup(let groupId, let items):
                    AGYInteractiveListGroupView(
                        groupId: "\(messageId)-\(groupId)",
                        items: items,
                        selectionOrderByKey: selectionOrderByKey,
                        renderInline: { raw in
                            inlineMarkdownText(raw, baseSize: 14.5, weight: .regular, color: AGYTheme.textPrimary)
                        },
                        onToggleItem: { item in
                            onToggleItem?(item)
                        },
                        onSetItemSelected: { item, shouldSelect in
                            onSetItemSelected?(item, shouldSelect)
                        },
                        onOpenFileLink: onOpenFileLink
                    )

                case .codeBlock(_, let code):
                    AGYCodeBlockView(code: code)

                case .table(_, let rows):
                    markdownTableView(rows: rows)

                case .image(_, let alt, let src):
                    AGYMarkdownInlineImageView(
                        alt: alt,
                        src: src,
                        chatId: chatId,
                        onTapImage: onTapImage
                    )

                case .carousel(_, let slides):
                    AGYMarkdownCarouselView(
                        slides: slides,
                        chatId: chatId,
                        renderInline: { raw in
                            inlineMarkdownText(raw, baseSize: 13.5, weight: .regular, color: AGYTheme.textPrimary)
                        },
                        onTapImage: onTapImage,
                        onOpenFileLink: onOpenFileLink
                    )

                case .callout(_, let kind, let text):
                    markdownCalloutView(kind: kind, text: text)

                case .divider:
                    Rectangle()
                        .fill(AGYTheme.divider)
                        .frame(height: 1)
                        .padding(.vertical, 2)
                }
            }
        }
    }

    private func buildInteractiveSegments(from blocks: [Block]) -> [AGYMarkdownSegment] {
        var segments: [AGYMarkdownSegment] = []
        var textBuffer: [Block] = []
        var listBuffer: [AGYSelectableListItem] = []

        func flushTextBuffer() {
            guard let first = textBuffer.first else { return }
            let combined = buildNSAttributedString(for: textBuffer)
            segments.append(.richText(id: first.id, attributed: combined))
            textBuffer.removeAll()
        }

        func flushListBuffer() {
            guard let first = listBuffer.first else { return }
            segments.append(.listGroup(id: first.blockId, items: listBuffer))
            listBuffer.removeAll()
        }

        for block in blocks {
            switch block {
            case .heading, .paragraph:
                flushListBuffer()
                textBuffer.append(block)

            case .bullet(let id, let indent, let text):
                flushTextBuffer()
                let cleanRaw = Self.stripLeadingMarkdownCheckbox(text)
                let plain = Self.stripInlineMarkdownToPlain(cleanRaw)
                listBuffer.append(
                    AGYSelectableListItem(
                        key: "\(messageId)#\(id)",
                        messageId: messageId,
                        blockId: id,
                        marker: "•",
                        indentLevel: indent,
                        rawMarkdown: cleanRaw,
                        plainText: plain.isEmpty ? cleanRaw : plain
                    )
                )

            case .numbered(let id, let indent, let number, let text):
                flushTextBuffer()
                let cleanRaw = Self.stripLeadingMarkdownCheckbox(text)
                let plain = Self.stripInlineMarkdownToPlain(cleanRaw)
                listBuffer.append(
                    AGYSelectableListItem(
                        key: "\(messageId)#\(id)",
                        messageId: messageId,
                        blockId: id,
                        marker: "\(number).",
                        indentLevel: indent,
                        rawMarkdown: cleanRaw,
                        plainText: plain.isEmpty ? cleanRaw : plain
                    )
                )

            case .codeBlock(let id, let code):
                flushTextBuffer()
                flushListBuffer()
                segments.append(.codeBlock(id: id, code: code))

            case .table(let id, let rows):
                flushTextBuffer()
                flushListBuffer()
                segments.append(.table(id: id, rows: rows))

            case .image(let id, let alt, let src):
                flushTextBuffer()
                flushListBuffer()
                segments.append(.image(id: id, alt: alt, src: src))

            case .carousel(let id, let slides):
                flushTextBuffer()
                flushListBuffer()
                segments.append(.carousel(id: id, slides: slides))

            case .callout(let id, let kind, let text):
                flushTextBuffer()
                flushListBuffer()
                segments.append(.callout(id: id, kind: kind, text: text))

            case .divider(let id):
                flushTextBuffer()
                flushListBuffer()
                segments.append(.divider(id: id))
            }
        }
        flushTextBuffer()
        flushListBuffer()
        return segments
    }

    private func buildSegments(from blocks: [Block]) -> [AGYMarkdownSegment] {
        var segments: [AGYMarkdownSegment] = []
        var textBuffer: [Block] = []

        func flushTextBuffer() {
            guard let first = textBuffer.first else { return }
            let combined = buildNSAttributedString(for: textBuffer)
            segments.append(.richText(id: first.id, attributed: combined))
            textBuffer.removeAll()
        }

        for block in blocks {
            switch block {
            case .heading, .paragraph, .bullet, .numbered:
                textBuffer.append(block)
            case .codeBlock(let id, let code):
                flushTextBuffer()
                segments.append(.codeBlock(id: id, code: code))
            case .table(let id, let rows):
                flushTextBuffer()
                segments.append(.table(id: id, rows: rows))
            case .image(let id, let alt, let src):
                flushTextBuffer()
                segments.append(.image(id: id, alt: alt, src: src))
            case .carousel(let id, let slides):
                flushTextBuffer()
                segments.append(.carousel(id: id, slides: slides))
            case .callout(let id, let kind, let text):
                flushTextBuffer()
                segments.append(.callout(id: id, kind: kind, text: text))
            case .divider(let id):
                flushTextBuffer()
                segments.append(.divider(id: id))
            }
        }
        flushTextBuffer()
        return segments
    }

    private func buildNSAttributedString(for blocks: [Block]) -> NSAttributedString {
        let out = NSMutableAttributedString()
        let primaryColor = Self.primaryUIColor
        let headingColor = Self.headingUIColor
        let secondaryColor = Self.secondaryUIColor
        let accentColor = Self.accentUIColor

        for (index, block) in blocks.enumerated() {
            let isLast = (index == blocks.count - 1)
            let isFirst = (index == 0)

            switch block {
            case .heading(_, let level, let text):
                let size: CGFloat = level <= 2 ? 16.5 : 15
                let piece = parseInlineNSAttributed(text, baseSize: size, weight: .semibold, color: headingColor)
                let style = NSMutableParagraphStyle()
                style.lineSpacing = 2.5
                style.paragraphSpacingBefore = isFirst ? 0 : 8
                style.paragraphSpacing = isLast ? 0 : 6
                piece.addAttribute(.paragraphStyle, value: style, range: NSRange(location: 0, length: piece.length))
                out.append(piece)

            case .paragraph(_, let text):
                let piece = parseInlineNSAttributed(text, baseSize: 14.5, weight: .regular, color: primaryColor)
                let style = NSMutableParagraphStyle()
                style.lineSpacing = 3
                style.paragraphSpacing = isLast ? 0 : 8
                piece.addAttribute(.paragraphStyle, value: style, range: NSRange(location: 0, length: piece.length))
                out.append(piece)

            case .bullet(let id, let indent, let text):
                let itemKey = "\(messageId)#\(id)"
                let selectedOrder = selectionOrderByKey[itemKey]
                let prefixText = selectedOrder != nil ? "[\(selectedOrder!)]  " : "•  "
                let piece = NSMutableAttributedString(string: prefixText, attributes: [
                    .font: UIFont.systemFont(ofSize: 14.5, weight: .bold),
                    .foregroundColor: selectedOrder != nil ? accentColor : secondaryColor
                ])
                piece.append(
                    parseInlineNSAttributed(
                        text,
                        baseSize: 14.5,
                        weight: selectedOrder != nil ? .medium : .regular,
                        color: selectedOrder != nil ? Self.boldUIColor : primaryColor
                    )
                )
                let extraIndent = CGFloat(indent) * 14
                let style = NSMutableParagraphStyle()
                style.lineSpacing = 3
                style.firstLineHeadIndent = 4 + extraIndent
                style.headIndent = 18 + extraIndent
                style.paragraphSpacing = isLast ? 0 : 6
                let fullRange = NSRange(location: 0, length: piece.length)
                piece.addAttribute(.paragraphStyle, value: style, range: fullRange)
                piece.addAttribute(agyListBlockIdAttributeKey, value: id, range: fullRange)
                out.append(piece)

            case .numbered(let id, let indent, let number, let text):
                let itemKey = "\(messageId)#\(id)"
                let selectedOrder = selectionOrderByKey[itemKey]
                let prefixText = selectedOrder != nil ? "[\(selectedOrder!)] \(number). " : "\(number). "
                let piece = NSMutableAttributedString(string: prefixText, attributes: [
                    .font: UIFont.systemFont(ofSize: 14, weight: selectedOrder != nil ? .bold : .semibold),
                    .foregroundColor: selectedOrder != nil ? accentColor : secondaryColor
                ])
                piece.append(
                    parseInlineNSAttributed(
                        text,
                        baseSize: 14.5,
                        weight: selectedOrder != nil ? .medium : .regular,
                        color: selectedOrder != nil ? Self.boldUIColor : primaryColor
                    )
                )
                let extraIndent = CGFloat(indent) * 14
                let style = NSMutableParagraphStyle()
                style.lineSpacing = 3
                style.firstLineHeadIndent = 2 + extraIndent
                style.headIndent = 22 + extraIndent
                style.paragraphSpacing = isLast ? 0 : 6
                let fullRange = NSRange(location: 0, length: piece.length)
                piece.addAttribute(.paragraphStyle, value: style, range: fullRange)
                piece.addAttribute(agyListBlockIdAttributeKey, value: id, range: fullRange)
                out.append(piece)

            default:
                break
            }

            if !isLast {
                out.append(NSAttributedString(string: "\n"))
            }
        }
        return out
    }

    private func parseInlineNSAttributed(_ raw: String, baseSize: CGFloat, weight: UIFont.Weight, color: UIColor) -> NSMutableAttributedString {
        let result = NSMutableAttributedString()
        let chars = Array(raw)
        var i = 0
        var buffer = ""

        func flushBuffer() {
            guard !buffer.isEmpty else { return }
            let baseAttrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: baseSize, weight: weight),
                .foregroundColor: color
            ]
            let attributed = NSMutableAttributedString(string: buffer, attributes: baseAttrs)
            if buffer.contains("http://") || buffer.contains("https://"),
               let regex = try? NSRegularExpression(pattern: #"https?://[^\s<>)\]"'`,;]+"#) {
                let ns = buffer as NSString
                let matches = regex.matches(in: buffer, range: NSRange(location: 0, length: ns.length))
                for match in matches {
                    var urlStr = ns.substring(with: match.range)
                    var adjustedRange = match.range
                    while let last = urlStr.last, [".", ",", ":", "!", "?"].contains(String(last)) {
                        urlStr.removeLast()
                        adjustedRange.length -= 1
                    }
                    if adjustedRange.length > 0, let parsedURL = URL(string: urlStr) {
                        attributed.addAttributes([
                            .link: parsedURL,
                            .foregroundColor: UIColor(AGYTheme.accent),
                            .font: UIFont.systemFont(ofSize: baseSize, weight: .medium)
                        ], range: adjustedRange)
                    }
                }
            }
            result.append(attributed)
            buffer = ""
        }

        while i < chars.count {
            if chars[i] == "\\" && i + 1 < chars.count && ["$", "+", "_", "*", "[", "]"].contains(chars[i + 1]) {
                buffer.append(chars[i + 1])
                i += 2
                continue
            }

            if chars[i] == "`" {
                var j = i + 1
                while j < chars.count && chars[j] != "`" { j += 1 }
                if j < chars.count {
                    flushBuffer()
                    let rawCode = String(chars[(i + 1)..<j])
                    let codeText = rawCode.replacingOccurrences(of: "\\$", with: "$")
                    var codeAttrs: [NSAttributedString.Key: Any] = [
                        .font: UIFont.monospacedSystemFont(ofSize: baseSize - 1, weight: .medium),
                        .foregroundColor: UIColor(red: 0.87, green: 0.77, blue: 0.56, alpha: 1.0),
                        .backgroundColor: UIColor(red: 0.13, green: 0.14, blue: 0.17, alpha: 1.0)
                    ]
                    if (codeText.hasPrefix("http://") || codeText.hasPrefix("https://")),
                       let parsedURL = URL(string: codeText),
                       iOSBridgeClient.extractLocalhostPort(from: parsedURL) != nil {
                        codeAttrs[.link] = parsedURL
                        codeAttrs[.foregroundColor] = UIColor(AGYTheme.accent)
                    }
                    result.append(NSAttributedString(string: " \(codeText) ", attributes: codeAttrs))
                    i = j + 1
                    continue
                }
            }

            if chars[i] == "*" && i + 1 < chars.count && chars[i + 1] == "*" {
                var j = i + 2
                while j + 1 < chars.count && !(chars[j] == "*" && chars[j + 1] == "*") { j += 1 }
                if j + 1 < chars.count {
                    flushBuffer()
                    let inner = String(chars[(i + 2)..<j])
                    let nested = parseInlineNSAttributed(
                        inner,
                        baseSize: baseSize,
                        weight: .semibold,
                        color: UIColor(red: 0.96, green: 0.97, blue: 0.99, alpha: 1.0)
                    )
                    result.append(nested)
                    i = j + 2
                    continue
                }
            }

            if (chars[i] == "!" && i + 1 < chars.count && chars[i + 1] == "[") || chars[i] == "[" {
                let isInlineImg = (chars[i] == "!")
                let openBracket = isInlineImg ? (i + 1) : i
                var closeBracket = openBracket + 1
                var bracketDepth = 1
                while closeBracket < chars.count && bracketDepth > 0 {
                    if chars[closeBracket] == "[" { bracketDepth += 1 }
                    else if chars[closeBracket] == "]" { bracketDepth -= 1 }
                    if bracketDepth > 0 { closeBracket += 1 }
                }
                if bracketDepth == 0 && closeBracket + 1 < chars.count && chars[closeBracket + 1] == "(" {
                    var closeParen = closeBracket + 2
                    var parenDepth = 1
                    while closeParen < chars.count && parenDepth > 0 {
                        if chars[closeParen] == "(" { parenDepth += 1 }
                        else if chars[closeParen] == ")" { parenDepth -= 1 }
                        if parenDepth > 0 { closeParen += 1 }
                    }
                    if parenDepth == 0 && closeParen < chars.count {
                        flushBuffer()
                        let rawLabel = String(chars[(openBracket + 1)..<closeBracket])
                        let rawURL = String(chars[(closeBracket + 2)..<closeParen]).trimmingCharacters(in: .whitespacesAndNewlines)
                        let isCodeLabel = !isInlineImg && rawLabel.hasPrefix("`") && rawLabel.hasSuffix("`") && rawLabel.count >= 2
                        let fallbackImgName = (rawURL as NSString).lastPathComponent
                        let cleanLabel: String = {
                            if isCodeLabel {
                                return String(rawLabel.dropFirst().dropLast())
                            }
                            if isInlineImg {
                                let label = rawLabel.isEmpty ? (fallbackImgName.isEmpty ? "Image" : fallbackImgName) : rawLabel
                                return "🖼 \(label)"
                            }
                            return rawLabel
                        }()
                        var attrs: [NSAttributedString.Key: Any] = [
                            .font: isCodeLabel
                                ? UIFont.monospacedSystemFont(ofSize: baseSize - 1, weight: .medium)
                                : UIFont.systemFont(ofSize: baseSize, weight: .medium),
                            .foregroundColor: UIColor(AGYTheme.accent)
                        ]
                        if isCodeLabel {
                            attrs[.backgroundColor] = UIColor(red: 0.13, green: 0.14, blue: 0.17, alpha: 1.0)
                        }
                        if let parsedURL = Self.parseMarkdownLinkURL(rawURL) {
                            attrs[.link] = parsedURL
                        }
                        result.append(NSAttributedString(string: isCodeLabel ? " \(cleanLabel) " : cleanLabel, attributes: attrs))
                        i = closeParen + 1
                        continue
                    }
                }
            }

            buffer.append(chars[i])
            i += 1
        }
        flushBuffer()
        return result
    }

    @ViewBuilder
    private func markdownCalloutView(kind: String, text: String) -> some View {
        let upperKind = kind.uppercased()
        let meta: (title: String, icon: String, color: Color) = {
            switch upperKind {
            case "TLDR":
                return ("TL;DR", "checkmark.seal.fill", Color(red: 0.24, green: 0.86, blue: 0.54))
            case "ACTION":
                return ("Action Needed", "bolt.fill", Color.orange)
            case "NOTE":
                return ("Note", "info.circle.fill", Color(red: 0.36, green: 0.68, blue: 0.98))
            case "TIP":
                return ("Tip", "lightbulb.fill", Color(red: 0.30, green: 0.85, blue: 0.54))
            case "IMPORTANT":
                return ("Important", "exclamationmark.circle.fill", Color.purple)
            case "WARNING":
                return ("Warning", "exclamationmark.triangle.fill", Color.orange)
            case "CAUTION":
                return ("Caution", "flame.fill", Color(red: 0.96, green: 0.42, blue: 0.42))
            default:
                return ("", "quote.opening", AGYTheme.textSecondary)
            }
        }()

        HStack(alignment: .top, spacing: 10) {
            RoundedRectangle(cornerRadius: 2)
                .fill(meta.color)
                .frame(width: 3)

            VStack(alignment: .leading, spacing: 5) {
                if !meta.title.isEmpty {
                    HStack(spacing: 5) {
                        Image(systemName: meta.icon)
                            .font(.system(size: 11.5, weight: .semibold))
                        Text(meta.title)
                            .font(.system(size: 12, weight: .bold))
                    }
                    .foregroundStyle(meta.color)
                }
                if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    inlineMarkdownText(
                        text,
                        baseSize: upperKind == "TLDR" ? 14 : 13.5,
                        weight: upperKind == "TLDR" ? .medium : .regular,
                        color: AGYTheme.textPrimary
                    )
                    .lineSpacing(2.5)
                    .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.vertical, 8)
            .padding(.trailing, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.leading, 8)
        .background(meta.color.opacity(meta.title.isEmpty ? 0.06 : 0.09))
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(meta.color.opacity(0.24), lineWidth: 1)
        )
        .environment(\.openURL, OpenURLAction { url in
            if url.isFileURL {
                onOpenFileLink?(url)
                return .handled
            }
            if iOSBridgeClient.extractLocalhostPort(from: url) != nil {
                Task { @MainActor in
                    iOSBridgeClient.shared.openMacLocalhostURL(url)
                }
                return .handled
            }
            return .systemAction
        })
    }

    @ViewBuilder
    private func markdownTableView(rows: [[String]]) -> some View {
        let colCount = rows.map(\.count).max() ?? 1
        VStack(spacing: 0) {
            ForEach(Array(rows.enumerated()), id: \.offset) { rowIdx, row in
                HStack(alignment: .top, spacing: 0) {
                    ForEach(0..<colCount, id: \.self) { colIdx in
                        let cellText = colIdx < row.count ? row[colIdx] : ""
                        inlineMarkdownText(
                            cellText,
                            baseSize: 13,
                            weight: rowIdx == 0 ? .semibold : .regular,
                            color: rowIdx == 0 ? Color(red: 0.94, green: 0.95, blue: 0.97) : AGYTheme.textPrimary
                        )
                        .lineSpacing(2)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 8)
                        .frame(maxWidth: .infinity, alignment: .leading)

                        if colIdx < colCount - 1 {
                            Rectangle()
                                .fill(AGYTheme.divider)
                                .frame(width: 1)
                        }
                    }
                }
                .background(rowIdx == 0 ? AGYTheme.surface.opacity(0.65) : Color.clear)

                if rowIdx < rows.count - 1 {
                    Rectangle()
                        .fill(AGYTheme.divider)
                        .frame(height: 1)
                }
            }
        }
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(AGYTheme.border, lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .environment(\.openURL, OpenURLAction { url in
            if url.isFileURL {
                onOpenFileLink?(url)
                return .handled
            }
            if iOSBridgeClient.extractLocalhostPort(from: url) != nil {
                Task { @MainActor in
                    iOSBridgeClient.shared.openMacLocalhostURL(url)
                }
                return .handled
            }
            return .systemAction
        })
    }

    private func inlineMarkdownText(_ raw: String, baseSize: CGFloat, weight: Font.Weight, color: Color) -> Text {
        Text(parseInlineAttributed(raw, baseSize: baseSize * textScale, weight: weight, color: color))
    }

    private func parseInlineAttributed(_ raw: String, baseSize: CGFloat, weight: Font.Weight, color: Color) -> AttributedString {
        // Recursively parses **bold**, `inline code`, ![alt](url), and [label](url) even when nested inside each other!
        var result = AttributedString()
        let chars = Array(raw)
        var i = 0
        var buffer = ""

        func flushBuffer() {
            guard !buffer.isEmpty else { return }
            var seg = AttributedString(buffer)
            seg.font = .system(size: baseSize, weight: weight)
            seg.foregroundColor = color
            result.append(seg)
            buffer = ""
        }

        while i < chars.count {
            if chars[i] == "\\" && i + 1 < chars.count && ["$", "+", "_", "*", "[", "]"].contains(chars[i + 1]) {
                buffer.append(chars[i + 1])
                i += 2
                continue
            }

            // Inline code: `...`
            if chars[i] == "`" {
                var j = i + 1
                while j < chars.count && chars[j] != "`" { j += 1 }
                if j < chars.count {
                    flushBuffer()
                    let rawCode = String(chars[(i + 1)..<j])
                    let codeText = rawCode.replacingOccurrences(of: "\\$", with: "$")
                    var seg = AttributedString(" \(codeText) ")
                    seg.font = .system(size: baseSize - 1, weight: .medium, design: .monospaced)
                    seg.foregroundColor = Color(red: 0.87, green: 0.77, blue: 0.56)
                    seg.backgroundColor = Color(red: 0.13, green: 0.14, blue: 0.17)
                    result.append(seg)
                    i = j + 1
                    continue
                }
            }

            // Bold: **...** (recursively parses nested `code` and [links](url) inside bold!)
            if chars[i] == "*" && i + 1 < chars.count && chars[i + 1] == "*" {
                var j = i + 2
                while j + 1 < chars.count && !(chars[j] == "*" && chars[j + 1] == "*") { j += 1 }
                if j + 1 < chars.count {
                    flushBuffer()
                    let inner = String(chars[(i + 2)..<j])
                    let nested = parseInlineAttributed(
                        inner,
                        baseSize: baseSize,
                        weight: .semibold,
                        color: Color(red: 0.96, green: 0.97, blue: 0.99)
                    )
                    result.append(nested)
                    i = j + 2
                    continue
                }
            }

            // Markdown image or link: ![alt](url) / [label](url)
            if (chars[i] == "!" && i + 1 < chars.count && chars[i + 1] == "[") || chars[i] == "[" {
                let isInlineImg = (chars[i] == "!")
                let openBracket = isInlineImg ? (i + 1) : i
                var closeBracket = openBracket + 1
                var bracketDepth = 1
                while closeBracket < chars.count && bracketDepth > 0 {
                    if chars[closeBracket] == "[" { bracketDepth += 1 }
                    else if chars[closeBracket] == "]" { bracketDepth -= 1 }
                    if bracketDepth > 0 { closeBracket += 1 }
                }
                if bracketDepth == 0 && closeBracket + 1 < chars.count && chars[closeBracket + 1] == "(" {
                    var closeParen = closeBracket + 2
                    var parenDepth = 1
                    while closeParen < chars.count && parenDepth > 0 {
                        if chars[closeParen] == "(" { parenDepth += 1 }
                        else if chars[closeParen] == ")" { parenDepth -= 1 }
                        if parenDepth > 0 { closeParen += 1 }
                    }
                    if parenDepth == 0 && closeParen < chars.count {
                        flushBuffer()
                        let rawLabel = String(chars[(openBracket + 1)..<closeBracket])
                        let rawURL = String(chars[(closeBracket + 2)..<closeParen]).trimmingCharacters(in: .whitespacesAndNewlines)
                        let isCodeLabel = !isInlineImg && rawLabel.hasPrefix("`") && rawLabel.hasSuffix("`") && rawLabel.count >= 2
                        let fallbackImgName = (rawURL as NSString).lastPathComponent
                        let cleanLabel: String = {
                            if isCodeLabel {
                                return String(rawLabel.dropFirst().dropLast())
                            }
                            if isInlineImg {
                                let label = rawLabel.isEmpty ? (fallbackImgName.isEmpty ? "Image" : fallbackImgName) : rawLabel
                                return "🖼 \(label)"
                            }
                            return rawLabel
                        }()
                        var seg = AttributedString(isCodeLabel ? " \(cleanLabel) " : cleanLabel)
                        seg.font = isCodeLabel
                            ? .system(size: baseSize - 1, weight: .medium, design: .monospaced)
                            : .system(size: baseSize, weight: .medium)
                        seg.foregroundColor = AGYTheme.accent
                        if isCodeLabel {
                            seg.backgroundColor = Color(red: 0.13, green: 0.14, blue: 0.17)
                        }
                        if let parsedURL = Self.parseMarkdownLinkURL(rawURL) {
                            seg.link = parsedURL
                        }
                        result.append(seg)
                        i = closeParen + 1
                        continue
                    }
                }
            }

            buffer.append(chars[i])
            i += 1
        }
        flushBuffer()
        return result
    }

    private static func isNumberedListStarter(_ trimmed: String) -> (number: String, body: String)? {
        guard let dotIdx = trimmed.firstIndex(of: "."),
              dotIdx > trimmed.startIndex,
              trimmed[..<dotIdx].allSatisfy(\.isNumber) else {
            return nil
        }
        let afterDot = trimmed.index(after: dotIdx)
        guard afterDot < trimmed.endIndex && trimmed[afterDot] == " " else {
            return nil
        }
        let num = String(trimmed[..<dotIdx])
        let body = String(trimmed[trimmed.index(after: afterDot)...]).trimmingCharacters(in: .whitespaces)
        return (num, body)
    }

    private static func leadingIndentSpaces(_ line: String) -> Int {
        var count = 0
        for ch in line {
            if ch == " " { count += 1 }
            else if ch == "\t" { count += 2 }
            else { break }
        }
        return count
    }

    /// Parses a leading `![alt](src)` markdown image token with balanced brackets and parentheses.
    private static func extractLeadingMarkdownImage(_ raw: String) -> (alt: String, src: String, remainder: String)? {
        let chars = Array(raw)
        guard chars.count >= 5, chars[0] == "!", chars[1] == "[" else { return nil }
        var j = 2
        var bracketDepth = 1
        while j < chars.count && bracketDepth > 0 {
            if chars[j] == "[" { bracketDepth += 1 }
            else if chars[j] == "]" { bracketDepth -= 1 }
            j += 1
        }
        guard bracketDepth == 0, j < chars.count, chars[j] == "(" else { return nil }
        var k = j + 1
        var parenDepth = 1
        while k < chars.count && parenDepth > 0 {
            if chars[k] == "(" { parenDepth += 1 }
            else if chars[k] == ")" { parenDepth -= 1 }
            k += 1
        }
        guard parenDepth == 0 else { return nil }
        let alt = String(chars[2..<(j - 1)]).trimmingCharacters(in: .whitespacesAndNewlines)
        let src = String(chars[(j + 1)..<(k - 1)]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !src.isEmpty else { return nil }
        let remainder = k < chars.count ? String(chars[k...]).trimmingCharacters(in: .whitespacesAndNewlines) : ""
        return (alt, src, remainder)
    }

    /// Parses slides inside a ````carousel ... <!-- slide --> ... ```` artifact block.
    private static func parseCarouselSlides(from fenceLines: [String]) -> [AGYCarouselSlide] {
        var rawChunks: [[String]] = [[]]
        for line in fenceLines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed == "<!-- slide -->" || trimmed == "<!--slide-->" {
                rawChunks.append([])
            } else if line.contains("<!-- slide -->") {
                let parts = line.components(separatedBy: "<!-- slide -->")
                for (partIdx, part) in parts.enumerated() {
                    if partIdx > 0 { rawChunks.append([]) }
                    let cleaned = part.trimmingCharacters(in: .whitespaces)
                    if !cleaned.isEmpty {
                        rawChunks[rawChunks.count - 1].append(part)
                    }
                }
            } else {
                rawChunks[rawChunks.count - 1].append(line)
            }
        }

        var slides: [AGYCarouselSlide] = []
        for chunk in rawChunks {
            var foundAlt = ""
            var foundSrc = ""
            var captionLines: [String] = []

            for rawLine in chunk {
                let t = rawLine.trimmingCharacters(in: .whitespaces)
                if t.isEmpty { continue }
                if t.hasPrefix("<!--") && t.hasSuffix("-->") { continue }
                if foundSrc.isEmpty, let img = extractLeadingMarkdownImage(t) {
                    foundAlt = img.alt
                    foundSrc = img.src
                    if !img.remainder.isEmpty {
                        captionLines.append(img.remainder)
                    }
                    continue
                }
                captionLines.append(t)
            }

            let caption = captionLines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            if !foundSrc.isEmpty || !caption.isEmpty {
                let slideIdx = slides.count
                slides.append(
                    AGYCarouselSlide(
                        id: slideIdx,
                        index: slideIdx + 1,
                        imageAlt: foundAlt,
                        imageSrc: foundSrc,
                        caption: caption
                    )
                )
            }
        }
        return slides
    }

    private static func parseBlocksStatic(_ raw: String) -> [Block] {
        let lines = raw.components(separatedBy: "\n")
        var blocks: [Block] = []
        var idx = 0
        var nextId = 0

        while idx < lines.count {
            let line = lines[idx]
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            if trimmed.isEmpty {
                idx += 1
                continue
            }

            // Skip standalone HTML comments (e.g. <!-- slide --> outside fences)
            if trimmed.hasPrefix("<!--") && trimmed.hasSuffix("-->") {
                idx += 1
                continue
            }

            // Fenced code or carousel block (supports 3, 4, or more backticks)
            let leadingTicks = trimmed.prefix(while: { $0 == "`" })
            if leadingTicks.count >= 3 {
                let fenceLen = leadingTicks.count
                let infoString = trimmed.dropFirst(fenceLen).trimmingCharacters(in: .whitespaces).lowercased()
                var fenceLines: [String] = []
                idx += 1
                while idx < lines.count {
                    let candidateTrimmed = lines[idx].trimmingCharacters(in: .whitespaces)
                    let closeTicks = candidateTrimmed.prefix(while: { $0 == "`" })
                    if closeTicks.count >= fenceLen
                        && candidateTrimmed.dropFirst(closeTicks.count).trimmingCharacters(in: .whitespaces).isEmpty {
                        break
                    }
                    fenceLines.append(lines[idx])
                    idx += 1
                }
                if idx < lines.count { idx += 1 }
                if infoString == "carousel" || infoString.hasPrefix("carousel ") {
                    let slides = parseCarouselSlides(from: fenceLines)
                    if !slides.isEmpty {
                        blocks.append(.carousel(id: nextId, slides: slides))
                        nextId += 1
                        continue
                    }
                }
                blocks.append(.codeBlock(id: nextId, code: fenceLines.joined(separator: "\n")))
                nextId += 1
                continue
            }

            // Horizontal divider
            if trimmed == "---" || trimmed == "***" {
                blocks.append(.divider(id: nextId))
                nextId += 1
                idx += 1
                continue
            }

            // GitHub alert callout or blockquote (> [!NOTE], > [!TIP], > ...)
            if trimmed == ">" || trimmed.hasPrefix("> ") || trimmed.hasPrefix(">[!") {
                var quoteLines: [String] = []
                while idx < lines.count {
                    let qt = lines[idx].trimmingCharacters(in: .whitespaces)
                    guard qt == ">" || qt.hasPrefix(">") else { break }
                    var stripped = String(qt.dropFirst())
                    if stripped.hasPrefix(" ") { stripped.removeFirst() }
                    quoteLines.append(stripped)
                    idx += 1
                }
                var kind = "QUOTE"
                if let first = quoteLines.first {
                    let ft = first.trimmingCharacters(in: .whitespaces)
                    if quoteLines.count == 1, let tldrBody = ChatOutcomeFormatter.parseTLDRLine(ft) {
                        kind = "TLDR"
                        quoteLines[0] = tldrBody
                    } else if quoteLines.count == 1, let actBody = ChatOutcomeFormatter.parseActionLine(ft) {
                        kind = "ACTION"
                        quoteLines[0] = actBody
                    } else {
                        for tag in ["NOTE", "TIP", "IMPORTANT", "WARNING", "CAUTION"] {
                            let marker = "[!\(tag)]"
                            if ft.uppercased() == marker {
                                kind = tag
                                quoteLines.removeFirst()
                                break
                            } else if ft.uppercased().hasPrefix(marker + " ") {
                                kind = tag
                                quoteLines[0] = String(ft.dropFirst(marker.count)).trimmingCharacters(in: .whitespaces)
                                break
                            }
                        }
                    }
                }
                let body = quoteLines
                    .map { $0.trimmingCharacters(in: .whitespaces) }
                    .filter { !$0.isEmpty }
                    .joined(separator: "\n")
                if !body.isEmpty || kind != "QUOTE" {
                    blocks.append(.callout(id: nextId, kind: kind, text: body))
                    nextId += 1
                }
                continue
            }

            // Standalone markdown image: ![alt](src)
            if let img = extractLeadingMarkdownImage(trimmed) {
                blocks.append(.image(id: nextId, alt: img.alt, src: img.src))
                nextId += 1
                if !img.remainder.isEmpty {
                    blocks.append(.paragraph(id: nextId, text: img.remainder))
                    nextId += 1
                }
                idx += 1
                continue
            }

            // Markdown table
            if trimmed.hasPrefix("|") && trimmed.hasSuffix("|") {
                var rows: [[String]] = []
                while idx < lines.count {
                    let t = lines[idx].trimmingCharacters(in: .whitespaces)
                    guard t.hasPrefix("|") && t.hasSuffix("|") else { break }
                    let inner = String(t.dropFirst().dropLast())
                    let cells = inner.components(separatedBy: "|").map { $0.trimmingCharacters(in: .whitespaces) }
                    let isSeparator = cells.allSatisfy { cell in
                        let stripped = cell.replacingOccurrences(of: "-", with: "").replacingOccurrences(of: ":", with: "").trimmingCharacters(in: .whitespaces)
                        return stripped.isEmpty && !cell.isEmpty
                    }
                    if !isSeparator {
                        rows.append(cells)
                    }
                    idx += 1
                }
                if !rows.isEmpty {
                    blocks.append(.table(id: nextId, rows: rows))
                    nextId += 1
                }
                continue
            }

            // Scannable TL;DR and Action Needed callouts (supports paragraphs, headings, and bullets)
            if let tldrBody = ChatOutcomeFormatter.parseTLDRLine(trimmed) {
                blocks.append(.callout(id: nextId, kind: "TLDR", text: tldrBody))
                nextId += 1
                idx += 1
                continue
            }
            if let actionBody = ChatOutcomeFormatter.parseActionLine(trimmed) {
                blocks.append(.callout(id: nextId, kind: "ACTION", text: actionBody))
                nextId += 1
                idx += 1
                continue
            }

            // Heading
            if trimmed.hasPrefix("#") {
                let hashes = trimmed.prefix(while: { $0 == "#" })
                let rest = trimmed.dropFirst(hashes.count).trimmingCharacters(in: .whitespaces)
                if !rest.isEmpty && hashes.count <= 4 {
                    blocks.append(.heading(id: nextId, level: hashes.count, text: rest))
                    nextId += 1
                    idx += 1
                    continue
                }
            }

            let indentSpaces = leadingIndentSpaces(line)
            let indentLevel = indentSpaces >= 2 ? 1 : 0

            // Bullet list item
            if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") || trimmed.hasPrefix("• ") {
                let body = String(trimmed.dropFirst(2)).trimmingCharacters(in: .whitespaces)
                blocks.append(.bullet(id: nextId, indent: indentLevel, text: body))
                nextId += 1
                idx += 1
                continue
            }

            // Numbered list item (e.g. "1. Text", "2. Text")
            if let numbered = isNumberedListStarter(trimmed) {
                blocks.append(.numbered(id: nextId, indent: indentLevel, number: numbered.number, text: numbered.body))
                nextId += 1
                idx += 1
                continue
            }

            // Paragraph (merge consecutive plain lines)
            var paraLines = [trimmed]
            idx += 1
            while idx < lines.count {
                let next = lines[idx].trimmingCharacters(in: .whitespaces)
                if next.isEmpty
                    || next.hasPrefix("#")
                    || next.hasPrefix("```")
                    || next.hasPrefix("![")
                    || next.hasPrefix(">")
                    || (next.hasPrefix("<!--") && next.hasSuffix("-->"))
                    || next.hasPrefix("- ")
                    || next.hasPrefix("* ")
                    || next.hasPrefix("• ")
                    || isNumberedListStarter(next) != nil
                    || (next.hasPrefix("|") && next.hasSuffix("|"))
                    || next == "---"
                    || next == "***"
                    || ChatOutcomeFormatter.parseTLDRLine(next) != nil
                    || ChatOutcomeFormatter.parseActionLine(next) != nil {
                    break
                }
                paraLines.append(next)
                idx += 1
            }
            blocks.append(.paragraph(id: nextId, text: paraLines.joined(separator: "\n")))
            nextId += 1
        }

        return blocks
    }
}

private struct AGYMarkdownInlineImageView: View {
    let alt: String
    let src: String
    let chatId: String
    let onTapImage: ((WatchMessageMedia, [WatchMessageMedia]) -> Void)?

    @State private var image: UIImage?
    @State private var failed = false
    @State private var retryTick = 0

    private var resolvedMedia: WatchMessageMedia? {
        AGYMediaHelper.makeWatchMedia(src: src, alt: alt, chatId: chatId)
    }

    var body: some View {
        let media = resolvedMedia
        VStack(alignment: .leading, spacing: 6) {
            Group {
                if let image {
                    ZStack(alignment: .topTrailing) {
                        Image(uiImage: image)
                            .resizable()
                            .scaledToFit()
                            .frame(maxWidth: .infinity, maxHeight: 280)
                            .background(Color.black.opacity(0.28))

                        Image(systemName: "arrow.up.left.and.arrow.down.right")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(.white)
                            .padding(7)
                            .background(Color.black.opacity(0.62))
                            .clipShape(Circle())
                            .padding(8)
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .stroke(AGYTheme.border, lineWidth: 1)
                    )
                    .contentShape(Rectangle())
                    .onTapGesture {
                        if let media {
                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                            onTapImage?(media, [media])
                        }
                    }
                } else if failed || media == nil {
                    HStack(spacing: 8) {
                        Image(systemName: "photo")
                            .font(.system(size: 13))
                            .foregroundStyle(AGYTheme.textMuted)
                        Text(alt.isEmpty ? (src as NSString).lastPathComponent : alt)
                            .font(.system(size: 12.5))
                            .foregroundStyle(AGYTheme.textSecondary)
                            .lineLimit(2)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(AGYTheme.surfaceElevated)
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .stroke(AGYTheme.border, lineWidth: 1)
                    )
                    .contentShape(Rectangle())
                    .onTapGesture {
                        if media != nil {
                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                            retryTick &+= 1
                        }
                    }
                } else {
                    ZStack {
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(AGYTheme.surfaceElevated)
                        ProgressView()
                            .controlSize(.small)
                            .tint(AGYTheme.textMuted)
                    }
                    .frame(maxWidth: .infinity)
                    .frame(height: 170)
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .stroke(AGYTheme.border, lineWidth: 1)
                    )
                }
            }

            if !alt.isEmpty {
                Text(alt)
                    .font(.system(size: 12))
                    .foregroundStyle(AGYTheme.textSecondary)
                    .lineLimit(2)
            }
        }
        .onReceive(iOSBridgeClient.shared.$mediaReloadToken.removeDuplicates()) { _ in
            if image == nil && failed {
                retryTick &+= 1
            }
        }
        .task(id: "\(media?.url ?? src)|\(retryTick)") {
            guard image == nil || retryTick > 0 else { return }
            failed = false
            guard let url = media?.url else {
                failed = true
                return
            }
            if let loaded = await iOSBridgeClient.shared.fetchMediaImage(relativePath: url, maxWidth: 900) {
                image = loaded
            } else {
                failed = true
            }
        }
    }
}

private struct AGYMarkdownCarouselView: View {
    let slides: [AGYCarouselSlide]
    let chatId: String
    let renderInline: (String) -> Text
    let onTapImage: ((WatchMessageMedia, [WatchMessageMedia]) -> Void)?
    let onOpenFileLink: ((URL) -> Void)?

    @State private var selectedIndex: Int = 0
    @State private var showGridMode: Bool = false

    private func media(for slide: AGYCarouselSlide) -> WatchMessageMedia? {
        guard !slide.imageSrc.isEmpty else { return nil }
        let label = slide.imageAlt.isEmpty ? "Slide #\(slide.index)" : slide.imageAlt
        return AGYMediaHelper.makeWatchMedia(src: slide.imageSrc, alt: label, chatId: chatId)
    }

    private var galleryMedia: [WatchMessageMedia] {
        slides.compactMap { media(for: $0) }
    }

    var body: some View {
        let clampedIndex = min(max(selectedIndex, 0), max(slides.count - 1, 0))
        let allGallery = galleryMedia

        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                HStack(spacing: 5) {
                    Image(systemName: "photo.on.rectangle.angled")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(AGYTheme.accent)
                    Text(slides.count == 1 ? "1 Slide" : "Slides (\(slides.count))")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(AGYTheme.textSecondary)
                }

                Spacer()

                if slides.count > 1 {
                    Button {
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        withAnimation(.easeInOut(duration: 0.18)) {
                            showGridMode.toggle()
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: showGridMode ? "rectangle.portrait.on.rectangle.portrait" : "square.grid.2x2")
                                .font(.system(size: 10.5, weight: .semibold))
                            Text(showGridMode ? "Cards" : "Grid")
                                .font(.system(size: 11, weight: .semibold))
                        }
                        .foregroundStyle(AGYTheme.textPrimary)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4.5)
                        .background(AGYTheme.surfaceElevated)
                        .clipShape(Capsule())
                        .overlay(Capsule().stroke(AGYTheme.border, lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                }
            }

            if showGridMode {
                let cols = [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)]
                LazyVGrid(columns: cols, spacing: 8) {
                    ForEach(slides) { slide in
                        let slideMedia = media(for: slide)
                        VStack(alignment: .leading, spacing: 5) {
                            AGYCarouselSlidePhotoBox(
                                media: slideMedia,
                                badgeLabel: "#\(slide.index)",
                                fixedHeight: 144,
                                cropToFill: true
                            ) {
                                if let slideMedia {
                                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                    onTapImage?(slideMedia, allGallery)
                                }
                            }

                            let gridTitle = !slide.imageAlt.isEmpty ? slide.imageAlt : slide.caption
                            if !gridTitle.isEmpty {
                                renderInline(gridTitle)
                                    .lineLimit(2)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                    }
                }
            } else if slides.indices.contains(clampedIndex) {
                let activeSlide = slides[clampedIndex]
                let activeMedia = media(for: activeSlide)

                VStack(alignment: .leading, spacing: 9) {
                    if activeMedia != nil || !activeSlide.imageSrc.isEmpty {
                        AGYCarouselSlidePhotoBox(
                            media: activeMedia,
                            badgeLabel: "#\(activeSlide.index) / \(slides.count)",
                            fixedHeight: 250,
                            cropToFill: false
                        ) {
                            if let activeMedia {
                                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                onTapImage?(activeMedia, allGallery)
                            }
                        }
                        .gesture(
                            DragGesture(minimumDistance: 30)
                                .onEnded { value in
                                    guard slides.count > 1 else { return }
                                    if abs(value.translation.width) > abs(value.translation.height) {
                                        if value.translation.width < -32 && clampedIndex + 1 < slides.count {
                                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                            withAnimation(.easeInOut(duration: 0.18)) {
                                                selectedIndex = clampedIndex + 1
                                            }
                                        } else if value.translation.width > 32 && clampedIndex > 0 {
                                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                            withAnimation(.easeInOut(duration: 0.18)) {
                                                selectedIndex = clampedIndex - 1
                                            }
                                        }
                                    }
                                }
                        )
                    }

                    let bodyCaption = !activeSlide.caption.isEmpty ? activeSlide.caption : activeSlide.imageAlt
                    if !bodyCaption.isEmpty {
                        renderInline(bodyCaption)
                            .lineSpacing(2.5)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }

                    if slides.count > 1 {
                        HStack(spacing: 6) {
                            Button {
                                guard clampedIndex > 0 else { return }
                                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                withAnimation(.easeInOut(duration: 0.16)) {
                                    selectedIndex = clampedIndex - 1
                                }
                            } label: {
                                Image(systemName: "chevron.left")
                                    .font(.system(size: 11, weight: .bold))
                                    .foregroundStyle(clampedIndex > 0 ? AGYTheme.textPrimary : AGYTheme.textMuted)
                                    .frame(width: 28, height: 28)
                                    .background(AGYTheme.surfaceElevated)
                                    .clipShape(Circle())
                                    .overlay(Circle().stroke(AGYTheme.border, lineWidth: 1))
                            }
                            .buttonStyle(.plain)
                            .disabled(clampedIndex == 0)

                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 5) {
                                    ForEach(Array(slides.enumerated()), id: \.element.id) { idx, slide in
                                        let isCurrent = (idx == clampedIndex)
                                        Button {
                                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                            withAnimation(.easeInOut(duration: 0.16)) {
                                                selectedIndex = idx
                                            }
                                        } label: {
                                            Text("#\(slide.index)")
                                                .font(.system(size: 11.5, weight: .bold, design: .rounded))
                                                .foregroundStyle(isCurrent ? Color.black : AGYTheme.textSecondary)
                                                .padding(.horizontal, 9)
                                                .padding(.vertical, 5)
                                                .background(isCurrent ? AGYTheme.accent : AGYTheme.surfaceElevated)
                                                .clipShape(Capsule())
                                                .overlay(
                                                    Capsule().stroke(isCurrent ? Color.clear : AGYTheme.border, lineWidth: 1)
                                                )
                                        }
                                        .buttonStyle(.plain)
                                    }
                                }
                            }

                            Button {
                                guard clampedIndex + 1 < slides.count else { return }
                                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                withAnimation(.easeInOut(duration: 0.16)) {
                                    selectedIndex = clampedIndex + 1
                                }
                            } label: {
                                Image(systemName: "chevron.right")
                                    .font(.system(size: 11, weight: .bold))
                                    .foregroundStyle(clampedIndex + 1 < slides.count ? AGYTheme.textPrimary : AGYTheme.textMuted)
                                    .frame(width: 28, height: 28)
                                    .background(AGYTheme.surfaceElevated)
                                    .clipShape(Circle())
                                    .overlay(Circle().stroke(AGYTheme.border, lineWidth: 1))
                            }
                            .buttonStyle(.plain)
                            .disabled(clampedIndex + 1 >= slides.count)
                        }
                    }
                }
            }
        }
        .padding(11)
        .background(AGYTheme.surface)
        .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 13, style: .continuous)
                .stroke(AGYTheme.border, lineWidth: 1)
        )
        .environment(\.openURL, OpenURLAction { url in
            if url.isFileURL {
                onOpenFileLink?(url)
                return .handled
            }
            if iOSBridgeClient.extractLocalhostPort(from: url) != nil {
                Task { @MainActor in
                    iOSBridgeClient.shared.openMacLocalhostURL(url)
                }
                return .handled
            }
            return .systemAction
        })
    }
}

private struct AGYCarouselSlidePhotoBox: View {
    let media: WatchMessageMedia?
    let badgeLabel: String
    let fixedHeight: CGFloat
    let cropToFill: Bool
    let onTap: () -> Void

    @State private var image: UIImage?
    @State private var failed = false
    @State private var retryTick = 0

    var body: some View {
        ZStack(alignment: .topLeading) {
            Color.black.opacity(0.32)
                .frame(maxWidth: .infinity)
                .frame(height: fixedHeight)
                .overlay {
                    if let image {
                        if cropToFill {
                            Image(uiImage: image)
                                .resizable()
                                .scaledToFill()
                        } else {
                            Image(uiImage: image)
                                .resizable()
                                .scaledToFit()
                        }
                    } else if failed || media == nil {
                        VStack(spacing: 5) {
                            Image(systemName: "photo")
                                .font(.system(size: 18))
                                .foregroundStyle(AGYTheme.textMuted)
                            Text("Image unavailable")
                                .font(.system(size: 11))
                                .foregroundStyle(AGYTheme.textMuted)
                        }
                    } else {
                        ProgressView()
                            .controlSize(.small)
                            .tint(AGYTheme.textMuted)
                    }
                }
                .clipped()

            HStack {
                Text(badgeLabel)
                    .font(.system(size: 11, weight: .bold, design: .rounded))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 7.5)
                    .padding(.vertical, 3.5)
                    .background(Color.black.opacity(0.70))
                    .clipShape(Capsule())

                Spacer()

                if image != nil {
                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                        .font(.system(size: 10.5, weight: .bold))
                        .foregroundStyle(.white)
                        .padding(6.5)
                        .background(Color.black.opacity(0.65))
                        .clipShape(Circle())
                }
            }
            .padding(8)
        }
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(AGYTheme.border, lineWidth: 1)
        )
        .contentShape(Rectangle())
        .onTapGesture {
            if image == nil && failed && media != nil {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                retryTick &+= 1
            } else {
                onTap()
            }
        }
        .onReceive(iOSBridgeClient.shared.$mediaReloadToken.removeDuplicates()) { _ in
            if image == nil && failed {
                retryTick &+= 1
            }
        }
        .task(id: "\(media?.url ?? "")|\(retryTick)") {
            failed = false
            if retryTick == 0 { image = nil }
            guard let url = media?.url, !url.isEmpty else {
                failed = true
                return
            }
            if let loaded = await iOSBridgeClient.shared.fetchMediaImage(relativePath: url, maxWidth: 900) {
                image = loaded
            } else {
                failed = true
            }
        }
    }
}

// MARK: - Native Camera Picker

struct CameraCaptureView: UIViewControllerRepresentable {
    let onCapture: (UIImage?) -> Void
    @Environment(\.dismiss) private var dismiss

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = .camera
        picker.cameraCaptureMode = .photo
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: UIImagePickerController, context: Context) {}

    final class Coordinator: NSObject, UINavigationControllerDelegate, UIImagePickerControllerDelegate {
        let parent: CameraCaptureView
        init(_ parent: CameraCaptureView) { self.parent = parent }

        func imagePickerController(_ picker: UIImagePickerController, didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            let img = info[.originalImage] as? UIImage
            parent.onCapture(img)
            parent.dismiss()
        }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
            parent.onCapture(nil)
            parent.dismiss()
        }
    }
}

// MARK: - Settings Screen

struct iOSSettingsView: View {
    @ObservedObject var client = iOSBridgeClient.shared
    @Environment(\.dismiss) private var dismiss
    @State private var draftHost = ""
    @State private var draftRemoteURL = ""
    @State private var draftToken = ""
    @State private var draftCloudURL = ""
    @State private var draftCloudToken = ""
    @State private var showScanner = false
    @State private var showActionButtonGuide = false
    @State private var scanFeedback: String?
    @State private var scanFeedbackIsError = false
    @State private var cloudSaveFeedback: String?

    private var settingsFormCore: some View {
        Form {
            macConnectionSection
            actionButtonSection
            discoveredMacsSection
            internetAccessSection
            localNetworkSection
            accountSection
            quotaLimitsSection
            modelQuotasSection
            planAndCreditsSection
            cloudFallbackSection
            notificationsSection
            statusSection
            desktopClientsSection
        }
    }

    // Staged so no single expression carries the whole settings modifier list.
    private var settingsFormWithChrome: some View {
        settingsFormCore
            .navigationTitle("Settings")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
            .sheet(isPresented: $showActionButtonGuide) {
                DoubleTapGuide()
            }
            .sheet(isPresented: $showScanner) {
                QRScannerSheet { scanned in
                    let res = client.applyPairingString(scanned, origin: .scannedInApp)
                    draftHost = client.hostAddress
                    draftRemoteURL = client.remoteURL
                    draftToken = client.authToken
                    draftCloudURL = client.cloudFallbackURL
                    draftCloudToken = client.cloudAuthToken
                    scanFeedback = res.message
                    scanFeedbackIsError = !res.ok
                    if res.ok {
                        Task {
                            for _ in 0..<16 {
                                try? await Task.sleep(nanoseconds: 500_000_000)
                                if client.isConnected {
                                    dismiss()
                                    return
                                }
                            }
                            if let err = client.lastError {
                                scanFeedback = err
                                scanFeedbackIsError = true
                            }
                        }
                    }
                }
            }
    }

    private var settingsFormWithStateSync: some View {
        settingsFormWithChrome
            .onChange(of: client.hostAddress) { _, newValue in
                draftHost = newValue
            }
            .onChange(of: client.remoteURL) { _, newValue in
                draftRemoteURL = newValue
            }
            .onChange(of: client.authToken) { _, newValue in
                draftToken = newValue
            }
            .onChange(of: client.cloudFallbackURL) { _, newValue in
                draftCloudURL = newValue
            }
            .onChange(of: client.cloudAuthToken) { _, newValue in
                draftCloudToken = newValue
            }
    }

    private var settingsFormWithLifecycle: some View {
        settingsFormWithStateSync
            .onAppear {
                draftHost = client.hostAddress
                draftRemoteURL = client.remoteURL
                draftToken = client.authToken
                draftCloudURL = client.cloudFallbackURL
                draftCloudToken = client.cloudAuthToken
                if client.isConnected {
                    Task { await client.fetchAccountStatus(forceRefresh: false) }
                }
            }
            .refreshable {
                await client.fetchAccountStatus(forceRefresh: true)
            }
    }

    var body: some View {
        NavigationStack {
            settingsFormWithLifecycle
        }
    }

    // MARK: - Mac Connection
    //
    // Kept first in the Form: on a fresh install every account and quota section below it is empty,
    // which pushed the only way to pair a Mac off the bottom of the screen.

    @ViewBuilder
    private var macConnectionSection: some View {
        Section {
            autoAttachRow
            scanQRRow
            if let feedback = scanFeedback {
                Text(feedback)
                    .font(.caption)
                    .foregroundStyle(scanFeedbackIsError ? .orange : .green)
            }
        } header: {
            Text("Mac Connection")
        } footer: {
            Text(macConnectionFooter)
        }
    }

    @ViewBuilder
    private var actionButtonSection: some View {
        Section {
            Button {
                showActionButtonGuide = true
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "hand.draw.fill")
                        .font(.subheadline)
                        .foregroundStyle(.white)
                        .frame(width: 34, height: 34)
                        .background(Color.red.opacity(0.88))
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Action Button Site Screenshot")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                        Text("Snap any page in Safari or Chrome, switch to Full Page, draw in red, dictate via Parakeet & open chat")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
            }
        } header: {
            Text("Action Button & Shortcuts")
        }
    }

    private var macConnectionFooter: String {
        if client.isUnpaired {
            return "\(ProductName.notchApp) has to be installed and running on the Mac. Open it there, pick Connect iPhone, and scan the QR code it shows."
        }
        return "Your iPhone automatically discovers fresh HTTPS tunnel URLs whenever your MacBook is running and online."
    }

    private var autoAttachSubtitle: String {
        if client.isAutoDiscovering {
            return "Syncing encrypted tunnel..."
        }
        if !client.canAutoAttach {
            return "Needs a pairing token first. Scan the QR code below."
        }
        return "Automatic over Internet & Wi-Fi (no QR required)"
    }

    /// Auto-attach resolves the endpoint from the pairing token, so with no token there is nothing to
    /// resolve. It used to spin for a frame and silently do nothing.
    private var autoAttachRow: some View {
        Button {
            Task {
                await client.forceReconnectNow()
                draftHost = client.hostAddress
                draftRemoteURL = client.remoteURL
                draftToken = client.authToken
            }
        } label: {
            HStack(spacing: 10) {
                Image(systemName: "bolt.horizontal.icloud.fill")
                    .font(.subheadline)
                    .foregroundStyle(.white)
                    .frame(width: 34, height: 34)
                    .background(client.canAutoAttach ? Color.green : Color.secondary.opacity(0.4))
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                VStack(alignment: .leading, spacing: 2) {
                    Text("Auto-Attach to Mac")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                    Text(autoAttachSubtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if client.isAutoDiscovering {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Image(systemName: "arrow.clockwise")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(client.canAutoAttach ? AGYTheme.accent : Color.secondary)
                }
            }
            .padding(.vertical, 4)
        }
        .disabled(!client.canAutoAttach)
    }

    private var scanQRTitle: String {
        client.isUnpaired ? "Scan QR Code from \(ProductName.notchApp)" : "Scan QR Code"
    }

    private var scanQRSubtitle: String {
        client.isUnpaired ? "Pairs this iPhone with your Mac" : "Use this to switch to another Mac"
    }

    private var scanQRRow: some View {
        Button {
            showScanner = true
        } label: {
            HStack(spacing: 10) {
                Image(systemName: "qrcode.viewfinder")
                    .font(.title3)
                    .foregroundStyle(.white)
                    .frame(width: 34, height: 34)
                    .background(AGYTheme.accent.opacity(0.75))
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                VStack(alignment: .leading, spacing: 2) {
                    Text(scanQRTitle)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.primary)
                    Text(scanQRSubtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
            .padding(.vertical, 4)
        }
    }

    // MARK: - Macs On This Wi-Fi
    //
    // Always rendered. Hiding the whole section while the list was empty meant a new user whose HUD
    // was not running saw no sign that the app was even looking.

    @ViewBuilder
    private var discoveredMacsSection: some View {
        Section("Macs on this Wi-Fi") {
            if !client.discoveredMacs.isEmpty {
                ForEach(client.discoveredMacs) { mac in
                    discoveredMacRow(mac)
                }
            } else if let issue = client.discoveryIssue {
                discoveryIssueRow(issue)
            } else {
                discoveredMacsEmptyRow
            }
        }
    }

    private var discoveredMacsEmptyRow: some View {
        HStack(spacing: 10) {
            ProgressView()
                .controlSize(.small)
            Text("Searching for Macs running \(ProductName.notchApp) on this Wi-Fi")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func discoveryIssueRow(_ issue: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(issue)
                .font(.caption)
                .foregroundStyle(.orange)
            Button("Open iPhone Settings") {
                client.openSystemSettings()
            }
            .font(.caption.weight(.semibold))
        }
    }

    private func discoveredMacRow(_ mac: DiscoveredMac) -> some View {
        Button {
            draftHost = mac.endpoint
            client.hostAddress = mac.endpoint
            Task {
                await client.refreshStatus()
                if client.isConnected { dismiss() }
            }
        } label: {
            VStack(alignment: .leading) {
                Text(mac.name)
                Text(mac.endpoint)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    // MARK: - Manual Addresses

    private var internetAccessSection: some View {
        Section("Internet Access (HTTPS)") {
            TextField("https://xxxx.trycloudflare.com", text: $draftRemoteURL)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)

            SecureField("Access Token", text: $draftToken)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
        }
    }

    private var localNetworkSection: some View {
        Section {
            TextField("mac.local:17389", text: $draftHost)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)

            Button("Save & Connect") {
                client.hostAddress = draftHost.trimmingCharacters(in: .whitespacesAndNewlines)
                client.remoteURL = draftRemoteURL.trimmingCharacters(in: .whitespacesAndNewlines)
                client.authToken = draftToken.trimmingCharacters(in: .whitespacesAndNewlines)
                client.cloudFallbackURL = draftCloudURL.trimmingCharacters(in: .whitespacesAndNewlines)
                client.cloudAuthToken = draftCloudToken.trimmingCharacters(in: .whitespacesAndNewlines)
                Task {
                    await client.refreshStatus()
                    if client.isConnected { dismiss() }
                }
            }
        } header: {
            Text("Local Network (Wi-Fi)")
        } footer: {
            Text("\(ProductName.notchApp) prints this address on the Mac next to Connect iPhone. It looks like macbook.local:17389.")
        }
    }

    // MARK: - Cloud Fallback

    @ViewBuilder
    private var cloudFallbackSection: some View {
        Section {
            Picker("Routing Mode", selection: Binding(
                get: { client.cloudFallbackMode },
                set: { nextMode in
                    client.cloudFallbackMode = nextMode
                    Task { await client.refreshStatus() }
                }
            )) {
                ForEach(CloudFallbackMode.allCases) { mode in
                    Text(mode.label).tag(mode)
                }
            }

            TextField("https://cloud.yourdomain.com", text: $draftCloudURL)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)

            SecureField("Cloud Access Token (optional, uses Mac token if empty)", text: $draftCloudToken)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()

            HStack {
                Button("Save Cloud Fallback") {
                    client.cloudFallbackURL = draftCloudURL.trimmingCharacters(in: .whitespacesAndNewlines)
                    client.cloudAuthToken = draftCloudToken.trimmingCharacters(in: .whitespacesAndNewlines)
                    cloudSaveFeedback = client.cloudBaseURLString.isEmpty ? "Cloud fallback cleared" : "Cloud fallback saved"
                    Task {
                        await client.refreshStatus()
                    }
                }
                Spacer()
                if client.isUsingCloudFallback {
                    Button(client.isCheckingMacWake ? "Checking Mac..." : "Check Mac Now") {
                        Task {
                            let switched = await client.checkMacAndSwitchBackIfOnline()
                            cloudSaveFeedback = switched ? "Switched back to Mac" : "Mac is still asleep"
                        }
                    }
                    .disabled(client.isCheckingMacWake)
                    .font(.caption.weight(.semibold))
                }
            }

            if let cloudMsg = cloudSaveFeedback {
                Text(cloudMsg)
                    .font(.caption)
                    .foregroundStyle(.green)
            }
        } header: {
            Text("24/7 Cloud Fallback Runtime")
        } footer: {
            Text("While your MacBook is awake, iPhone drives Mac directly with 100% of local tools. When Mac sleeps or turns off, chats and agent launches route automatically to your 24/7 Cloud server (pausing Social Chrome :9222, Xcode/USB, Mac CoreAudio & Keychain until Mac wakes).")
        }
    }

    // MARK: - Notifications

    private var notificationsFooter: String {
        if client.notificationsDenied {
            return "Notifications are turned off for \(ProductName.display). iPhone will not ask again, so they have to be switched back on in Settings."
        }
        return "Notifications are automatically mirrored to Apple Watch when your iPhone screen is locked."
    }

    @ViewBuilder
    private var notificationsSection: some View {
        Section {
            Toggle("Agent waiting for reply", isOn: $client.notifyOnWaiting)
            Toggle("Agent finished task", isOn: $client.notifyOnComplete)
            if client.notificationsDenied {
                // Asking again after a refusal returns false without showing anything, so the button
                // would never do more than nothing.
                Button("Open iPhone Settings") {
                    client.openSystemSettings()
                }
                .foregroundStyle(.orange)
            } else if !client.notificationsAuthorized {
                Button("Enable Notifications") {
                    client.requestNotificationPermission()
                }
                .foregroundStyle(.orange)
            } else {
                Button("Test Notification (iPhone + Watch)") {
                    client.sendTestNotification()
                }
            }
        } header: {
            Text("Notifications (iPhone & Apple Watch)")
        } footer: {
            Text(notificationsFooter)
        }
    }

    // MARK: - Status

    private var statusLine: String {
        if client.isConnected {
            return client.isUsingCloudFallback ? "Connected (Cloud Fallback): \(client.hostName)" : "Connected: \(client.hostName)"
        }
        if client.isUnpaired {
            return "No Mac paired yet"
        }
        return client.lastError ?? "Offline"
    }

    @ViewBuilder
    private var statusSection: some View {
        Section("Status") {
            HStack {
                Circle()
                    .fill(client.isConnected ? (client.isUsingCloudFallback ? AGYTheme.accent : Color.green) : Color.red)
                    .frame(width: 8, height: 8)
                Text(statusLine)
            }
            if client.isConnected {
                HStack {
                    Image(systemName: client.activeTransport.iconName)
                        .foregroundStyle(AGYTheme.accent)
                    Text("Channel: \(client.activeTransport.label)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if client.isUsingCloudFallback {
                    Text("Paused until Mac wakes: \(client.activeUnavailableMacToolsSummary)")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                }
            }
            Text(appVersionLine)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var appVersionLine: String {
        let ver = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0"
        let bld = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"
        return "Version: \(ver) (\(bld))"
    }

    // MARK: - Antigravity Desktop Clients

    @ViewBuilder
    private var desktopClientsSection: some View {
        if !client.desktopClients.isEmpty {
            Section {
                ForEach(client.desktopClients) { desktopClient in
                    desktopClientRow(desktopClient)
                }
            } header: {
                Text("Antigravity Clients")
            } footer: {
                Text("All clients share the same projects and chat logs. Replies, approvals and new chats go to whichever client already has the chat open, so nothing needs to be switched here.")
            }
        }
    }

    private func desktopClientRow(_ desktopClient: DesktopClientInfo) -> some View {
        HStack(spacing: 10) {
            Circle()
                .fill(desktopClient.isRunning == true ? Color.green : Color.secondary.opacity(0.4))
                .frame(width: 8, height: 8)
            VStack(alignment: .leading, spacing: 2) {
                Text(desktopClient.label)
                Text(desktopClient.accountLabel)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if desktopClient.isRunning == true {
                Text(desktopClient.isFrontmost == true ? "Active" : "Online")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            } else {
                Button("Wake") {
                    Task { await client.launchDesktopClient(id: desktopClient.id) }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
    }

    // MARK: - Antigravity Account & Model Quotas

    @ViewBuilder
    private var accountSection: some View {
        Section {
            if let acct = client.accountStatus?.account {
                HStack(spacing: 12) {
                    accountAvatarView(for: acct)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(acct.name.isEmpty ? "Antigravity Account" : acct.name)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                        if !acct.email.isEmpty {
                            Text(acct.email)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        HStack(spacing: 6) {
                            if let tier = acct.tierName, !tier.isEmpty {
                                Text(tier)
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(AGYTheme.accent)
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 2)
                                    .background(AGYTheme.accent.opacity(0.15))
                                    .clipShape(Capsule())
                            }
                            if let plan = acct.planName, !plan.isEmpty,
                               plan.lowercased() != (acct.tierName ?? "").lowercased() {
                                Text(plan)
                                    .font(.caption2.weight(.medium))
                                    .foregroundStyle(.secondary)
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 2)
                                    .background(Color.secondary.opacity(0.14))
                                    .clipShape(Capsule())
                            }
                        }
                        .padding(.top, 2)
                    }
                    Spacer()
                    Button {
                        Task { await client.fetchAccountStatus(forceRefresh: true) }
                    } label: {
                        if client.isLoadingAccount {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Image(systemName: "arrow.clockwise")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(AGYTheme.accent)
                        }
                    }
                    .buttonStyle(.plain)
                    .disabled(client.isLoadingAccount)
                }
                .padding(.vertical, 4)
            } else if client.isLoadingAccount {
                HStack(spacing: 10) {
                    ProgressView()
                    Text("Loading Antigravity account...")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 4)
            } else {
                HStack(spacing: 10) {
                    Image(systemName: "person.crop.circle.badge.exclamationmark")
                        .font(.title3)
                        .foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Account Unavailable")
                            .font(.subheadline.weight(.medium))
                        Text(client.accountError ?? (client.isConnected ? "Tap refresh to fetch account and model quotas." : "Connect to your Mac to view account and quotas."))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    if client.isConnected {
                        Button("Retry") {
                            Task { await client.fetchAccountStatus(forceRefresh: true) }
                        }
                        .font(.caption.weight(.semibold))
                    }
                }
                .padding(.vertical, 4)
            }
        } header: {
            Text("Antigravity Account")
        }
    }

    @ViewBuilder
    private var quotaLimitsSection: some View {
        if let groups = client.accountStatus?.quotaGroups, !groups.isEmpty {
            Section {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(Array(groups.enumerated()), id: \.element.id) { idx, group in
                        if idx > 0 {
                            Divider()
                                .opacity(0.45)
                        }
                        VStack(alignment: .leading, spacing: 7) {
                            Text(group.name)
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(.primary)

                            ForEach(group.buckets) { bucket in
                                let isWeekly = bucket.window.lowercased() == "weekly"
                                VStack(alignment: .leading, spacing: 4) {
                                    HStack(spacing: 6) {
                                        Label(
                                            bucket.name,
                                            systemImage: isWeekly ? "calendar" : "clock"
                                        )
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(isWeekly ? AGYTheme.accent : .secondary)
                                        .labelStyle(.titleAndIcon)

                                        Spacer(minLength: 4)

                                        if let resetStr = formatResetTime(bucket.resetTime) {
                                            Text(resetStr)
                                                .font(.system(size: 10.5).monospacedDigit())
                                                .foregroundStyle(.secondary)
                                                .lineLimit(1)
                                        }

                                        Text("\(bucket.remainingPercent)%")
                                            .font(.footnote.weight(.bold).monospacedDigit())
                                            .foregroundStyle(quotaColor(for: bucket.remainingFraction))
                                            .frame(minWidth: 34, alignment: .trailing)
                                    }

                                    GeometryReader { geo in
                                        ZStack(alignment: .leading) {
                                            Capsule()
                                                .fill(Color.secondary.opacity(0.18))
                                            Capsule()
                                                .fill(quotaColor(for: bucket.remainingFraction))
                                                .frame(width: max(4, geo.size.width * CGFloat(max(0, min(1, bucket.remainingFraction)))))
                                        }
                                    }
                                    .frame(height: 5)
                                }
                            }
                        }
                    }
                }
                .listRowInsets(EdgeInsets(top: 10, leading: 14, bottom: 10, trailing: 14))
            } header: {
                Text("Quota Limits")
            } footer: {
                Text("Shared weekly & 5-hour limits per model group.")
            }
        }
    }

    @ViewBuilder
    private var modelQuotasSection: some View {
        if let quotas = client.accountStatus?.modelQuotas, !quotas.isEmpty {
            Section {
                VStack(spacing: 9) {
                    ForEach(quotas) { quota in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 5) {
                                Text(quota.name)
                                    .font(.footnote.weight(.medium))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                    .layoutPriority(1)
                                if let tag = quota.tagTitle, !tag.isEmpty {
                                    let isWarn = (tag == "Leaving Soon" || tag == "Notice")
                                    Text(tag)
                                        .font(.system(size: 9, weight: .semibold))
                                        .foregroundStyle(isWarn ? Color.orange : AGYTheme.accent)
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 1)
                                        .background((isWarn ? Color.orange : AGYTheme.accent).opacity(0.14))
                                        .clipShape(Capsule())
                                        .lineLimit(1)
                                }
                                Spacer(minLength: 4)
                                if let resetStr = formatResetTime(quota.resetTime) {
                                    Text(resetStr)
                                        .font(.system(size: 10).monospacedDigit())
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                                Text("\(quota.remainingPercent)%")
                                    .font(.footnote.weight(.bold).monospacedDigit())
                                    .foregroundStyle(quotaColor(for: quota.remainingFraction))
                                    .frame(minWidth: 34, alignment: .trailing)
                            }

                            GeometryReader { geo in
                                ZStack(alignment: .leading) {
                                    Capsule()
                                        .fill(Color.secondary.opacity(0.18))
                                    Capsule()
                                        .fill(quotaColor(for: quota.remainingFraction))
                                        .frame(width: max(4, geo.size.width * CGFloat(max(0, min(1, quota.remainingFraction)))))
                                }
                            }
                            .frame(height: 4)
                        }
                    }
                }
                .listRowInsets(EdgeInsets(top: 10, leading: 14, bottom: 10, trailing: 14))
            } header: {
                Text("Model Quotas")
            } footer: {
                if let fetched = formatFetchedAt(client.accountStatus?.fetchedAt) {
                    Text("Live limits from Antigravity desktop · Updated \(fetched)")
                } else {
                    Text("Live limits from Antigravity desktop.")
                }
            }
        }
    }

    @ViewBuilder
    private var planAndCreditsSection: some View {
        if let acct = client.accountStatus?.account {
            let hasCredits = acct.availablePromptCredits != nil || acct.availableFlowCredits != nil
            let features = acct.features ?? []
            if hasCredits || !features.isEmpty {
                Section("Plan & Credits") {
                    if let pc = acct.availablePromptCredits {
                        HStack {
                            Text("Prompt Credits")
                            Spacer()
                            Text("\(pc)")
                                .font(.subheadline.weight(.semibold).monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }
                    if let fc = acct.availableFlowCredits {
                        HStack {
                            Text("Flow Credits")
                            Spacer()
                            Text("\(fc)")
                                .font(.subheadline.weight(.semibold).monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }
                    if !features.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("Enabled Capabilities")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Text(features.joined(separator: " · "))
                                .font(.caption)
                                .foregroundStyle(.primary)
                        }
                        .padding(.vertical, 2)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func accountAvatarView(for acct: AccountInfo) -> some View {
        if let b64 = acct.avatarBase64,
           let data = Data(base64Encoded: b64),
           let uiImg = UIImage(data: data) {
            Image(uiImage: uiImg)
                .resizable()
                .aspectRatio(contentMode: .fill)
                .frame(width: 44, height: 44)
                .clipShape(Circle())
        } else {
            let initials = acct.name
                .split(separator: " ")
                .prefix(2)
                .compactMap { $0.first }
                .map(String.init)
                .joined()
                .uppercased()
            ZStack {
                Circle()
                    .fill(AGYTheme.accent.opacity(0.18))
                Text(initials.isEmpty ? "AG" : initials)
                    .font(.subheadline.weight(.bold))
                    .foregroundStyle(AGYTheme.accent)
            }
            .frame(width: 44, height: 44)
        }
    }

    private func quotaColor(for fraction: Double) -> Color {
        if fraction >= 0.5 { return .green }
        if fraction >= 0.2 { return .orange }
        return .red
    }

    private func formatResetTime(_ isoString: String?) -> String? {
        guard let isoString, !isoString.isEmpty else { return nil }
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        var date = iso.date(from: isoString)
        if date == nil {
            iso.formatOptions = [.withInternetDateTime]
            date = iso.date(from: isoString)
        }
        guard let resetDate = date else { return nil }
        let remaining = Int(resetDate.timeIntervalSinceNow)
        if remaining <= 0 {
            return "soon"
        }
        let days = remaining / 86400
        let hours = (remaining % 86400) / 3600
        let mins = (remaining % 3600) / 60
        if days > 0 {
            return "\(days)d \(hours)h"
        }
        if hours > 0 {
            return "\(hours)h \(mins)m"
        }
        return "\(max(1, mins))m"
    }

    private func formatFetchedAt(_ isoString: String?) -> String? {
        guard let isoString, !isoString.isEmpty else { return nil }
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime]
        guard let date = iso.date(from: isoString) else { return nil }
        let df = DateFormatter()
        df.timeStyle = .short
        df.dateStyle = .none
        return df.string(from: date)
    }
}

// MARK: - Native AVFoundation QR Scanner

// MARK: - First-Run Pairing

/// Shown in place of the agent list while nothing has ever been paired. Without an address the
/// normal list has nothing to poll, so it used to sit there claiming to be connecting forever.
/// Once a Mac answers, the root view swaps this out and this screen is never built again.
struct iOSPairingView: View {
    /// `true` when presented over the paired UI from the header pill or the offline banner.
    var isSheet = false
    /// Called when the user wants into the app without pairing a Mac first.
    var onSkip: () -> Void = {}

    @ObservedObject private var client = iOSBridgeClient.shared
    @Environment(\.dismiss) private var dismiss
    @State private var showScanner = false
    @State private var pastedLink = ""
    @State private var feedback: String?
    @State private var feedbackIsError = false
    @State private var isConnecting = false

    var body: some View {
        ZStack {
            AGYTheme.bg
                .ignoresSafeArea()

            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    introBlock
                    requirementsBlock
                    discoveredMacsBlock
                    scanBlock
                    pasteLinkBlock
                    feedbackBlock
                    escapeHatchBlock
                }
                .padding(.horizontal, 18)
                .padding(.top, isSheet ? 20 : 34)
                .padding(.bottom, 36)
                .readableColumn(620)
            }
        }
        .sheet(isPresented: $showScanner) {
            QRScannerSheet { scanned in
                applyPairingText(scanned, origin: .scannedInApp)
            }
        }
        .onAppear {
            client.startBonjourDiscovery()
        }
    }

    // MARK: Blocks

    private var introBlock: some View {
        VStack(alignment: .leading, spacing: 10) {
            Image(systemName: "laptopcomputer.and.iphone")
                .font(.system(size: 30, weight: .regular))
                .foregroundStyle(AGYTheme.accent)
            Text("Connect a Mac")
                .font(.system(size: 26, weight: .bold))
                .foregroundStyle(AGYTheme.textPrimary)
            Text("This app steers the coding agents that run on your Mac. It shows what they are doing, and lets you reply, approve and start new work from your phone. The agents stay on the Mac, so a Mac has to be connected first.")
                .font(.system(size: 14))
                .foregroundStyle(AGYTheme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var requirementsBlock: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("On the Mac")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(AGYTheme.textSecondary)
            requirementRow(index: 1, text: "Install \(ProductName.notchApp) and launch it.")
            requirementRow(index: 2, text: "Leave it running. It is what this phone talks to.")
            requirementRow(index: 3, text: "Put both devices on the same Wi-Fi for the quickest setup.")
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(AGYTheme.surface)
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .stroke(AGYTheme.border, lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 12))
    }

    private func requirementRow(index: Int, text: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Text("\(index)")
                .font(.system(size: 11, weight: .bold))
                .foregroundStyle(AGYTheme.accent)
                .frame(width: 18, height: 18)
                .background(AGYTheme.accent.opacity(0.16))
                .clipShape(Circle())
            Text(text)
                .font(.system(size: 13))
                .foregroundStyle(AGYTheme.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
    }

    @ViewBuilder
    private var discoveredMacsBlock: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Macs on this Wi-Fi")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(AGYTheme.textSecondary)
            if !client.discoveredMacs.isEmpty {
                ForEach(client.discoveredMacs) { mac in
                    discoveredMacRow(mac)
                }
            } else if let issue = client.discoveryIssue {
                discoveryIssueRow(issue)
            } else {
                searchingRow
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(AGYTheme.surface)
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .stroke(AGYTheme.border, lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 12))
    }

    private var searchingRow: some View {
        HStack(spacing: 10) {
            ProgressView()
                .controlSize(.small)
            Text("Searching for Macs running \(ProductName.notchApp) on this Wi-Fi")
                .font(.system(size: 12))
                .foregroundStyle(AGYTheme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func discoveryIssueRow(_ issue: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(issue)
                .font(.system(size: 12))
                .foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
            Button("Open iPhone Settings") {
                client.openSystemSettings()
            }
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(AGYTheme.accent)
        }
    }

    private func discoveredMacRow(_ mac: DiscoveredMac) -> some View {
        Button {
            connect(to: mac.endpoint)
        } label: {
            HStack(spacing: 10) {
                Image(systemName: "laptopcomputer")
                    .font(.system(size: 14))
                    .foregroundStyle(AGYTheme.accent)
                VStack(alignment: .leading, spacing: 2) {
                    Text(mac.name)
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(AGYTheme.textPrimary)
                    Text(mac.endpoint)
                        .font(.system(size: 11))
                        .foregroundStyle(AGYTheme.textMuted)
                }
                Spacer(minLength: 8)
                Image(systemName: "chevron.right")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(AGYTheme.textMuted)
            }
            .padding(.vertical, 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isConnecting)
    }

    private var scanBlock: some View {
        Button {
            showScanner = true
        } label: {
            HStack(spacing: 12) {
                Image(systemName: "qrcode.viewfinder")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(.white)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Scan the QR code")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.white)
                    Text("In \(ProductName.notchApp) on the Mac, pick Connect iPhone")
                        .font(.system(size: 12))
                        .foregroundStyle(.white.opacity(0.75))
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(AGYTheme.accent)
            .clipShape(RoundedRectangle(cornerRadius: 12))
        }
        .buttonStyle(.plain)
    }

    private var pasteLinkBlock: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Or paste a pairing link")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(AGYTheme.textSecondary)
            TextField("antigravity-remote://pair?... or mac.local:17389", text: $pastedLink)
                .font(.system(size: 13))
                .foregroundStyle(AGYTheme.textPrimary)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .background(AGYTheme.surfaceElevated)
                .clipShape(RoundedRectangle(cornerRadius: 10))
            Button("Connect") {
                applyPairingText(pastedLink, origin: .typedInApp)
            }
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(AGYTheme.accent)
            .disabled(isConnecting || pastedLink.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(AGYTheme.surface)
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .stroke(AGYTheme.border, lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 12))
    }

    @ViewBuilder
    private var feedbackBlock: some View {
        if isConnecting {
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                Text("Connecting...")
                    .font(.system(size: 12))
                    .foregroundStyle(AGYTheme.textSecondary)
            }
        } else if let feedback {
            Text(feedback)
                .font(.system(size: 12))
                .foregroundStyle(feedbackIsError ? .orange : Color.green)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var escapeHatchBlock: some View {
        Button {
            if isSheet {
                dismiss()
            } else {
                onSkip()
            }
        } label: {
            Text(isSheet ? "Close" : "Look around without a Mac")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(AGYTheme.textSecondary)
        }
        .buttonStyle(.plain)
        .frame(maxWidth: .infinity, alignment: .center)
        .padding(.top, 4)
    }

    // MARK: Actions

    /// Stores a Mac the user picked from the Wi-Fi list and checks whether it answers.
    private func connect(to endpoint: String) {
        guard !isConnecting else { return }
        isConnecting = true
        feedback = nil
        client.hostAddress = endpoint
        Task {
            await client.refreshStatus()
            isConnecting = false
            if client.isConnected {
                client.requestNotificationPermissionAfterPairing()
                if isSheet { dismiss() }
            } else {
                feedbackIsError = true
                feedback = client.lastError ?? "That Mac did not answer. Check that \(ProductName.notchApp) is running on it."
            }
        }
    }

    /// Applies a scanned QR payload or a pasted pairing link, then reports whether the Mac answered.
    private func applyPairingText(_ raw: String, origin: PairingOrigin) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !isConnecting else { return }
        let result = client.applyPairingString(trimmed, origin: origin)
        feedbackIsError = !result.ok
        feedback = result.message
        guard result.ok else { return }
        pastedLink = ""
        isConnecting = true
        Task {
            await client.refreshStatus()
            isConnecting = false
            if client.isConnected {
                client.requestNotificationPermissionAfterPairing()
                if isSheet { dismiss() }
            } else {
                feedbackIsError = true
                feedback = client.lastError ?? "Saved, but the Mac has not answered yet."
            }
        }
    }
}

struct QRScannerSheet: View {
    let onCodeScanned: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var torchOn = false
    @State private var permissionDenied = false
    @State private var invalidHint: String?

    var body: some View {
        NavigationStack {
            ZStack {
                Color.black.ignoresSafeArea()

                if permissionDenied {
                    VStack(spacing: 14) {
                        Image(systemName: "camera.fill")
                            .font(.largeTitle)
                            .foregroundStyle(.secondary)
                        Text("Camera Access Required")
                            .font(.headline)
                            .foregroundStyle(.white)
                        Text("Allow camera access in iPhone Settings to scan the QR code from your Mac.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 28)
                        // Matches the microphone path: explaining the refusal without offering the
                        // one way to undo it leaves the user stuck on this screen.
                        Button("Open Settings") {
                            iOSBridgeClient.shared.openSystemSettings()
                        }
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 8)
                        .background(AGYTheme.accent)
                        .clipShape(Capsule())
                    }
                } else {
                    QRCameraPreviewView(torchOn: $torchOn, onScanned: { code in
                        onCodeScanned(code)
                        dismiss()
                    }, onInvalidQR: { _ in
                        invalidHint = "Not a pairing QR code"
                        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
                            if invalidHint == "Not a pairing QR code" {
                                invalidHint = nil
                            }
                        }
                    }, onPermissionDenied: {
                        permissionDenied = true
                    })
                    .ignoresSafeArea()

                    // Viewfinder reticle overlay
                    VStack(spacing: 16) {
                        Spacer()
                        RoundedRectangle(cornerRadius: 22)
                            .stroke(invalidHint != nil ? Color.orange.opacity(0.95) : Color.white.opacity(0.9), lineWidth: 3)
                            .frame(width: 240, height: 240)
                            .shadow(color: .black.opacity(0.6), radius: 8)
                        if let hint = invalidHint {
                            Text(hint)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.orange)
                                .padding(.horizontal, 16)
                                .padding(.vertical, 8)
                                .background(.ultraThinMaterial)
                                .clipShape(Capsule())
                        }
                        Text("Point camera at the QR code in \(ProductName.notchApp) on Mac")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 8)
                            .background(.ultraThinMaterial)
                            .clipShape(Capsule())
                        Spacer()
                    }
                }
            }
            .navigationTitle("Scan QR")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Cancel") { dismiss() }
                        .foregroundStyle(.white)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        torchOn.toggle()
                    } label: {
                        Image(systemName: torchOn ? "flashlight.on.fill" : "flashlight.off.fill")
                            .foregroundStyle(torchOn ? .yellow : .white)
                    }
                }
            }
        }
    }
}

private struct QRCameraPreviewView: UIViewControllerRepresentable {
    @Binding var torchOn: Bool
    let onScanned: (String) -> Void
    let onInvalidQR: (String) -> Void
    let onPermissionDenied: () -> Void

    func makeUIViewController(context: Context) -> QRScannerViewController {
        let vc = QRScannerViewController()
        vc.onScanned = onScanned
        vc.onInvalidQR = onInvalidQR
        vc.onPermissionDenied = onPermissionDenied
        return vc
    }

    func updateUIViewController(_ uiViewController: QRScannerViewController, context: Context) {
        uiViewController.setTorch(on: torchOn)
    }
}

private final class QRScannerViewController: UIViewController, AVCaptureMetadataOutputObjectsDelegate {
    var onScanned: ((String) -> Void)?
    var onInvalidQR: ((String) -> Void)?
    var onPermissionDenied: (() -> Void)?

    private let captureSession = AVCaptureSession()
    private var previewLayer: AVCaptureVideoPreviewLayer?
    private var rotationCoordinator: AVCaptureDevice.RotationCoordinator?
    private var rotationObservation: NSKeyValueObservation?
    private var hasScanned = false
    private var lastInvalidFeedbackAt: Date = .distantPast

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black

        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            setupCapture()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                DispatchQueue.main.async {
                    if granted {
                        self?.setupCapture()
                    } else {
                        self?.onPermissionDenied?()
                    }
                }
            }
        default:
            onPermissionDenied?()
        }
    }

    private func setupCapture() {
        guard let device = AVCaptureDevice.default(for: .video),
              let input = try? AVCaptureDeviceInput(device: device),
              captureSession.canAddInput(input) else {
            onPermissionDenied?()
            return
        }
        captureSession.addInput(input)

        let metadataOutput = AVCaptureMetadataOutput()
        guard captureSession.canAddOutput(metadataOutput) else { return }
        captureSession.addOutput(metadataOutput)
        metadataOutput.setMetadataObjectsDelegate(self, queue: DispatchQueue.main)
        metadataOutput.metadataObjectTypes = [.qr]

        let preview = AVCaptureVideoPreviewLayer(session: captureSession)
        preview.videoGravity = .resizeAspectFill
        preview.frame = view.bounds
        view.layer.addSublayer(preview)
        self.previewLayer = preview

        // The iPad rotates, and an unrotated preview would show the Mac's screen sideways.
        let coordinator = AVCaptureDevice.RotationCoordinator(device: device, previewLayer: preview)
        rotationCoordinator = coordinator
        rotationObservation = coordinator.observe(
            \.videoRotationAngleForHorizonLevelPreview,
            options: [.initial, .new]
        ) { [weak preview] coordinator, _ in
            let angle = coordinator.videoRotationAngleForHorizonLevelPreview
            DispatchQueue.main.async {
                guard let connection = preview?.connection,
                      connection.isVideoRotationAngleSupported(angle) else { return }
                connection.videoRotationAngle = angle
            }
        }

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            self?.captureSession.startRunning()
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        previewLayer?.frame = view.bounds
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        setTorch(on: false)
        if captureSession.isRunning {
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                self?.captureSession.stopRunning()
            }
        }
    }

    func setTorch(on: Bool) {
        guard let device = AVCaptureDevice.default(for: .video), device.hasTorch else { return }
        try? device.lockForConfiguration()
        device.torchMode = on ? .on : .off
        device.unlockForConfiguration()
    }

    func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput metadataObjects: [AVMetadataObject], from connection: AVCaptureConnection) {
        guard !hasScanned else { return }
        let codes = metadataObjects
            .compactMap { ($0 as? AVMetadataMachineReadableCodeObject)?.stringValue }
            .filter { !$0.isEmpty }
        guard !codes.isEmpty else { return }

        if let validCode = codes.first(where: { iOSBridgeClient.isValidPairingString($0) }) {
            hasScanned = true
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            captureSession.stopRunning()
            onScanned?(validCode)
            return
        }

        // Ignore unrelated QR codes (e.g. Google login QR codes on screen) and keep scanning
        let now = Date()
        if now.timeIntervalSince(lastInvalidFeedbackAt) > 1.5 {
            lastInvalidFeedbackAt = now
            UINotificationFeedbackGenerator().notificationOccurred(.warning)
            onInvalidQR?(codes[0])
        }
    }
}

// MARK: - Chat Message Media Attachments (Photos & Files + Full-Screen Zoom)

private struct AGYMessageAttachmentsView: View {
    let attachments: [WatchMessageMedia]
    let alignTrailing: Bool
    let onTapImage: (WatchMessageMedia, [WatchMessageMedia]) -> Void

    private var images: [WatchMessageMedia] {
        attachments.filter(\.isImage)
    }

    private var otherFiles: [WatchMessageMedia] {
        attachments.filter { !$0.isImage }
    }

    var body: some View {
        let imgList = images
        VStack(alignment: alignTrailing ? .trailing : .leading, spacing: 6) {
            if imgList.count == 1, let img = imgList.first {
                AGYRemoteImageThumbnail(
                    media: img,
                    maxWidth: alignTrailing ? 230 : 280,
                    maxHeight: 240
                )
                .onTapGesture {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    onTapImage(img, imgList)
                }
            } else if imgList.count > 1 {
                if alignTrailing {
                    let cols = [GridItem(.adaptive(minimum: 108, maximum: 140), spacing: 6)]
                    LazyVGrid(columns: cols, alignment: .trailing, spacing: 6) {
                        ForEach(imgList) { img in
                            AGYRemoteImageThumbnail(media: img, maxWidth: 132, maxHeight: 132, squareCrop: true)
                                .onTapGesture {
                                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                    onTapImage(img, imgList)
                                }
                        }
                    }
                    .frame(maxWidth: 276)
                } else {
                    let cols = [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)]
                    LazyVGrid(columns: cols, alignment: .leading, spacing: 8) {
                        ForEach(Array(imgList.enumerated()), id: \.element.id) { idx, img in
                            AGYAssistantGridPhotoCell(media: img, indexNumber: idx + 1)
                                .onTapGesture {
                                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                    onTapImage(img, imgList)
                                }
                        }
                    }
                }
            }

            if !otherFiles.isEmpty {
                ForEach(otherFiles) { file in
                    HStack(spacing: 6) {
                        Image(systemName: "doc.fill")
                            .font(.system(size: 12))
                            .foregroundStyle(AGYTheme.accent)
                        Text(file.name)
                            .font(.system(size: 12.5))
                            .foregroundStyle(AGYTheme.textPrimary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(AGYTheme.surfaceElevated)
                    .overlay(
                        RoundedRectangle(cornerRadius: 10)
                            .stroke(AGYTheme.border, lineWidth: 1)
                    )
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                }
            }
        }
    }
}

private struct AGYAssistantGridPhotoCell: View {
    let media: WatchMessageMedia
    let indexNumber: Int

    @State private var image: UIImage?
    @State private var failed = false
    @State private var retryTick = 0

    var body: some View {
        ZStack(alignment: .topLeading) {
            Color.clear
                .frame(maxWidth: .infinity)
                .frame(height: 146)
                .background(AGYTheme.surfaceElevated)
                .overlay {
                    if let image {
                        Image(uiImage: image)
                            .resizable()
                            .scaledToFill()
                    } else if failed {
                        VStack(spacing: 4) {
                            Image(systemName: "photo")
                                .font(.system(size: 16))
                                .foregroundStyle(AGYTheme.textMuted)
                            Text(media.name)
                                .font(.system(size: 10.5))
                                .foregroundStyle(AGYTheme.textSecondary)
                                .lineLimit(1)
                                .padding(.horizontal, 8)
                        }
                    } else {
                        ProgressView()
                            .controlSize(.small)
                            .tint(AGYTheme.textMuted)
                    }
                }
                .overlay(alignment: .bottomLeading) {
                    if image != nil {
                        LinearGradient(
                            colors: [.clear, Color.black.opacity(0.68)],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                        .frame(height: 36)
                        .frame(maxWidth: .infinity)
                        .overlay(alignment: .bottomLeading) {
                            Text(media.name)
                                .font(.system(size: 10.5, weight: .medium))
                                .foregroundStyle(.white.opacity(0.92))
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .padding(.horizontal, 8)
                                .padding(.bottom, 6)
                        }
                    }
                }
                .clipped()

            Text("#\(indexNumber)")
                .font(.system(size: 11, weight: .bold, design: .rounded))
                .foregroundStyle(.white)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(Color.black.opacity(0.72))
                .clipShape(Capsule())
                .padding(7)
        }
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(AGYTheme.border, lineWidth: 1)
        )
        .contentShape(Rectangle())
        .onReceive(iOSBridgeClient.shared.$mediaReloadToken.removeDuplicates()) { _ in
            if image == nil && failed {
                retryTick &+= 1
            }
        }
        .task(id: "\(media.url)|\(retryTick)") {
            guard image == nil else { return }
            failed = false
            if let loaded = await iOSBridgeClient.shared.fetchMediaImage(relativePath: media.url, maxWidth: 900) {
                image = loaded
            } else {
                failed = true
            }
        }
    }
}

private struct AGYRemoteImageThumbnail: View {
    let media: WatchMessageMedia
    let maxWidth: CGFloat
    let maxHeight: CGFloat
    var squareCrop: Bool = false

    @State private var image: UIImage?
    @State private var failed = false
    @State private var retryTick = 0

    var body: some View {
        Group {
            if let image {
                if squareCrop {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFill()
                        .frame(width: maxWidth, height: maxHeight)
                        .clipped()
                } else {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFit()
                        .frame(maxWidth: maxWidth, maxHeight: maxHeight)
                }
            } else if failed {
                HStack(spacing: 6) {
                    Image(systemName: "photo")
                        .font(.system(size: 13))
                        .foregroundStyle(AGYTheme.textMuted)
                    Text(media.name)
                        .font(.system(size: 11.5))
                        .foregroundStyle(AGYTheme.textSecondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(AGYTheme.surfaceElevated)
            } else {
                ZStack {
                    RoundedRectangle(cornerRadius: 12)
                        .fill(AGYTheme.surfaceElevated)
                    ProgressView()
                        .controlSize(.small)
                        .tint(AGYTheme.textMuted)
                }
                .frame(width: min(maxWidth, 160), height: min(maxHeight, 120))
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .stroke(AGYTheme.border, lineWidth: 1)
        )
        .onReceive(iOSBridgeClient.shared.$mediaReloadToken.removeDuplicates()) { _ in
            if image == nil && failed {
                retryTick &+= 1
            }
        }
        .task(id: "\(media.url)|\(retryTick)") {
            guard image == nil else { return }
            failed = false
            if let loaded = await iOSBridgeClient.shared.fetchMediaImage(relativePath: media.url, maxWidth: 900) {
                image = loaded
            } else {
                failed = true
            }
        }
    }
}

private struct AGYFullScreenImageSheet: View {
    let media: WatchMessageMedia
    let gallery: [WatchMessageMedia]
    @Environment(\.dismiss) private var dismiss

    @State private var currentIndex: Int
    @State private var fullImage: UIImage?
    @State private var failed = false
    @State private var scale: CGFloat = 1.0
    @State private var lastScale: CGFloat = 1.0
    @State private var offset: CGSize = .zero
    @State private var lastOffset: CGSize = .zero

    private func resetZoom() {
        scale = 1.0
        lastScale = 1.0
        offset = .zero
        lastOffset = .zero
    }

    init(media: WatchMessageMedia, gallery: [WatchMessageMedia] = []) {
        self.media = media
        self.gallery = gallery
        let startIdx = gallery.firstIndex(where: { $0.url == media.url }) ?? 0
        _currentIndex = State(initialValue: startIdx)
    }

    private var activeMedia: WatchMessageMedia {
        gallery.indices.contains(currentIndex) ? gallery[currentIndex] : media
    }

    private func switchPhoto(to newIndex: Int) {
        guard gallery.indices.contains(newIndex), newIndex != currentIndex else { return }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        resetZoom()
        fullImage = nil
        failed = false
        currentIndex = newIndex
    }

    var body: some View {
        let current = activeMedia
        ZStack {
            Color.black.ignoresSafeArea()

            if let fullImage {
                Image(uiImage: fullImage)
                    .resizable()
                    .scaledToFit()
                    .scaleEffect(scale)
                    .offset(offset)
                    .gesture(
                        MagnificationGesture()
                            .onChanged { value in
                                scale = min(max(lastScale * value, 1.0), 5.0)
                            }
                            .onEnded { _ in
                                lastScale = scale
                                if scale <= 1.05 {
                                    withAnimation(.easeOut(duration: 0.18)) { resetZoom() }
                                }
                            }
                    )
                    .simultaneousGesture(
                        DragGesture(minimumDistance: 4)
                            .onChanged { value in
                                guard scale > 1.05 else { return }
                                offset = CGSize(
                                    width: lastOffset.width + value.translation.width,
                                    height: lastOffset.height + value.translation.height
                                )
                            }
                            .onEnded { _ in lastOffset = offset }
                    )
                    .simultaneousGesture(
                        DragGesture(minimumDistance: 36)
                            .onEnded { value in
                                guard gallery.count > 1, scale <= 1.05 else { return }
                                if abs(value.translation.width) > abs(value.translation.height) {
                                    if value.translation.width < -40 && currentIndex + 1 < gallery.count {
                                        switchPhoto(to: currentIndex + 1)
                                    } else if value.translation.width > 40 && currentIndex > 0 {
                                        switchPhoto(to: currentIndex - 1)
                                    }
                                }
                            }
                    )
                    .onTapGesture(count: 2) {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            if scale > 1.05 {
                                resetZoom()
                            } else {
                                scale = 2.5
                                lastScale = 2.5
                            }
                        }
                    }
            } else if failed {
                VStack(spacing: 10) {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.system(size: 28))
                        .foregroundStyle(.secondary)
                    Text("Failed to load image")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            } else {
                ProgressView()
                    .tint(.white)
            }

            VStack {
                HStack {
                    Text(gallery.count > 1 ? "#\(currentIndex + 1) / \(gallery.count) · \(current.name)" : current.name)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.white.opacity(0.88))
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(.black.opacity(0.60))
                        .clipShape(Capsule())

                    Spacer()

                    if let fullImage {
                        ShareLink(item: Image(uiImage: fullImage), preview: SharePreview(current.name, image: Image(uiImage: fullImage))) {
                            Image(systemName: "square.and.arrow.up")
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(.white)
                                .frame(width: 34, height: 34)
                                .background(.black.opacity(0.6))
                                .clipShape(Circle())
                        }
                    }

                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 34, height: 34)
                            .background(.black.opacity(0.6))
                            .clipShape(Circle())
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 12)

                Spacer()

                if gallery.count > 1 {
                    HStack(spacing: 8) {
                        Button {
                            switchPhoto(to: currentIndex - 1)
                        } label: {
                            Image(systemName: "chevron.left")
                                .font(.system(size: 13, weight: .bold))
                                .foregroundStyle(currentIndex > 0 ? .white : .white.opacity(0.3))
                                .frame(width: 34, height: 34)
                                .background(.black.opacity(0.65))
                                .clipShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .disabled(currentIndex == 0)

                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 6) {
                                ForEach(Array(gallery.enumerated()), id: \.offset) { idx, _ in
                                    let isCurrent = (idx == currentIndex)
                                    Button {
                                        switchPhoto(to: idx)
                                    } label: {
                                        Text("#\(idx + 1)")
                                            .font(.system(size: 12, weight: .bold, design: .rounded))
                                            .foregroundStyle(isCurrent ? Color.black : .white)
                                            .padding(.horizontal, 10)
                                            .padding(.vertical, 6)
                                            .background(isCurrent ? AGYTheme.accent : Color.black.opacity(0.65))
                                            .clipShape(Capsule())
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }

                        Button {
                            switchPhoto(to: currentIndex + 1)
                        } label: {
                            Image(systemName: "chevron.right")
                                .font(.system(size: 13, weight: .bold))
                                .foregroundStyle(currentIndex + 1 < gallery.count ? .white : .white.opacity(0.3))
                                .frame(width: 34, height: 34)
                                .background(.black.opacity(0.65))
                                .clipShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .disabled(currentIndex + 1 >= gallery.count)
                    }
                    .padding(.horizontal, 16)
                    .padding(.bottom, 18)
                }
            }
        }
        .onReceive(iOSBridgeClient.shared.$mediaReloadToken.removeDuplicates()) { _ in
            if fullImage == nil && failed {
                failed = false
            }
        }
        .task(id: "\(current.url)|\(failed ? "retry" : "init")") {
            guard !failed else { return }
            // Show cached thumbnail immediately if available, then upgrade to full-res
            if let thumb = await iOSBridgeClient.shared.fetchMediaImage(relativePath: current.url, maxWidth: 900) {
                fullImage = thumb
            }
            if let hiRes = await iOSBridgeClient.shared.fetchMediaImage(relativePath: current.url, maxWidth: nil) {
                fullImage = hiRes
            } else if fullImage == nil {
                failed = true
            }
        }
    }
}


// MARK: - Unified Git Diff Parser

private struct AGYParsedDiffLine: Identifiable {
    enum Kind {
        case context
        case addition
        case deletion
        case meta
    }

    let id: Int
    let kind: Kind
    let oldLineNumber: Int?
    let newLineNumber: Int?
    let text: String
}

private struct AGYParsedDiffHunk: Identifiable {
    let id: Int
    let rangeLabel: String
    let contextHeader: String
    let lines: [AGYParsedDiffLine]
}

private struct AGYParsedDiffFile: Identifiable {
    let id: String
    let path: String
    let isStaged: Bool
    let isBinary: Bool
    let isNewFile: Bool
    let isDeletedFile: Bool
    let additions: Int
    let deletions: Int
    let hunks: [AGYParsedDiffHunk]
    let rawPatch: String

    var fileName: String {
        let trimmed = path.hasSuffix("/") ? String(path.dropLast()) : path
        let name = (trimmed as NSString).lastPathComponent
        return path.hasSuffix("/") ? "\(name)/" : name
    }

    var directoryPath: String {
        let trimmed = path.hasSuffix("/") ? String(path.dropLast()) : path
        let dir = (trimmed as NSString).deletingLastPathComponent
        return (dir == "." || dir.isEmpty) ? "" : dir
    }
}

private enum AGYUnifiedDiffParser {
    static func parse(_ rawDiff: String) -> [AGYParsedDiffFile] {
        let trimmed = rawDiff.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        let allLines = rawDiff.components(separatedBy: "\n")
        var files: [AGYParsedDiffFile] = []

        var currentPath: String?
        var currentIsStaged = false
        var seenStagedMarker = false
        var currentIsBinary = false
        var currentIsNew = false
        var currentIsDeleted = false
        var currentRawLines: [String] = []
        var currentHunks: [AGYParsedDiffHunk] = []
        var currentHunkRange = ""
        var currentHunkContext = ""
        var currentHunkLines: [AGYParsedDiffLine] = []
        var inHunk = false
        var oldLine = 0
        var newLine = 0
        var additions = 0
        var deletions = 0
        var lineCounter = 0

        func flushHunk() {
            guard inHunk else { return }
            currentHunks.append(
                AGYParsedDiffHunk(
                    id: currentHunks.count,
                    rangeLabel: currentHunkRange,
                    contextHeader: currentHunkContext,
                    lines: currentHunkLines
                )
            )
            currentHunkRange = ""
            currentHunkContext = ""
            currentHunkLines = []
            inHunk = false
        }

        func flushFile() {
            flushHunk()
            guard let path = currentPath else { return }
            let fileId = "\(files.count):\(path)"
            files.append(
                AGYParsedDiffFile(
                    id: fileId,
                    path: path,
                    isStaged: currentIsStaged,
                    isBinary: currentIsBinary,
                    isNewFile: currentIsNew,
                    isDeletedFile: currentIsDeleted,
                    additions: additions,
                    deletions: deletions,
                    hunks: currentHunks,
                    rawPatch: currentRawLines.joined(separator: "\n")
                )
            )
            currentPath = nil
            currentIsBinary = false
            currentIsNew = false
            currentIsDeleted = false
            currentRawLines = []
            currentHunks = []
            additions = 0
            deletions = 0
        }

        for line in allLines {
            if line == "# Staged" {
                seenStagedMarker = true
                continue
            }

            if line.hasPrefix("diff --git ") {
                flushFile()
                currentPath = extractPath(fromDiffHeader: line)
                currentIsStaged = seenStagedMarker
                currentRawLines = [line]
                continue
            }

            guard currentPath != nil else { continue }
            currentRawLines.append(line)

            if line.hasPrefix("new file mode") {
                currentIsNew = true
                continue
            }
            if line.hasPrefix("deleted file mode") {
                currentIsDeleted = true
                continue
            }
            if line.hasPrefix("Binary files ") {
                currentIsBinary = true
                continue
            }
            if line.hasPrefix("+++ b/") {
                let bPath = String(line.dropFirst(6)).trimmingCharacters(in: CharacterSet(charactersIn: "\""))
                if !bPath.isEmpty { currentPath = bPath }
                continue
            }
            if line.hasPrefix("--- ") || line.hasPrefix("+++ ") || line.hasPrefix("index ") ||
                line.hasPrefix("old mode") || line.hasPrefix("new mode") ||
                line.hasPrefix("similarity index") || line.hasPrefix("rename from") || line.hasPrefix("rename to") {
                continue
            }

            if line.hasPrefix("@@ ") {
                flushHunk()
                inHunk = true
                let parsed = parseHunkHeader(line)
                oldLine = parsed.oldStart
                newLine = parsed.newStart
                currentHunkRange = parsed.rangeLabel
                currentHunkContext = parsed.context
                continue
            }

            if inHunk {
                lineCounter += 1
                if line.hasPrefix("+") {
                    additions += 1
                    currentHunkLines.append(
                        AGYParsedDiffLine(
                            id: lineCounter,
                            kind: .addition,
                            oldLineNumber: nil,
                            newLineNumber: newLine,
                            text: String(line.dropFirst())
                        )
                    )
                    newLine += 1
                } else if line.hasPrefix("-") {
                    deletions += 1
                    currentHunkLines.append(
                        AGYParsedDiffLine(
                            id: lineCounter,
                            kind: .deletion,
                            oldLineNumber: oldLine,
                            newLineNumber: nil,
                            text: String(line.dropFirst())
                        )
                    )
                    oldLine += 1
                } else if line.hasPrefix("\\") {
                    currentHunkLines.append(
                        AGYParsedDiffLine(
                            id: lineCounter,
                            kind: .meta,
                            oldLineNumber: nil,
                            newLineNumber: nil,
                            text: line
                        )
                    )
                } else if line.hasPrefix(" ") {
                    currentHunkLines.append(
                        AGYParsedDiffLine(
                            id: lineCounter,
                            kind: .context,
                            oldLineNumber: oldLine,
                            newLineNumber: newLine,
                            text: String(line.dropFirst())
                        )
                    )
                    oldLine += 1
                    newLine += 1
                } else if !line.isEmpty {
                    currentHunkLines.append(
                        AGYParsedDiffLine(
                            id: lineCounter,
                            kind: .meta,
                            oldLineNumber: nil,
                            newLineNumber: nil,
                            text: line
                        )
                    )
                }
            }
        }

        flushFile()

        // Fallback if diff output did not contain standard `diff --git` headers
        if files.isEmpty && !trimmed.isEmpty {
            let fallbackLines = trimmed.components(separatedBy: "\n").enumerated().map { idx, text in
                AGYParsedDiffLine(id: idx, kind: .context, oldLineNumber: nil, newLineNumber: idx + 1, text: text)
            }
            let hunk = AGYParsedDiffHunk(id: 0, rangeLabel: "diff", contextHeader: "", lines: fallbackLines)
            files.append(
                AGYParsedDiffFile(
                    id: "0:diff",
                    path: "Changes",
                    isStaged: false,
                    isBinary: false,
                    isNewFile: false,
                    isDeletedFile: false,
                    additions: 0,
                    deletions: 0,
                    hunks: [hunk],
                    rawPatch: trimmed
                )
            )
        }

        return files
    }

    private static func extractPath(fromDiffHeader line: String) -> String {
        let rest = String(line.dropFirst("diff --git ".count))
        if let range = rest.range(of: " b/", options: .backwards) {
            return String(rest[range.upperBound...]).trimmingCharacters(in: CharacterSet(charactersIn: "\""))
        }
        return rest
    }

    private static func parseHunkHeader(_ line: String) -> (oldStart: Int, newStart: Int, rangeLabel: String, context: String) {
        // Format: @@ -2268,6 +2268,9 @@ optional context
        let afterFirst = String(line.dropFirst(3))
        guard let closingRange = afterFirst.range(of: " @@") else {
            return (1, 1, line, "")
        }
        let rangePart = String(afterFirst[..<closingRange.lowerBound]).trimmingCharacters(in: .whitespaces)
        let contextPart = String(afterFirst[closingRange.upperBound...]).trimmingCharacters(in: .whitespaces)

        var oldStart = 1
        var newStart = 1
        let tokens = rangePart.split(separator: " ")
        for token in tokens {
            if token.hasPrefix("-") {
                let numStr = token.dropFirst().split(separator: ",").first.map(String.init) ?? "1"
                oldStart = Int(numStr) ?? 1
            } else if token.hasPrefix("+") {
                let numStr = token.dropFirst().split(separator: ",").first.map(String.init) ?? "1"
                newStart = Int(numStr) ?? 1
            }
        }
        return (oldStart, newStart, rangePart, contextPart)
    }
}

// MARK: - Artifacts & Git Diff Viewer Sheet

private struct AGYArtifactsAndDiffSheet: View {
    let chatId: String
    let projectId: String
    let projectName: String
    var initialArtifactName: String? = nil
    var onAddSelectedItemsToChat: (([AGYSelectableListItem]) -> Void)? = nil
    /// Set when this is the iPad column next to the chat and not a sheet.
    var onCloseColumn: (() -> Void)? = nil
    /// The column stays open while the agent works, so it reloads whenever this changes.
    var refreshKey: String = ""

    @ObservedObject var client = iOSBridgeClient.shared
    @Environment(\.dismiss) private var dismiss

    enum SheetTab: String, CaseIterable, Identifiable {
        case artifacts = "Artifacts"
        case diff = "Git Diff"
        var id: String { rawValue }
    }

    @State private var selectedTab: SheetTab = .artifacts
    @State private var userSelectedTab = false

    @Environment(\.chatTextScale) private var textScale
    @State private var artifacts: [ChatArtifactItem] = []
    @State private var selectedArtifactName: String?
    @State private var artifactContent: String = ""
    @State private var showRawArtifact = false
    @State private var copiedArtifact = false
    @State private var isLoadingArtifacts = true
    @State private var isLoadingContent = false
    @State private var isSelectingArtifactList = false
    @State private var selectedArtifactItems: [AGYSelectableListItem] = []
    @State private var copiedSelectedArtifactItems = false

    @State private var gitDiff: ChatGitDiffResponse?
    @State private var parsedDiffFiles: [AGYParsedDiffFile] = []
    @State private var collapsedFileIds: Set<String> = []
    @AppStorage("agyWrapDiffLinesV1") private var wrapDiffLines = true
    @State private var copiedAllDiff = false
    @State private var copiedFileId: String?
    @State private var isLoadingDiff = true
    @State private var isRefreshing = false
    @State private var previewArtifactMedia: WatchMessageMedia?
    @State private var previewArtifactGallery: [WatchMessageMedia] = []

    private var diffFileCount: Int {
        max(gitDiff?.files?.count ?? 0, parsedDiffFiles.count)
    }

    private var totalAdditions: Int {
        parsedDiffFiles.reduce(0) { $0 + $1.additions }
    }

    private var totalDeletions: Int {
        parsedDiffFiles.reduce(0) { $0 + $1.deletions }
    }

    private var selectedArtifact: ChatArtifactItem? {
        artifacts.first { $0.name == selectedArtifactName }
    }

    var body: some View {
        Group {
            if let onCloseColumn {
                VStack(spacing: 0) {
                    columnHeader(onClose: onCloseColumn)
                    filesContent
                }
                .background(AGYTheme.bg.ignoresSafeArea())
                .onChange(of: refreshKey) { _, _ in
                    Task { await loadAll(isRefresh: true) }
                }
            } else {
                NavigationStack {
                    ZStack {
                        AGYTheme.bg.ignoresSafeArea()
                        filesContent
                    }
                    .navigationTitle(projectName.isEmpty ? "Files & Diff" : projectName)
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .topBarLeading) {
                            Button("Close") { dismiss() }
                        }
                        ToolbarItem(placement: .topBarTrailing) {
                            refreshButton
                        }
                    }
                }
            }
        }
        .task {
            await loadAll(isRefresh: false)
        }
        .fullScreenCover(item: $previewArtifactMedia) { media in
            AGYFullScreenImageSheet(media: media, gallery: previewArtifactGallery)
        }
        .preferredColorScheme(.dark)
    }

    private var filesContent: some View {
        VStack(spacing: 0) {
            segmentedTabBar
                .padding(.horizontal, 14)
                .padding(.vertical, 10)

            Rectangle().fill(AGYTheme.divider).frame(height: 1)

            if selectedTab == .artifacts {
                artifactsView
            } else {
                diffView
            }
        }
    }

    private var refreshButton: some View {
        Button {
            Task { await loadAll(isRefresh: true) }
        } label: {
            if isRefreshing {
                ProgressView()
                    .controlSize(.small)
            } else {
                Image(systemName: "arrow.clockwise")
            }
        }
        .disabled(isRefreshing)
        .accessibilityLabel("Refresh files")
    }

    private func columnHeader(onClose: @escaping () -> Void) -> some View {
        HStack(spacing: 6) {
            Text("Files and changes")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(AGYTheme.textPrimary)
                .lineLimit(1)
            Spacer(minLength: 4)
            refreshButton
                .frame(width: 34, height: 34)
                .hoverEffect(.highlight)
            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.system(size: 13, weight: .semibold))
                    .frame(width: 34, height: 34)
            }
            .hoverEffect(.highlight)
            .accessibilityLabel("Close files")
        }
        .foregroundStyle(AGYTheme.textSecondary)
        .padding(.leading, 18)
        .padding(.trailing, 14)
        .padding(.top, 6)
    }

    // MARK: - Segmented Tab Bar

    private var segmentedTabBar: some View {
        HStack(spacing: 4) {
            tabSegment(
                tab: .artifacts,
                icon: "doc.text",
                title: "Artifacts",
                badgeCount: artifacts.count
            )
            tabSegment(
                tab: .diff,
                icon: "arrow.triangle.branch",
                title: "Git Diff",
                badgeCount: diffFileCount
            )
        }
        .padding(3)
        .background(AGYTheme.surface)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(AGYTheme.border, lineWidth: 1)
        )
    }

    private func tabSegment(tab: SheetTab, icon: String, title: String, badgeCount: Int) -> some View {
        let isSelected = selectedTab == tab
        return Button {
            userSelectedTab = true
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) {
                selectedTab = tab
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: icon)
                    .font(.system(size: 12, weight: .semibold))
                Text(title)
                    .font(.system(size: 13, weight: isSelected ? .semibold : .medium))
                if badgeCount > 0 {
                    Text("\(badgeCount)")
                        .font(.system(size: 11, weight: .bold, design: .rounded))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1.5)
                        .background(isSelected ? AGYTheme.accent.opacity(0.22) : Color.white.opacity(0.08))
                        .foregroundStyle(isSelected ? AGYTheme.accent : AGYTheme.textSecondary)
                        .clipShape(Capsule())
                }
            }
            .foregroundStyle(isSelected ? AGYTheme.textPrimary : AGYTheme.textSecondary)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
            .background(isSelected ? AGYTheme.surfaceElevated : Color.clear)
            .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    // MARK: - Artifacts View

    @ViewBuilder
    private var artifactsView: some View {
        if isLoadingArtifacts {
            VStack(spacing: 10) {
                ProgressView()
                Text("Loading artifacts...")
                    .font(.caption)
                    .foregroundStyle(AGYTheme.textSecondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if artifacts.isEmpty {
            VStack(spacing: 14) {
                ZStack {
                    Circle()
                        .fill(AGYTheme.surfaceElevated)
                        .frame(width: 60, height: 60)
                        .overlay(Circle().stroke(AGYTheme.border, lineWidth: 1))
                    Image(systemName: "doc.text")
                        .font(.system(size: 24, weight: .medium))
                        .foregroundStyle(AGYTheme.textSecondary)
                }

                VStack(spacing: 5) {
                    Text("No artifacts yet")
                        .font(.headline)
                        .foregroundStyle(AGYTheme.textPrimary)
                    Text("Plans, reports, and files created during this chat will appear here.")
                        .font(.subheadline)
                        .foregroundStyle(AGYTheme.textSecondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 36)
                }

                if diffFileCount > 0 {
                    Button {
                        userSelectedTab = true
                        withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) {
                            selectedTab = .diff
                        }
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "arrow.triangle.branch")
                                .font(.system(size: 12, weight: .semibold))
                            Text("View Git Diff (\(diffFileCount))")
                                .font(.system(size: 13, weight: .semibold))
                            Image(systemName: "arrow.right")
                                .font(.system(size: 11, weight: .semibold))
                        }
                        .foregroundStyle(AGYTheme.accent)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 9)
                        .background(AGYTheme.accent.opacity(0.14))
                        .clipShape(Capsule())
                        .overlay(Capsule().stroke(AGYTheme.accent.opacity(0.3), lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                    .padding(.top, 4)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            VStack(spacing: 0) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(artifacts) { item in
                            let active = selectedArtifactName == item.name
                            Button {
                                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                selectedArtifactName = item.name
                                showRawArtifact = false
                                Task { await loadArtifact(name: item.name) }
                            } label: {
                                HStack(spacing: 6) {
                                    Image(systemName: artifactIcon(for: item.name))
                                        .font(.system(size: 11, weight: .semibold))
                                    Text(item.name)
                                        .font(.system(size: 12, weight: active ? .semibold : .medium))
                                }
                                .foregroundStyle(active ? Color.black : AGYTheme.textPrimary)
                                .padding(.horizontal, 11)
                                .padding(.vertical, 7)
                                .background(active ? AGYTheme.accent : AGYTheme.surfaceElevated)
                                .clipShape(Capsule())
                                .overlay(
                                    Capsule().stroke(active ? Color.clear : AGYTheme.border, lineWidth: 1)
                                )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                }

                if let item = selectedArtifact {
                    artifactMetaBar(item: item)
                }

                Rectangle().fill(AGYTheme.divider).frame(height: 1)

                if isLoadingContent {
                    VStack(spacing: 10) {
                        ProgressView()
                        Text("Loading file...")
                            .font(.caption)
                            .foregroundStyle(AGYTheme.textSecondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    let isMarkdown = (selectedArtifactName?.lowercased().hasSuffix(".md") ?? false)
                    let artifactMsgId = "artifact:\(selectedArtifactName ?? "doc")"
                    let selectableItems = (isMarkdown && !showRawArtifact && !artifactContent.isEmpty)
                        ? AGYMarkdownListCache.shared.items(for: artifactContent, messageId: artifactMsgId)
                        : []
                    let orderMap = Dictionary(
                        uniqueKeysWithValues: selectedArtifactItems.enumerated().map { ($0.element.key, $0.offset + 1) }
                    )
                    ScrollView {
                        if isMarkdown && !showRawArtifact {
                            AGYMarkdownView(
                                markdown: artifactContent,
                                messageId: artifactMsgId,
                                chatId: chatId,
                                isSelecting: isSelectingArtifactList,
                                selectionOrderByKey: orderMap,
                                hasSelectableList: !selectableItems.isEmpty,
                                onToggleItem: { item in
                                    toggleArtifactItem(item)
                                },
                                onSetItemSelected: { item, selected in
                                    setArtifactItem(item, selected: selected)
                                },
                                onActivateSelectionWithBlock: { blockId in
                                    UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                                    withAnimation(.easeOut(duration: 0.16)) {
                                        isSelectingArtifactList = true
                                        if let bId = blockId,
                                           let hit = selectableItems.first(where: { $0.blockId == bId }) {
                                            setArtifactItem(hit, selected: true)
                                        }
                                    }
                                },
                                onTapImage: { media, gallery in
                                    previewArtifactGallery = gallery
                                    previewArtifactMedia = media
                                },
                                onOpenFileLink: { url in
                                    let name = url.lastPathComponent
                                    if AGYMediaHelper.isImagePath(url.path),
                                       let media = AGYMediaHelper.makeWatchMedia(src: url.path, alt: name, chatId: chatId) {
                                        previewArtifactGallery = [media]
                                        previewArtifactMedia = media
                                        return
                                    }
                                    if let matched = artifacts.first(where: { $0.name == name })
                                        ?? artifacts.first(where: { $0.name.lowercased() == name.lowercased() }) {
                                        selectedArtifactName = matched.name
                                        showRawArtifact = false
                                        Task { await loadArtifact(name: matched.name) }
                                    }
                                },
                                textScale: textScale
                            )
                            .textSelection(.enabled)
                            .padding(14)
                        } else {
                            Text(artifactContent)
                                .font(.system(size: 12, design: .monospaced))
                                .foregroundStyle(AGYTheme.textPrimary)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(14)
                        }
                    }

                    if !selectedArtifactItems.isEmpty {
                        artifactSelectionActionBar
                    }
                }
            }
        }
    }

    private func toggleArtifactItem(_ item: AGYSelectableListItem) {
        if let idx = selectedArtifactItems.firstIndex(where: { $0.key == item.key }) {
            selectedArtifactItems.remove(at: idx)
        } else {
            selectedArtifactItems.append(item)
        }
    }

    private func setArtifactItem(_ item: AGYSelectableListItem, selected: Bool) {
        if selected {
            if !selectedArtifactItems.contains(where: { $0.key == item.key }) {
                selectedArtifactItems.append(item)
            }
        } else {
            selectedArtifactItems.removeAll { $0.key == item.key }
        }
    }

    private var artifactSelectionActionBar: some View {
        VStack(spacing: 0) {
            Rectangle().fill(AGYTheme.divider).frame(height: 1)
            HStack(spacing: 8) {
                Button {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    selectedArtifactItems.removeAll()
                    isSelectingArtifactList = false
                } label: {
                    Text("Clear")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(AGYTheme.textSecondary)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 8)
                        .background(AGYTheme.surfaceElevated)
                        .clipShape(Capsule())
                        .overlay(Capsule().stroke(AGYTheme.border, lineWidth: 1))
                }
                .buttonStyle(.plain)

                Button {
                    let formatted = selectedArtifactItems.map { "- \($0.rawMarkdown)" }.joined(separator: "\n")
                    UIPasteboard.general.string = formatted
                    UINotificationFeedbackGenerator().notificationOccurred(.success)
                    copiedSelectedArtifactItems = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) {
                        copiedSelectedArtifactItems = false
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: copiedSelectedArtifactItems ? "checkmark" : "doc.on.doc")
                            .font(.system(size: 11, weight: .semibold))
                        Text(copiedSelectedArtifactItems ? "Copied" : "Copy (\(selectedArtifactItems.count))")
                            .font(.system(size: 12, weight: .semibold))
                    }
                    .foregroundStyle(copiedSelectedArtifactItems ? Color.green : AGYTheme.textPrimary)
                    .padding(.horizontal, 11)
                    .padding(.vertical, 8)
                    .background(AGYTheme.surfaceElevated)
                    .clipShape(Capsule())
                    .overlay(Capsule().stroke(AGYTheme.border, lineWidth: 1))
                }
                .buttonStyle(.plain)

                Spacer(minLength: 4)

                if let onAdd = onAddSelectedItemsToChat {
                    Button {
                        UINotificationFeedbackGenerator().notificationOccurred(.success)
                        onAdd(selectedArtifactItems)
                        if onCloseColumn == nil {
                            dismiss()
                        } else {
                            selectedArtifactItems = []
                            isSelectingArtifactList = false
                        }
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "plus.bubble.fill")
                                .font(.system(size: 11.5, weight: .semibold))
                            Text("Add to Chat (\(selectedArtifactItems.count))")
                                .font(.system(size: 12.5, weight: .bold))
                        }
                        .foregroundStyle(Color.white)
                        .padding(.horizontal, 13)
                        .padding(.vertical, 8)
                        .background(AGYTheme.accent)
                        .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(AGYTheme.surface)
        }
    }

    private func artifactMetaBar(item: ChatArtifactItem) -> some View {
        let isMarkdown = item.name.lowercased().hasSuffix(".md")
        let relTime = formatRelativeTime(item.modifiedAt)
        let artifactMsgId = "artifact:\(item.name)"
        let selectableCount = (isMarkdown && !showRawArtifact && !artifactContent.isEmpty)
            ? AGYMarkdownListCache.shared.items(for: artifactContent, messageId: artifactMsgId).count
            : 0
        let age = relTime.isEmpty ? "" : (relTime == "now" ? "Updated now" : "\(relTime) ago")
        return HStack(spacing: 8) {
            // Next to a chat there may be no room for both, and the buttons must not break into lines.
            ViewThatFits(in: .horizontal) {
                Text(age.isEmpty ? formatByteSize(item.size) : "\(formatByteSize(item.size)) • \(age)")
                Text(age)
                Color.clear.frame(width: 0, height: 1)
            }
            .lineLimit(1)
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(AGYTheme.textSecondary)

            Spacer(minLength: 0)

            HStack(spacing: 8) {
                if isMarkdown && !showRawArtifact && selectableCount > 0 {
                    Button {
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        withAnimation(.easeOut(duration: 0.16)) {
                            isSelectingArtifactList.toggle()
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: isSelectingArtifactList ? "checkmark.circle.fill" : "checklist")
                                .font(.system(size: 10, weight: .semibold))
                            Text(isSelectingArtifactList ? "Done" : "Select (\(selectableCount))")
                                .font(.system(size: 11, weight: .semibold))
                        }
                        .foregroundStyle(isSelectingArtifactList ? AGYTheme.accent : AGYTheme.textPrimary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(isSelectingArtifactList ? AGYTheme.accent.opacity(0.16) : AGYTheme.surfaceElevated)
                        .clipShape(Capsule())
                        .overlay(
                            Capsule().stroke(isSelectingArtifactList ? AGYTheme.accent.opacity(0.45) : AGYTheme.border, lineWidth: 1)
                        )
                    }
                    .buttonStyle(.plain)
                }

                if isMarkdown {
                    Button {
                        showRawArtifact.toggle()
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: showRawArtifact ? "doc.richtext" : "chevron.left.forwardslash.chevron.right")
                                .font(.system(size: 10, weight: .semibold))
                            Text(showRawArtifact ? "Preview" : "Raw")
                                .font(.system(size: 11, weight: .semibold))
                        }
                        .foregroundStyle(AGYTheme.textPrimary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(AGYTheme.surfaceElevated)
                        .clipShape(Capsule())
                        .overlay(Capsule().stroke(AGYTheme.border, lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                }

                Button {
                    UIPasteboard.general.string = artifactContent
                    UINotificationFeedbackGenerator().notificationOccurred(.success)
                    copiedArtifact = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                        copiedArtifact = false
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: copiedArtifact ? "checkmark" : "doc.on.doc")
                            .font(.system(size: 10, weight: .semibold))
                        Text(copiedArtifact ? "Copied" : "Copy")
                            .font(.system(size: 11, weight: .semibold))
                    }
                    .foregroundStyle(copiedArtifact ? Color.green : AGYTheme.textPrimary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(AGYTheme.surfaceElevated)
                    .clipShape(Capsule())
                    .overlay(Capsule().stroke(AGYTheme.border, lineWidth: 1))
                }
                .buttonStyle(.plain)
                .disabled(artifactContent.isEmpty)

                if !artifactContent.isEmpty {
                    ShareLink(item: artifactContent, subject: Text(item.name)) {
                        Image(systemName: "square.and.arrow.up")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(AGYTheme.textPrimary)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 4)
                            .background(AGYTheme.surfaceElevated)
                            .clipShape(Capsule())
                            .overlay(Capsule().stroke(AGYTheme.border, lineWidth: 1))
                    }
                }
            }
            .fixedSize()
        }
        .padding(.horizontal, 14)
        .padding(.bottom, 8)
    }

    // MARK: - Git Diff View

    @ViewBuilder
    private var diffView: some View {
        if isLoadingDiff {
            VStack(spacing: 10) {
                ProgressView()
                Text("Loading git diff...")
                    .font(.caption)
                    .foregroundStyle(AGYTheme.textSecondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let diff = gitDiff, diff.ok {
            let statusFiles = diff.files ?? []
            let hasAnyChanges = !statusFiles.isEmpty || !parsedDiffFiles.isEmpty

            if !hasAnyChanges {
                VStack(spacing: 14) {
                    if let branch = diff.branch, !branch.isEmpty {
                        HStack(spacing: 6) {
                            Image(systemName: "arrow.triangle.branch")
                                .font(.caption)
                                .foregroundStyle(AGYTheme.accent)
                            Text(branch)
                                .font(.caption.monospaced().weight(.semibold))
                                .foregroundStyle(AGYTheme.textPrimary)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(AGYTheme.surface)
                        .clipShape(Capsule())
                        .overlay(Capsule().stroke(AGYTheme.border, lineWidth: 1))
                    }

                    ZStack {
                        Circle()
                            .fill(Color.green.opacity(0.12))
                            .frame(width: 60, height: 60)
                        Image(systemName: "checkmark.seal.fill")
                            .font(.system(size: 26))
                            .foregroundStyle(Color.green)
                    }

                    VStack(spacing: 4) {
                        Text("Working tree clean")
                            .font(.headline)
                            .foregroundStyle(AGYTheme.textPrimary)
                        Text("No uncommitted changes in this repository.")
                            .font(.subheadline)
                            .foregroundStyle(AGYTheme.textSecondary)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 12) {
                            diffSummaryHeader(diff: diff, fileCount: statusFiles.count)

                            if !statusFiles.isEmpty {
                                changedFilesCard(statusFiles: statusFiles, proxy: proxy)
                            }

                            if parsedDiffFiles.isEmpty {
                                HStack(spacing: 8) {
                                    Image(systemName: "info.circle")
                                        .font(.system(size: 13))
                                        .foregroundStyle(AGYTheme.textSecondary)
                                    Text("Only untracked files are present. Stage or track files to inspect line diffs.")
                                        .font(.caption)
                                        .foregroundStyle(AGYTheme.textSecondary)
                                }
                                .padding(12)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(AGYTheme.surface)
                                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                                        .stroke(AGYTheme.border, lineWidth: 1)
                                )
                            } else {
                                ForEach(parsedDiffFiles) { file in
                                    diffFileCard(file)
                                        .id(file.id)
                                }
                            }
                        }
                        .padding(14)
                    }
                }
            }
        } else {
            VStack(spacing: 14) {
                ZStack {
                    Circle()
                        .fill(AGYTheme.surfaceElevated)
                        .frame(width: 58, height: 58)
                        .overlay(Circle().stroke(AGYTheme.border, lineWidth: 1))
                    Image(systemName: "arrow.triangle.branch")
                        .font(.system(size: 24))
                        .foregroundStyle(AGYTheme.textSecondary)
                }
                Text(gitDiff?.error ?? "Git diff unavailable")
                    .font(.subheadline)
                    .foregroundStyle(AGYTheme.textSecondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 28)

                Button {
                    Task { await loadAll(isRefresh: true) }
                } label: {
                    Text("Retry")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(AGYTheme.accent)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 8)
                        .background(AGYTheme.accent.opacity(0.14))
                        .clipShape(Capsule())
                }
                .buttonStyle(.plain)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func diffSummaryHeader(diff: ChatGitDiffResponse, fileCount: Int) -> some View {
        let allCollapsed = !parsedDiffFiles.isEmpty && collapsedFileIds.count == parsedDiffFiles.count
        return VStack(spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "arrow.triangle.branch")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(AGYTheme.accent)
                Text(diff.branch ?? "HEAD")
                    .font(.system(size: 13, weight: .semibold, design: .monospaced))
                    .foregroundStyle(AGYTheme.textPrimary)
                    .lineLimit(1)

                Spacer()

                if totalAdditions > 0 || totalDeletions > 0 {
                    HStack(spacing: 4) {
                        if totalAdditions > 0 {
                            Text("+\(totalAdditions)")
                                .font(.system(size: 11, weight: .bold, design: .monospaced))
                                .foregroundStyle(Color(red: 0.42, green: 0.90, blue: 0.56))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.green.opacity(0.14))
                                .clipShape(Capsule())
                        }
                        if totalDeletions > 0 {
                            Text("-\(totalDeletions)")
                                .font(.system(size: 11, weight: .bold, design: .monospaced))
                                .foregroundStyle(Color(red: 1.0, green: 0.48, blue: 0.48))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.red.opacity(0.14))
                                .clipShape(Capsule())
                        }
                    }
                }

                Text("\(fileCount) \(fileCount == 1 ? "file" : "files")")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(AGYTheme.textSecondary)
            }

            if !parsedDiffFiles.isEmpty {
                Rectangle().fill(AGYTheme.divider).frame(height: 1)

                HStack(spacing: 8) {
                    Button {
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        withAnimation(.easeInOut(duration: 0.18)) {
                            wrapDiffLines.toggle()
                        }
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: wrapDiffLines ? "text.alignleft" : "arrow.left.and.right")
                                .font(.system(size: 11, weight: .semibold))
                            Text(wrapDiffLines ? "Wrap: On" : "Horizontal Scroll")
                                .font(.system(size: 11, weight: .semibold))
                        }
                        .foregroundStyle(wrapDiffLines ? AGYTheme.accent : AGYTheme.textSecondary)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 5)
                        .background(wrapDiffLines ? AGYTheme.accent.opacity(0.14) : AGYTheme.surfaceElevated)
                        .clipShape(Capsule())
                        .overlay(
                            Capsule().stroke(wrapDiffLines ? AGYTheme.accent.opacity(0.35) : AGYTheme.border, lineWidth: 1)
                        )
                    }
                    .buttonStyle(.plain)

                    if parsedDiffFiles.count > 1 {
                        Button {
                            withAnimation(.easeInOut(duration: 0.2)) {
                                if allCollapsed {
                                    collapsedFileIds.removeAll()
                                } else {
                                    collapsedFileIds = Set(parsedDiffFiles.map(\.id))
                                }
                            }
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: allCollapsed ? "chevron.down.circle" : "chevron.up.circle")
                                    .font(.system(size: 11))
                                Text(allCollapsed ? "Expand All" : "Collapse All")
                                    .font(.system(size: 11, weight: .medium))
                            }
                            .foregroundStyle(AGYTheme.textSecondary)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 5)
                            .background(AGYTheme.surfaceElevated)
                            .clipShape(Capsule())
                            .overlay(Capsule().stroke(AGYTheme.border, lineWidth: 1))
                        }
                        .buttonStyle(.plain)
                    }

                    Spacer()

                    Button {
                        UIPasteboard.general.string = diff.diff ?? ""
                        UINotificationFeedbackGenerator().notificationOccurred(.success)
                        copiedAllDiff = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                            copiedAllDiff = false
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: copiedAllDiff ? "checkmark" : "doc.on.doc")
                                .font(.system(size: 10, weight: .semibold))
                            Text(copiedAllDiff ? "Copied" : "Copy")
                                .font(.system(size: 11, weight: .semibold))
                        }
                        .foregroundStyle(copiedAllDiff ? Color.green : AGYTheme.textPrimary)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 5)
                        .background(AGYTheme.surfaceElevated)
                        .clipShape(Capsule())
                        .overlay(Capsule().stroke(AGYTheme.border, lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(12)
        .background(AGYTheme.surface)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(AGYTheme.border, lineWidth: 1)
        )
    }

    private func changedFilesCard(statusFiles: [GitDiffFileItem], proxy: ScrollViewProxy) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Changed Files")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(AGYTheme.textSecondary)
                Spacer()
                Text("Tap to jump")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(AGYTheme.textMuted)
            }
            .padding(.horizontal, 12)
            .padding(.top, 10)
            .padding(.bottom, 8)

            Rectangle().fill(AGYTheme.divider).frame(height: 1)

            ForEach(Array(statusFiles.enumerated()), id: \.element.id) { index, file in
                let matchedDiff = parsedDiffFiles.first { $0.path == file.path || $0.path.hasSuffix("/\(file.path)") || file.path.hasSuffix("/\($0.path)") }
                let parts = splitPath(file.path)
                let isUntracked = file.status.contains("?")

                Button {
                    guard let target = matchedDiff else { return }
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    collapsedFileIds.remove(target.id)
                    withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) {
                        proxy.scrollTo(target.id, anchor: .top)
                    }
                } label: {
                    HStack(spacing: 10) {
                        statusBadge(file.status)

                        VStack(alignment: .leading, spacing: 2) {
                            Text(parts.name)
                                .font(.system(size: 12.5, weight: .semibold, design: .monospaced))
                                .foregroundStyle(AGYTheme.textPrimary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            if !parts.dir.isEmpty {
                                Text(parts.dir)
                                    .font(.system(size: 10.5, design: .monospaced))
                                    .foregroundStyle(AGYTheme.textMuted)
                                    .lineLimit(1)
                                    .truncationMode(.head)
                            }
                        }

                        Spacer(minLength: 6)

                        if let matched = matchedDiff {
                            HStack(spacing: 4) {
                                if matched.additions > 0 {
                                    Text("+\(matched.additions)")
                                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                        .foregroundStyle(Color(red: 0.42, green: 0.90, blue: 0.56))
                                }
                                if matched.deletions > 0 {
                                    Text("-\(matched.deletions)")
                                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                        .foregroundStyle(Color(red: 1.0, green: 0.48, blue: 0.48))
                                }
                                Image(systemName: "arrow.down.to.line")
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(AGYTheme.textMuted)
                                    .padding(.leading, 2)
                            }
                        } else if isUntracked {
                            Text("Untracked")
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(AGYTheme.textMuted)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.white.opacity(0.05))
                                .clipShape(Capsule())
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 9)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(matchedDiff == nil)

                if index < statusFiles.count - 1 {
                    Rectangle()
                        .fill(AGYTheme.divider)
                        .frame(height: 1)
                        .padding(.leading, 44)
                }
            }
        }
        .background(AGYTheme.surface)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(AGYTheme.border, lineWidth: 1)
        )
    }

    private func diffFileCard(_ file: AGYParsedDiffFile) -> some View {
        let isCollapsed = collapsedFileIds.contains(file.id)
        let isCopied = copiedFileId == file.id

        return VStack(alignment: .leading, spacing: 0) {
            // File header
            HStack(spacing: 8) {
                Button {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    withAnimation(.easeInOut(duration: 0.18)) {
                        if isCollapsed {
                            collapsedFileIds.remove(file.id)
                        } else {
                            collapsedFileIds.insert(file.id)
                        }
                    }
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: isCollapsed ? "chevron.right" : "chevron.down")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(AGYTheme.textSecondary)
                            .frame(width: 12)

                        VStack(alignment: .leading, spacing: 1.5) {
                            HStack(spacing: 6) {
                                Text(file.fileName)
                                    .font(.system(size: 12.5, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(AGYTheme.textPrimary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)

                                if file.isStaged {
                                    Text("Staged")
                                        .font(.system(size: 9.5, weight: .bold))
                                        .foregroundStyle(Color.green)
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 1)
                                        .background(Color.green.opacity(0.14))
                                        .clipShape(Capsule())
                                }
                                if file.isNewFile {
                                    Text("New")
                                        .font(.system(size: 9.5, weight: .bold))
                                        .foregroundStyle(Color.green)
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 1)
                                        .background(Color.green.opacity(0.14))
                                        .clipShape(Capsule())
                                } else if file.isDeletedFile {
                                    Text("Deleted")
                                        .font(.system(size: 9.5, weight: .bold))
                                        .foregroundStyle(Color.red)
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 1)
                                        .background(Color.red.opacity(0.14))
                                        .clipShape(Capsule())
                                }
                            }

                            if !file.directoryPath.isEmpty {
                                Text(file.directoryPath)
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundStyle(AGYTheme.textMuted)
                                    .lineLimit(1)
                                    .truncationMode(.head)
                            }
                        }

                        Spacer(minLength: 4)

                        HStack(spacing: 4) {
                            if file.additions > 0 {
                                Text("+\(file.additions)")
                                    .font(.system(size: 11, weight: .bold, design: .monospaced))
                                    .foregroundStyle(Color(red: 0.42, green: 0.90, blue: 0.56))
                            }
                            if file.deletions > 0 {
                                Text("-\(file.deletions)")
                                    .font(.system(size: 11, weight: .bold, design: .monospaced))
                                    .foregroundStyle(Color(red: 1.0, green: 0.48, blue: 0.48))
                            }
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                Button {
                    UIPasteboard.general.string = file.rawPatch
                    UINotificationFeedbackGenerator().notificationOccurred(.success)
                    copiedFileId = file.id
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                        if copiedFileId == file.id { copiedFileId = nil }
                    }
                } label: {
                    Image(systemName: isCopied ? "checkmark" : "doc.on.doc")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(isCopied ? Color.green : AGYTheme.textSecondary)
                        .frame(width: 28, height: 28)
                        .background(AGYTheme.surfaceElevated)
                        .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(AGYTheme.surfaceElevated.opacity(0.65))

            if !isCollapsed {
                Rectangle().fill(AGYTheme.divider).frame(height: 1)

                if file.isBinary {
                    Text("Binary file changed")
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundStyle(AGYTheme.textSecondary)
                        .padding(12)
                } else {
                    ForEach(file.hunks) { hunk in
                        diffHunkSection(hunk)
                    }
                }
            }
        }
        .background(AGYTheme.surface)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(AGYTheme.border, lineWidth: 1)
        )
    }

    private func diffHunkSection(_ hunk: AGYParsedDiffHunk) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            // Hunk header
            HStack(spacing: 6) {
                Text(hunk.rangeLabel)
                    .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(AGYTheme.accent)
                if !hunk.contextHeader.isEmpty {
                    Text(hunk.contextHeader)
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(AGYTheme.textSecondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(AGYTheme.accent.opacity(0.09))

            if wrapDiffLines {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(hunk.lines) { line in
                        diffCodeRow(line, wrapped: true)
                    }
                }
                .padding(.vertical, 4)
            } else {
                ScrollView(.horizontal, showsIndicators: true) {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(hunk.lines) { line in
                            diffCodeRow(line, wrapped: false)
                        }
                    }
                    .padding(.vertical, 4)
                }
            }
        }
    }

    private func diffCodeRow(_ line: AGYParsedDiffLine, wrapped: Bool) -> some View {
        let lineNumText: String = {
            if let n = line.newLineNumber { return "\(n)" }
            if let o = line.oldLineNumber { return "\(o)" }
            return ""
        }()

        let sign: String = {
            switch line.kind {
            case .addition: return "+"
            case .deletion: return "-"
            case .context: return " "
            case .meta: return " "
            }
        }()

        let accentBarColor: Color = {
            switch line.kind {
            case .addition: return Color(red: 0.35, green: 0.85, blue: 0.50)
            case .deletion: return Color(red: 0.95, green: 0.40, blue: 0.40)
            default: return .clear
            }
        }()

        let rowBg: Color = {
            switch line.kind {
            case .addition: return Color.green.opacity(0.13)
            case .deletion: return Color.red.opacity(0.13)
            default: return .clear
            }
        }()

        let textColor: Color = {
            switch line.kind {
            case .addition: return Color(red: 0.76, green: 0.98, blue: 0.82)
            case .deletion: return Color(red: 1.0, green: 0.76, blue: 0.76)
            case .meta: return AGYTheme.textMuted
            case .context: return AGYTheme.textPrimary.opacity(0.86)
            }
        }()

        let signColor: Color = {
            switch line.kind {
            case .addition: return Color(red: 0.42, green: 0.92, blue: 0.56)
            case .deletion: return Color(red: 1.0, green: 0.48, blue: 0.48)
            default: return AGYTheme.textMuted
            }
        }()

        return HStack(alignment: .top, spacing: 0) {
            Rectangle()
                .fill(accentBarColor)
                .frame(width: 2.5)

            Text(lineNumText)
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(AGYTheme.textMuted.opacity(0.85))
                .frame(width: 36, alignment: .trailing)
                .padding(.trailing, 6)
                .padding(.vertical, 2)

            Text(sign)
                .font(.system(size: 11, weight: .bold, design: .monospaced))
                .foregroundStyle(signColor)
                .frame(width: 12, alignment: .center)
                .padding(.vertical, 2)

            if wrapped {
                Text(line.text.isEmpty ? " " : line.text)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(textColor)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.trailing, 10)
                    .padding(.vertical, 2)
            } else {
                Text(line.text.isEmpty ? " " : line.text)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(textColor)
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(.trailing, 16)
                    .padding(.vertical, 2)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(rowBg)
    }

    // MARK: - Helpers

    private func statusBadge(_ status: String) -> some View {
        let color: Color = {
            if status.contains("?") { return Color(red: 0.38, green: 0.78, blue: 0.88) }
            if status.contains("A") { return Color(red: 0.42, green: 0.90, blue: 0.56) }
            if status.contains("D") { return Color(red: 1.0, green: 0.48, blue: 0.48) }
            if status.contains("R") { return AGYTheme.accent }
            return Color.orange
        }()
        return Text(status)
            .font(.system(size: 10, weight: .bold, design: .monospaced))
            .foregroundStyle(color)
            .frame(width: 24, height: 20)
            .background(color.opacity(0.14))
            .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
    }

    private func splitPath(_ path: String) -> (name: String, dir: String) {
        let trimmed = path.hasSuffix("/") ? String(path.dropLast()) : path
        let name = (trimmed as NSString).lastPathComponent
        let dir = (trimmed as NSString).deletingLastPathComponent
        let finalName = path.hasSuffix("/") ? "\(name)/" : name
        let finalDir = (dir == "." || dir.isEmpty) ? "" : dir
        return (finalName, finalDir)
    }

    private func artifactIcon(for name: String) -> String {
        let lower = name.lowercased()
        if lower.hasSuffix(".md") { return "doc.richtext" }
        if lower.hasSuffix(".json") { return "curlybraces" }
        return "doc.plaintext"
    }

    private func formatByteSize(_ bytes: Int) -> String {
        if bytes < 1024 { return "\(bytes) B" }
        let kb = Double(bytes) / 1024.0
        if kb < 1024 { return String(format: "%.1f KB", kb) }
        return String(format: "%.1f MB", kb / 1024.0)
    }

    private func loadAll(isRefresh: Bool) async {
        if isRefresh {
            isRefreshing = true
        } else {
            isLoadingArtifacts = true
            isLoadingDiff = true
        }
        async let artsTask = client.fetchArtifacts(chatId: chatId)
        async let diffTask = client.fetchGitDiff(chatId: chatId, projectId: projectId)
        let (arts, diff) = await (artsTask, diffTask)

        self.artifacts = arts
        self.isLoadingArtifacts = false
        self.gitDiff = diff
        self.parsedDiffFiles = AGYUnifiedDiffParser.parse(diff?.diff ?? "")
        self.isLoadingDiff = false
        self.isRefreshing = false

        // Smart default: if user hasn't picked a tab and there are no artifacts but there are git changes, open Git Diff automatically
        if !userSelectedTab && arts.isEmpty && ((diff?.files?.isEmpty == false) || !self.parsedDiffFiles.isEmpty) {
            selectedTab = .diff
        }

        if selectedArtifactName == nil, let requested = initialArtifactName, !requested.isEmpty,
           let matched = arts.first(where: { $0.name == requested })
                ?? arts.first(where: { $0.name.lowercased() == requested.lowercased() }) {
            selectedTab = .artifacts
            self.selectedArtifactName = matched.name
            await loadArtifact(name: matched.name)
        } else if let current = selectedArtifactName, arts.contains(where: { $0.name == current }) {
            await loadArtifact(name: current)
        } else if let first = arts.first {
            self.selectedArtifactName = first.name
            await loadArtifact(name: first.name)
        }
    }

    private func loadArtifact(name: String) async {
        isLoadingContent = true
        let text = await client.fetchArtifactContent(chatId: chatId, name: name)
        self.artifactContent = text ?? "Failed to load file."
        self.isLoadingContent = false
    }
}

// MARK: - Interactive Right-Edge Chat Scrollbar

/// Tail element of the chat list, used as the jump-to-bottom scroll target.
private let AGYChatBottomAnchorID = "chat-bottom-anchor"

private final class AGYChatScrollController: ObservableObject {
    weak var scrollView: UIScrollView?
    @Published var progress: CGFloat = 1.0
    @Published var thumbFraction: CGFloat = 1.0
    @Published var isScrollable: Bool = false
    @Published var isActivelyScrolling: Bool = false
    @Published var isDraggingThumb: Bool = false
    /// Points still left below the viewport. Drives the jump-to-bottom button.
    @Published var distanceFromBottom: CGFloat = 0

    private(set) var hasUserInteracted: Bool = false

    func noteUserInteraction() {
        hasUserInteracted = true
    }

    private struct ViewportLockState {
        let oldViewportTop: CGFloat
        let anchorMessageId: String?
        let offsetFromAnchorTop: CGFloat
        let fractionIntoAnchor: CGFloat
        let willAnchorResize: Bool
        let expiresAt: CFTimeInterval
    }

    private var observations: [NSKeyValueObservation] = []
    private var lastRawOffset: CGFloat = 0
    private var hideScrollHighlightTask: DispatchWorkItem?
    private let messageProbes = NSHashTable<AGYMessageAnchorProbe.ProbeView>.weakObjects()
    private var viewportLock: ViewportLockState?
    private var isApplyingViewportLock: Bool = false

    var hasActiveViewportLock: Bool {
        viewportLock != nil
    }

    deinit {
        hideScrollHighlightTask?.cancel()
        observations.removeAll()
    }

    func registerMessageProbe(_ probe: AGYMessageAnchorProbe.ProbeView) {
        if !messageProbes.contains(probe) {
            messageProbes.add(probe)
        }
    }

    func lockViewport(collapsingMessageIds: Set<String> = [], duration: CFTimeInterval = 1.0) {
        hasUserInteracted = true
        guard let sv = scrollView else { return }
        if sv.isDecelerating {
            sv.setContentOffset(sv.contentOffset, animated: false)
        }
        let insetTop = sv.adjustedContentInset.top
        let viewportTop = sv.contentOffset.y + insetTop

        var mounted: [(id: String, rect: CGRect)] = []
        for probe in messageProbes.allObjects {
            guard !probe.messageId.isEmpty,
                  probe.window != nil,
                  probe.bounds.height > 1,
                  probe.isDescendant(of: sv) else { continue }
            let rect = probe.convert(probe.bounds, to: sv)
            if rect.height > 1 && rect.minY.isFinite {
                mounted.append((id: probe.messageId, rect: rect))
            }
        }
        mounted.sort { $0.rect.minY < $1.rect.minY }

        let chosen = mounted.first(where: { $0.rect.maxY > viewportTop + 6 }) ?? mounted.last
        let offsetFromTop: CGFloat
        let fraction: CGFloat
        let willResize: Bool
        if let chosen {
            offsetFromTop = viewportTop - chosen.rect.minY
            fraction = chosen.rect.height > 0 ? min(max(offsetFromTop / chosen.rect.height, 0), 1) : 0
            willResize = collapsingMessageIds.contains(chosen.id)
        } else {
            offsetFromTop = 0
            fraction = 0
            willResize = false
        }

        viewportLock = ViewportLockState(
            oldViewportTop: max(0, viewportTop),
            anchorMessageId: chosen?.id,
            offsetFromAnchorTop: offsetFromTop,
            fractionIntoAnchor: fraction,
            willAnchorResize: willResize,
            expiresAt: CACurrentMediaTime() + duration
        )

        DispatchQueue.main.async { [weak self] in
            self?.enforceViewportLockIfNeeded()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) { [weak self] in
            self?.enforceViewportLockIfNeeded()
        }
    }

    private func currentRectInScrollView(forMessageId messageId: String, in sv: UIScrollView) -> CGRect? {
        for probe in messageProbes.allObjects {
            guard probe.messageId == messageId,
                  probe.window != nil,
                  probe.bounds.height > 1,
                  probe.isDescendant(of: sv) else { continue }
            let rect = probe.convert(probe.bounds, to: sv)
            if rect.height > 1 && rect.minY.isFinite {
                return rect
            }
        }
        return nil
    }

    func enforceViewportLockIfNeeded() {
        guard !isApplyingViewportLock, let lock = viewportLock, let sv = scrollView else { return }
        if sv.isTracking || sv.isDragging || isDraggingThumb {
            hasUserInteracted = true
            viewportLock = nil
            return
        }
        if CACurrentMediaTime() > lock.expiresAt {
            viewportLock = nil
            return
        }

        let insetTop = sv.adjustedContentInset.top
        let insetBottom = sv.adjustedContentInset.bottom
        let maxViewportTop = max(0, sv.contentSize.height + insetTop + insetBottom - sv.bounds.height)

        let rawDesiredTop: CGFloat
        if let anchorId = lock.anchorMessageId,
           let rectNow = currentRectInScrollView(forMessageId: anchorId, in: sv) {
            if lock.willAnchorResize && lock.offsetFromAnchorTop > 0 {
                rawDesiredTop = rectNow.minY + lock.fractionIntoAnchor * rectNow.height
            } else {
                rawDesiredTop = rectNow.minY + lock.offsetFromAnchorTop
            }
        } else {
            rawDesiredTop = lock.oldViewportTop
        }

        let unclampedDesiredOffsetY = -insetTop + max(rawDesiredTop, 0)
        let clampedTop = min(max(rawDesiredTop, 0), maxViewportTop)
        let desiredOffsetY = -insetTop + clampedTop

        // When keyboard dismissal animates sv.bounds.height larger in a short chat, let UIKit smoothly
        // animate clamping upward to maxViewportTop while still blocking any downward drift immediately.
        if rawDesiredTop > maxViewportTop,
           UIView.inheritedAnimationDuration > 0,
           sv.contentOffset.y <= unclampedDesiredOffsetY + 1 {
            return
        }

        if abs(sv.contentOffset.y - desiredOffsetY) > 0.5 {
            isApplyingViewportLock = true
            sv.setContentOffset(CGPoint(x: sv.contentOffset.x, y: desiredOffsetY), animated: false)
            isApplyingViewportLock = false
        }
    }

    func attach(to scrollView: UIScrollView) {
        guard self.scrollView !== scrollView else { return }
        observations.removeAll()
        self.scrollView = scrollView
        scrollView.showsVerticalScrollIndicator = false

        observations = [
            scrollView.observe(\.contentOffset, options: [.new]) { [weak self] _, _ in
                self?.syncMetrics(markScrollActivity: true)
            },
            scrollView.observe(\.contentSize, options: [.new]) { [weak self] _, _ in
                self?.syncMetrics(markScrollActivity: false)
            },
            scrollView.observe(\.bounds, options: [.new]) { [weak self] _, _ in
                self?.syncMetrics(markScrollActivity: false)
            }
        ]
        syncMetrics(markScrollActivity: false)
    }

    private func syncMetrics(markScrollActivity: Bool) {
        guard let sv = scrollView else { return }
        if sv.isTracking || sv.isDragging || isDraggingThumb {
            hasUserInteracted = true
            viewportLock = nil
        } else if viewportLock != nil {
            enforceViewportLockIfNeeded()
        }
        let insetTop = sv.adjustedContentInset.top
        let insetBottom = sv.adjustedContentInset.bottom
        let viewportHeight = sv.bounds.height
        let contentHeight = sv.contentSize.height
        let scrollableHeight = max(0, contentHeight + insetTop + insetBottom - viewportHeight)
        let newScrollable = scrollableHeight > 24
        let rawOffset = sv.contentOffset.y + insetTop
        let newProgress = scrollableHeight > 0 ? min(max(rawOffset / scrollableHeight, 0), 1) : 1
        let totalHeight = max(contentHeight + insetTop + insetBottom, viewportHeight, 1)
        let newThumbFraction = min(max(viewportHeight / totalHeight, 0.08), 0.72)
        let newDistanceFromBottom = max(0, scrollableHeight - rawOffset)

        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if self.isScrollable != newScrollable {
                self.isScrollable = newScrollable
            }
            if abs(self.distanceFromBottom - newDistanceFromBottom) > 2 {
                self.distanceFromBottom = newDistanceFromBottom
            }
            if abs(self.thumbFraction - newThumbFraction) > 0.004 {
                self.thumbFraction = newThumbFraction
            }
            if !self.isDraggingThumb && abs(self.progress - newProgress) > 0.001 {
                self.progress = newProgress
            }
            if markScrollActivity && !self.isDraggingThumb && abs(rawOffset - self.lastRawOffset) > 0.5 {
                self.lastRawOffset = rawOffset
                if !self.isActivelyScrolling {
                    self.isActivelyScrolling = true
                }
                self.hideScrollHighlightTask?.cancel()
                let task = DispatchWorkItem { [weak self] in
                    self?.isActivelyScrolling = false
                }
                self.hideScrollHighlightTask = task
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.9, execute: task)
            } else if !markScrollActivity {
                self.lastRawOffset = rawOffset
            }
        }
    }

    func scrollTo(fraction: CGFloat) {
        hasUserInteracted = true
        viewportLock = nil
        guard let sv = scrollView else { return }
        let clamped = min(max(fraction, 0), 1)
        let insetTop = sv.adjustedContentInset.top
        let insetBottom = sv.adjustedContentInset.bottom
        let scrollableHeight = max(0, sv.contentSize.height + insetTop + insetBottom - sv.bounds.height)
        let targetY = -insetTop + clamped * scrollableHeight
        sv.setContentOffset(CGPoint(x: sv.contentOffset.x, y: targetY), animated: false)
        lastRawOffset = clamped * scrollableHeight
        if abs(progress - clamped) > 0.0005 {
            progress = clamped
        }
        distanceFromBottom = max(0, scrollableHeight - lastRawOffset)
    }
}

private struct AGYMessageAnchorProbe: UIViewRepresentable {
    let messageId: String
    let controller: AGYChatScrollController

    func makeUIView(context: Context) -> ProbeView {
        let view = ProbeView()
        view.messageId = messageId
        view.controller = controller
        controller.registerMessageProbe(view)
        return view
    }

    func updateUIView(_ uiView: ProbeView, context: Context) {
        uiView.messageId = messageId
        uiView.controller = controller
        controller.registerMessageProbe(uiView)
    }

    final class ProbeView: UIView {
        var messageId: String = ""
        weak var controller: AGYChatScrollController?

        override init(frame: CGRect) {
            super.init(frame: frame)
            isUserInteractionEnabled = false
            backgroundColor = .clear
        }

        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window != nil, let controller {
                controller.registerMessageProbe(self)
            }
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            if let controller, controller.hasActiveViewportLock {
                controller.enforceViewportLockIfNeeded()
            }
        }
    }
}

private struct AGYScrollViewIntrospector: UIViewRepresentable {
    let controller: AGYChatScrollController

    func makeUIView(context: Context) -> DetectorView {
        let view = DetectorView()
        view.controller = controller
        return view
    }

    func updateUIView(_ uiView: DetectorView, context: Context) {
        uiView.controller = controller
        uiView.attachIfNeeded()
    }

    final class DetectorView: UIView {
        weak var controller: AGYChatScrollController?

        override init(frame: CGRect) {
            super.init(frame: frame)
            isUserInteractionEnabled = false
            backgroundColor = .clear
        }

        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            attachIfNeeded()
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            attachIfNeeded()
        }

        func attachIfNeeded() {
            guard let controller else { return }
            var current = superview
            while let view = current {
                if let scrollView = view as? UIScrollView {
                    controller.attach(to: scrollView)
                    return
                }
                current = view.superview
            }
        }
    }
}

private struct AGYChatScrollbarOverlay: View {
    @ObservedObject var controller: AGYChatScrollController
    @State private var grabOffset: CGFloat? = nil

    var body: some View {
        if controller.isScrollable {
            GeometryReader { geo in
                let verticalPadding: CGFloat = 6
                let trackHeight = max(1, geo.size.height - verticalPadding * 2)
                let thumbHeight = max(36, min(trackHeight * 0.58, trackHeight * controller.thumbFraction))
                let travel = max(0, trackHeight - thumbHeight)
                let thumbY = verticalPadding + controller.progress * travel
                let thumbWidth: CGFloat = controller.isDraggingThumb ? 6.5 : (controller.isActivelyScrolling ? 5 : 4)
                let thumbColor: Color = controller.isDraggingThumb
                    ? AGYTheme.accent
                    : (controller.isActivelyScrolling ? Color.white.opacity(0.68) : Color.white.opacity(0.32))

                ZStack(alignment: .topTrailing) {
                    // Subtle right-edge track
                    Capsule()
                        .fill(Color.white.opacity(controller.isDraggingThumb ? 0.12 : 0.05))
                        .frame(width: controller.isDraggingThumb ? 6 : 4, height: trackHeight)
                        .padding(.top, verticalPadding)
                        .padding(.trailing, 3)

                    // Draggable thumb
                    Capsule()
                        .fill(thumbColor)
                        .frame(width: thumbWidth, height: thumbHeight)
                        .shadow(color: controller.isDraggingThumb ? AGYTheme.accent.opacity(0.45) : .clear, radius: 4)
                        .offset(y: thumbY)
                        .padding(.trailing, 3)
                        .animation(.easeOut(duration: 0.16), value: controller.isDraggingThumb)
                        .animation(.easeOut(duration: 0.2), value: controller.isActivelyScrolling)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            if !controller.isDraggingThumb {
                                controller.isDraggingThumb = true
                                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                if value.startLocation.y >= thumbY - 12 && value.startLocation.y <= thumbY + thumbHeight + 12 {
                                    grabOffset = value.startLocation.y - thumbY
                                } else {
                                    grabOffset = thumbHeight / 2
                                }
                            }
                            let offset = grabOffset ?? (thumbHeight / 2)
                            let targetTop = value.location.y - offset
                            let fraction = travel > 0 ? min(max((targetTop - verticalPadding) / travel, 0), 1) : 1
                            controller.scrollTo(fraction: fraction)
                        }
                        .onEnded { _ in
                            controller.isDraggingThumb = false
                            grabOffset = nil
                        }
                )
            }
            .frame(width: 28)
            .accessibilityLabel("Chat scrollbar")
        }
    }
}

/// Sends a message the Mac may already have to the cloud as well, after saying what that can cause.
private struct SendToCloudButton: View {
    let send: () -> Void
    @State private var isAsking = false

    var body: some View {
        Button {
            isAsking = true
        } label: {
            Label("Send to cloud", systemImage: "cloud")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(AGYTheme.textPrimary)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(AGYTheme.surfaceElevated)
                .overlay(Capsule().stroke(AGYTheme.border, lineWidth: 1))
                .clipShape(Capsule())
        }
        .buttonStyle(.plain)
        .alert("Send to the cloud?", isPresented: $isAsking) {
            Button("Send to cloud", action: send)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(OutboxNotice.cloudWarning)
        }
    }
}
