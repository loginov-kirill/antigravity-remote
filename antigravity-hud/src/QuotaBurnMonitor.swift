import AppKit
import Combine
import Foundation
import SwiftUI

enum QuotaPaceSeverity: Equatable {
    case calm
    case burningFast
    case critical

    var accentColor: Color {
        switch self {
        case .calm:
            return Color(red: 0.34, green: 0.78, blue: 0.58)
        case .burningFast:
            return Color(red: 0.98, green: 0.68, blue: 0.20)
        case .critical:
            return Color(red: 0.96, green: 0.34, blue: 0.34)
        }
    }
}

struct QuotaBucketSnapshot: Identifiable, Equatable {
    let id: String
    let poolName: String
    let shortPoolName: String
    let windowKey: String       // "5h" or "weekly"
    let windowLabel: String     // "5-Hour" or "Weekly"
    let shortHeaderTitle: String // e.g. "Gemini 5h"
    let remainingFraction: Double
    let remainingPercent: Int
    let resetDate: Date?
    let resetCountdownShort: String
    let burnPercentPerHour: Double?
    let projectedRunwayShort: String?
    let severity: QuotaPaceSeverity
    let paceBadgeText: String?
}

struct QuotaPoolSummary: Identifiable, Equatable {
    let id: String
    let name: String
    let shortName: String
    let isCurrentModelPool: Bool
    let buckets: [QuotaBucketSnapshot]
}

/// Passively tracks Antigravity model quota buckets and real-time consumption velocity
/// so the HUD header can render a whisper-quiet remaining bar that highlights only when
/// current burn pace threatens to exhaust the limit before its reset window.
@MainActor
final class QuotaBurnMonitor: ObservableObject {
    static let shared = QuotaBurnMonitor()

    struct QuickModelPreset: Identifiable, Equatable {
        let id: String
        let shortLabel: String
        let fullModelName: String
        let isThirdPartyPool: Bool
    }

    static let quickSwitchPresets: [QuickModelPreset] = [
        QuickModelPreset(id: "carbon-high", shortLabel: "Carbon High", fullModelName: "Gemini Carbon (High)", isThirdPartyPool: false),
        QuickModelPreset(id: "neon-high", shortLabel: "Neon High", fullModelName: "Gemini Neon (High)", isThirdPartyPool: false),
        QuickModelPreset(id: "hydrogen-med", shortLabel: "Hydrogen Med", fullModelName: "Gemini Hydrogen (Medium)", isThirdPartyPool: false),
        QuickModelPreset(id: "opus-high", shortLabel: "Opus 5.5", fullModelName: "Claude Opus 5.5 (High)", isThirdPartyPool: true),
        QuickModelPreset(id: "sonnet-high", shortLabel: "Sonnet 5.5", fullModelName: "Claude Sonnet 5.5 (High)", isThirdPartyPool: true)
    ]

    @Published private(set) var primaryBucket: QuotaBucketSnapshot? = nil
    @Published private(set) var secondaryPoolHint: String? = nil
    @Published private(set) var pools: [QuotaPoolSummary] = []
    @Published private(set) var currentModelLabel: String = ""
    @Published private(set) var isRefreshing: Bool = false
    @Published private(set) var isSwitchingModel: String? = nil
    @Published private(set) var lastUpdatedAt: Date? = nil

    private struct SamplePoint {
        let timestamp: Date
        let remainingFraction: Double
    }

    private var samplesByBucketId: [String: [SamplePoint]] = [:]
    private var loopTask: Task<Void, Never>?
    private var sleepObserver: NSObjectProtocol?
    private var wakeObserver: NSObjectProtocol?
    private var cancellables = Set<AnyCancellable>()
    private var isStarted = false
    private var isSystemSleeping = false

    private init() {}

    func start() {
        guard !isStarted else { return }
        isStarted = true

        HUDSettings.shared.$showQuotaBarInHUD
            .dropFirst()
            .receive(on: RunLoop.main)
            .sink { [weak self] enabled in
                guard let self else { return }
                if enabled {
                    self.startBackgroundLoop()
                    Task { await self.refreshIfNeeded(maxAge: 5) }
                } else {
                    self.loopTask?.cancel()
                    self.loopTask = nil
                }
            }
            .store(in: &cancellables)

        let wsCenter = NSWorkspace.shared.notificationCenter
        sleepObserver = wsCenter.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                self?.isSystemSleeping = true
                self?.loopTask?.cancel()
                self?.loopTask = nil
            }
        }
        wakeObserver = wsCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.isSystemSleeping = false
                if HUDSettings.shared.showQuotaBarInHUD {
                    self.startBackgroundLoop()
                }
            }
        }

        if HUDSettings.shared.showQuotaBarInHUD {
            startBackgroundLoop()
        }
    }

    func stop() {
        isStarted = false
        loopTask?.cancel()
        loopTask = nil
        cancellables.removeAll()
        let wsCenter = NSWorkspace.shared.notificationCenter
        if let obs = sleepObserver {
            wsCenter.removeObserver(obs)
            sleepObserver = nil
        }
        if let obs = wakeObserver {
            wsCenter.removeObserver(obs)
            wakeObserver = nil
        }
    }

    func refreshIfNeeded(maxAge: TimeInterval = 45.0) async {
        guard HUDSettings.shared.showQuotaBarInHUD, !isSystemSleeping else { return }
        if let last = lastUpdatedAt, Date().timeIntervalSince(last) < maxAge {
            return
        }
        await refreshNow(forceAccountRefresh: false)
    }

    func refreshNow(forceAccountRefresh: Bool = true) async {
        guard !isRefreshing else { return }
        isRefreshing = true
        defer { isRefreshing = false }

        async let accountTask = AntigravityMonitor.shared.fetchAccountStatus(forceRefresh: forceAccountRefresh)
        async let modelTask = AntigravityMonitor.shared.fetchCurrentModelLabelPassive()

        let res = await accountTask
        let passiveModel = await modelTask
        if !passiveModel.isEmpty {
            currentModelLabel = passiveModel
        }

        guard (res["ok"] as? Bool) == true else { return }
        let now = Date()
        lastUpdatedAt = now

        let anyRunning = (AntigravityMonitor.shared.runningCount + CloudFleetMonitor.shared.runningCount) > 0
        let isUsingThirdParty = Self.isThirdPartyModel(currentModelLabel)

        var parsedPools: [QuotaPoolSummary] = []
        if let rawGroups = res["quotaGroups"] as? [[String: Any]], !rawGroups.isEmpty {
            for g in rawGroups {
                guard let poolName = g["name"] as? String, !poolName.isEmpty else { continue }
                let shortPool = Self.shortPoolLabel(for: poolName)
                let is3P = poolName.lowercased().contains("claude") || poolName.lowercased().contains("gpt")
                let matchesCurrent = isUsingThirdParty ? is3P : !is3P

                let rawBuckets = (g["buckets"] as? [[String: Any]]) ?? []
                var bucketSnapshots: [QuotaBucketSnapshot] = []
                for b in rawBuckets {
                    let bId = (b["id"] as? String) ?? "\(poolName)-\((b["name"] as? String) ?? "bucket")"
                    let bName = (b["name"] as? String) ?? "Limit"
                    let window = ((b["window"] as? String) ?? "").lowercased()
                    let frac = max(0.0, min(1.0, (b["remainingFraction"] as? Double) ?? 1.0))
                    let pct = (b["remainingPercent"] as? Int) ?? Int((frac * 100.0).rounded())
                    let resetStr = (b["resetTime"] as? String) ?? ""
                    let snap = evaluateBucket(
                        id: bId,
                        poolName: poolName,
                        shortPoolName: shortPool,
                        windowKey: window,
                        windowLabel: bName,
                        remainingFraction: frac,
                        remainingPercent: pct,
                        resetISO: resetStr,
                        now: now,
                        anyRunning: anyRunning
                    )
                    bucketSnapshots.append(snap)
                }

                // Order 5h first, then weekly for quick tactical scanning
                bucketSnapshots.sort { lhs, rhs in
                    if lhs.windowKey == "5h" && rhs.windowKey != "5h" { return true }
                    if lhs.windowKey != "5h" && rhs.windowKey == "5h" { return false }
                    return lhs.id < rhs.id
                }

                if !bucketSnapshots.isEmpty {
                    parsedPools.append(
                        QuotaPoolSummary(
                            id: (g["id"] as? String) ?? poolName,
                            name: poolName,
                            shortName: shortPool,
                            isCurrentModelPool: matchesCurrent,
                            buckets: bucketSnapshots
                        )
                    )
                }
            }
        } else if let rawModels = res["modelQuotas"] as? [[String: Any]], !rawModels.isEmpty {
            // Fallback if Language Server only returned per-model quotas without grouped pools
            var fallbackBuckets: [QuotaBucketSnapshot] = []
            for q in rawModels.prefix(4) {
                guard let name = q["name"] as? String else { continue }
                let shortName = Self.shortModelLabel(for: name)
                let frac = max(0.0, min(1.0, (q["remainingFraction"] as? Double) ?? 1.0))
                let pct = (q["remainingPercent"] as? Int) ?? Int((frac * 100.0).rounded())
                let resetStr = (q["resetTime"] as? String) ?? ""
                fallbackBuckets.append(
                    evaluateBucket(
                        id: "model:\(name)",
                        poolName: name,
                        shortPoolName: shortName,
                        windowKey: "5h",
                        windowLabel: "5-Hour",
                        remainingFraction: frac,
                        remainingPercent: pct,
                        resetISO: resetStr,
                        now: now,
                        anyRunning: anyRunning
                    )
                )
            }
            if !fallbackBuckets.isEmpty {
                parsedPools.append(
                    QuotaPoolSummary(
                        id: "models",
                        name: "Active Models",
                        shortName: "Models",
                        isCurrentModelPool: true,
                        buckets: fallbackBuckets
                    )
                )
            }
        }

        pools = parsedPools

        // Pick the primary header bucket: active model pool's most constrained bucket (preferring 5h unless weekly is tighter)
        let activePool = parsedPools.first(where: { $0.isCurrentModelPool }) ?? parsedPools.first
        if let activePool {
            let fiveHour = activePool.buckets.first(where: { $0.windowKey == "5h" })
            let weekly = activePool.buckets.first(where: { $0.windowKey == "weekly" })
            if let fh = fiveHour, let wk = weekly {
                if Self.severityRank(wk.severity) > Self.severityRank(fh.severity) || wk.remainingFraction + 0.08 < fh.remainingFraction {
                    primaryBucket = wk
                } else {
                    primaryBucket = fh
                }
            } else {
                primaryBucket = activePool.buckets.first
            }

            // Helpful alternate-pool hint when primary pool is burning hot while alternate pool has >= 50% headroom
            if let prim = primaryBucket,
               prim.severity != .calm,
               let altPool = parsedPools.first(where: { $0.id != activePool.id }),
               let alt5h = altPool.buckets.first(where: { $0.windowKey == "5h" }) ?? altPool.buckets.first,
               alt5h.remainingPercent >= 50 {
                secondaryPoolHint = "\(altPool.shortName) \(alt5h.remainingPercent)%"
            } else {
                secondaryPoolHint = nil
            }
        } else {
            primaryBucket = nil
            secondaryPoolHint = nil
        }
    }

    func quickSwitchModel(_ preset: QuickModelPreset) async {
        guard isSwitchingModel == nil else { return }
        isSwitchingModel = preset.id
        defer { isSwitchingModel = nil }

        let res = await AntigravityMonitor.shared.selectModel(preset.fullModelName)
        if res.ok {
            currentModelLabel = res.currentModel ?? preset.fullModelName
            await refreshNow(forceAccountRefresh: false)
        }
    }

    // MARK: - Background Loop (Organic Non-Round Jitter, 0% Sleep CPU)

    private func startBackgroundLoop() {
        loopTask?.cancel()
        loopTask = Task { [weak self] in
            // Initial slight settle delay on boot
            try? await Task.sleep(nanoseconds: 1_450_000_000)
            while !Task.isCancelled {
                guard let self else { return }
                if !self.isSystemSleeping && HUDSettings.shared.showQuotaBarInHUD {
                    await self.refreshNow(forceAccountRefresh: true)
                }
                if Task.isCancelled { break }
                let anyActive = (AntigravityMonitor.shared.runningCount + CloudFleetMonitor.shared.runningCount) > 0
                // Organic non-round cadence: 53.4s during active runs, 263.7s (~4m 24s) while idle
                let waitSec: Double = anyActive ? 53.4 : 263.7
                try? await Task.sleep(nanoseconds: UInt64(waitSec * 1_000_000_000))
            }
        }
    }

    // MARK: - Burn Velocity & Pace Evaluation

    private func evaluateBucket(
        id: String,
        poolName: String,
        shortPoolName: String,
        windowKey: String,
        windowLabel: String,
        remainingFraction: Double,
        remainingPercent: Int,
        resetISO: String,
        now: Date,
        anyRunning: Bool
    ) -> QuotaBucketSnapshot {
        // Maintain 60-minute rolling sample buffer, clearing automatically on quota reset upward jump
        var history = samplesByBucketId[id] ?? []
        if let last = history.last, remainingFraction > last.remainingFraction + 0.03 {
            history.removeAll()
        }
        if history.last.map({ now.timeIntervalSince($0.timestamp) >= 20.0 || abs($0.remainingFraction - remainingFraction) >= 0.001 }) ?? true {
            history.append(SamplePoint(timestamp: now, remainingFraction: remainingFraction))
        }
        let cutoff = now.addingTimeInterval(-3600)
        history.removeAll { $0.timestamp < cutoff }
        if history.count > 30 {
            history.removeFirst(history.count - 30)
        }
        samplesByBucketId[id] = history

        let resetDate = Self.parseISO(resetISO)
        let remainingResetSec: TimeInterval = {
            guard let resetDate else { return 0 }
            return max(0, resetDate.timeIntervalSince(now))
        }()
        let resetCountdown = Self.formatShortDuration(remainingResetSec)

        let windowDurationSec: TimeInterval = (windowKey == "weekly") ? (7.0 * 86400.0) : (5.0 * 3600.0)
        let hasActiveWindow = remainingResetSec > 0 && remainingResetSec <= windowDurationSec
        let elapsedWindowSec = hasActiveWindow ? max(0, windowDurationSec - remainingResetSec) : 0
        let timeRemainingFraction = hasActiveWindow ? (remainingResetSec / windowDurationSec) : 1.0

        // 1. Live rolling velocity over recent samples (2m..45m)
        var liveRatePerSec: Double = 0
        if let anchor = history.first(where: { now.timeIntervalSince($0.timestamp) >= 110 }),
           now.timeIntervalSince(anchor.timestamp) <= 2700 {
            let dt = now.timeIntervalSince(anchor.timestamp)
            let burned = anchor.remainingFraction - remainingFraction
            if dt > 0 && burned > 0.002 {
                liveRatePerSec = burned / dt
            }
        }

        // 2. Window-average velocity since window opened
        let minElapsedForWindowRate: TimeInterval = (windowKey == "weekly") ? 7200 : 900
        let windowRatePerSec: Double = (hasActiveWindow && elapsedWindowSec >= minElapsedForWindowRate)
            ? (max(0, 1.0 - remainingFraction) / elapsedWindowSec)
            : 0

        let effectiveRatePerSec: Double = {
            if liveRatePerSec > 0 {
                return anyRunning ? (0.72 * liveRatePerSec + 0.28 * max(windowRatePerSec, liveRatePerSec)) : liveRatePerSec
            }
            if anyRunning && windowRatePerSec > 0 {
                return windowRatePerSec
            }
            return 0
        }()

        let burnPctPerHour: Double? = effectiveRatePerSec > 0
            ? (effectiveRatePerSec * 3600.0 * 100.0)
            : (windowRatePerSec > 0 ? (windowRatePerSec * 3600.0 * 100.0) : nil)

        var projectedRunwaySec: TimeInterval? = nil
        if effectiveRatePerSec > 0.000001 {
            projectedRunwaySec = remainingFraction / effectiveRatePerSec
        } else if windowRatePerSec > 0.000001 && remainingFraction < 0.85 {
            projectedRunwaySec = remainingFraction / windowRatePerSec
        }

        let projectedRunwayShort: String? = {
            guard let sec = projectedRunwaySec, sec > 0, sec < windowDurationSec * 1.5 else { return nil }
            return "~\(Self.formatShortDuration(sec))"
        }()

        let willExhaustEarly: Bool = {
            guard hasActiveWindow else { return false }
            if let runway = projectedRunwaySec, anyRunning, runway < remainingResetSec * 0.88 {
                return true
            }
            // Clock-comparison fallback: remaining quota % sits meaningfully below remaining window time %
            if elapsedWindowSec >= minElapsedForWindowRate && remainingFraction < (timeRemainingFraction - 0.12) && remainingFraction < 0.62 {
                return true
            }
            return false
        }()

        let severity: QuotaPaceSeverity
        let paceBadgeText: String?

        if remainingFraction <= 0.12 || (anyRunning && (projectedRunwaySec ?? 999_999) <= 1200 && remainingResetSec > 1500) {
            severity = .critical
            if anyRunning, let rw = projectedRunwayShort {
                paceBadgeText = "\(rw) left"
            } else {
                paceBadgeText = "low quota"
            }
        } else if willExhaustEarly || remainingFraction <= 0.25 {
            severity = .burningFast
            if anyRunning, let rw = projectedRunwayShort, (projectedRunwaySec ?? 0) < remainingResetSec {
                paceBadgeText = "\(rw) at pace"
            } else if willExhaustEarly {
                paceBadgeText = "ahead of reset"
            } else {
                paceBadgeText = "watch pace"
            }
        } else {
            severity = .calm
            paceBadgeText = nil
        }

        let shortWin = (windowKey == "weekly") ? "Wk" : "5h"
        let headerTitle = "\(shortPoolName) \(shortWin)"

        return QuotaBucketSnapshot(
            id: id,
            poolName: poolName,
            shortPoolName: shortPoolName,
            windowKey: windowKey,
            windowLabel: windowLabel,
            shortHeaderTitle: headerTitle,
            remainingFraction: remainingFraction,
            remainingPercent: remainingPercent,
            resetDate: resetDate,
            resetCountdownShort: resetCountdown,
            burnPercentPerHour: burnPctPerHour,
            projectedRunwayShort: projectedRunwayShort,
            severity: severity,
            paceBadgeText: paceBadgeText
        )
    }

    private static func severityRank(_ s: QuotaPaceSeverity) -> Int {
        switch s {
        case .calm:        return 0
        case .burningFast: return 1
        case .critical:    return 2
        }
    }

    private static func isThirdPartyModel(_ label: String) -> Bool {
        let lower = label.lowercased()
        return lower.contains("claude") || lower.contains("gpt") || lower.contains("opus") || lower.contains("sonnet")
    }

    private static func shortPoolLabel(for name: String) -> String {
        let lower = name.lowercased()
        if lower.contains("gemini") { return "Gemini" }
        if lower.contains("claude") { return "Claude" }
        return String(name.split(separator: " ").first ?? Substring(name))
    }

    private static func shortModelLabel(for name: String) -> String {
        let cleaned = name.replacingOccurrences(of: "Gemini 4 ", with: "")
            .replacingOccurrences(of: "Gemini ", with: "")
            .replacingOccurrences(of: "Claude ", with: "")
        return cleaned
    }

    private static func parseISO(_ raw: String) -> Date? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let f1 = ISO8601DateFormatter()
        f1.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = f1.date(from: trimmed) { return d }
        let f2 = ISO8601DateFormatter()
        f2.formatOptions = [.withInternetDateTime]
        return f2.date(from: trimmed)
    }

    static func formatShortDuration(_ seconds: TimeInterval) -> String {
        let sec = Int(max(0, seconds))
        guard sec > 0 else { return "" }
        let days = sec / 86400
        let hours = (sec % 86400) / 3600
        let mins = (sec % 3600) / 60
        if days > 0 {
            return "\(days)d \(hours)h"
        }
        if hours > 0 {
            return "\(hours)h \(mins)m"
        }
        return "\(max(1, mins))m"
    }
}
