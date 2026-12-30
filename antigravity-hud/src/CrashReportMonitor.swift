import AppKit
import Combine
import Darwin
import Foundation

/// First party, fully local crash visibility for the three hand installed Antigravity apps.
///
/// Nothing ever leaves the machine. The monitor reads the `.ips` reports macOS already writes to
/// `~/Library/Logs/DiagnosticReports`, keeps a small bounded list on disk, and exposes it to the
/// HUD panel and to the local bridge the iPhone and the Watch poll. Home directory prefixes are
/// stripped from every string that is kept, and no chat text, token or email ever enters a record.
///
/// The directory is watched with the same kernel `kqueue` / `EVFILT_VNODE` discipline the SQLite
/// WAL watchers in `AntigravityMonitor` use, so idle CPU stays at zero: no polling timer exists.
/// Every parse runs on a private utility queue, never on `@MainActor`.

// MARK: - Record

/// One crash as the HUD knows it: a macOS report, a dirty HUD exit, or a device breadcrumb.
struct CrashRecord: Codable, Identifiable, Equatable, Sendable {
    /// Stable identity. The macOS incident UUID when there is one, otherwise a synthesized key.
    let id: String
    /// `AntigravityHUD`, `AntigravityRemote` or `AntigravityWatch`.
    let process: String
    let shortVersion: String
    let buildVersion: String
    let bundleID: String
    let occurredAtMs: Int64
    /// `EXC_CRASH`, `EXC_BAD_ACCESS`, `NSException`, `SIGSEGV`, ...
    let exceptionType: String
    /// `SIGKILL (Code Signature Invalid)`, `SIGTRAP`, ...
    let signalName: String
    /// `CODESIGNING: Launch Constraint Violation`, `SIGNAL: Trace/BPT trap: 5`, ...
    let terminationReason: String
    let osVersion: String
    /// Top frames of the crashed thread, already formatted and redacted.
    let frames: [String]
    /// Report file name only. Never a path.
    let reportName: String
    /// `report`, `dirty_exit` or `device`.
    let kind: String
    /// `mac`, `iphone` or `watch`.
    let device: String
    /// `foreground`, `background` or an empty string when unknown.
    let appState: String

    var versionLabel: String {
        if buildVersion.isEmpty { return shortVersion }
        if shortVersion.isEmpty { return buildVersion }
        return "\(shortVersion) (\(buildVersion))"
    }

    /// One short line for the HUD marker and for the lite status payload.
    var headline: String {
        let label = versionLabel.isEmpty ? process : "\(process) \(versionLabel)"
        if kind == "dirty_exit" {
            return "\(label): previous run ended unexpectedly"
        }
        let reason = !exceptionType.isEmpty ? exceptionType : terminationReason
        return reason.isEmpty ? label : "\(label): \(reason)"
    }

    func toJSONDictionary() -> [String: Any] {
        [
            "id": id,
            "process": process,
            "shortVersion": shortVersion,
            "buildVersion": buildVersion,
            "versionLabel": versionLabel,
            "bundleId": bundleID,
            "occurredAtMs": occurredAtMs,
            "exceptionType": exceptionType,
            "signal": signalName,
            "terminationReason": terminationReason,
            "osVersion": osVersion,
            "frames": frames,
            "reportName": reportName,
            "kind": kind,
            "device": device,
            "appState": appState,
            "headline": headline
        ]
    }

    /// Frames dropped. Keeps the polled status snapshot small.
    func compactJSONDictionary() -> [String: Any] {
        [
            "id": id,
            "process": process,
            "versionLabel": versionLabel,
            "occurredAtMs": occurredAtMs,
            "exceptionType": exceptionType,
            "kind": kind,
            "device": device,
            "appState": appState,
            "headline": headline
        ]
    }
}

// MARK: - Persisted State

private struct CrashMonitorState: Codable {
    var records: [CrashRecord]
    var acknowledgedIds: [String]

    init(records: [CrashRecord] = [], acknowledgedIds: [String] = []) {
        self.records = records
        self.acknowledgedIds = acknowledgedIds
    }
}

private struct HUDRunningMarker: Codable {
    let pid: Int32
    let shortVersion: String
    let buildVersion: String
    let startedAtMs: Int64
    /// `KERN_BOOTTIME` seconds. A marker from an earlier boot is a power loss, not a crash.
    let bootTimeSec: Int64
}

// MARK: - Bounds

private let crashMaxRecords = 40
private let crashMaxFrames = 12
private let crashMaxFieldLength = 220

/// Off-`MainActor` mirror of the list, so the bridge can answer `/api/crashes` and build the
/// status snapshot on its own queue without hopping to the main thread.
private final class CrashSnapshotBox {
    private let lock = NSLock()
    private var records: [CrashRecord] = []
    private var unacknowledged = 0

    func store(records: [CrashRecord], unacknowledged: Int) {
        lock.lock()
        self.records = records
        self.unacknowledged = unacknowledged
        lock.unlock()
    }

    func recent(limit: Int) -> [CrashRecord] {
        lock.lock()
        defer { lock.unlock() }
        return Array(records.prefix(max(1, min(limit, crashMaxRecords))))
    }

    func unacknowledgedCount() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return unacknowledged
    }
}

private let crashSnapshotBox = CrashSnapshotBox()

/// Debounce state kept off `MainActor` so the `kqueue` event handler, which runs on the scan
/// queue, never has to touch main-thread-isolated storage.
private final class CrashDebounceBox {
    private let lock = NSLock()
    private var pending: DispatchWorkItem?

    func replace(with item: DispatchWorkItem) {
        lock.lock()
        pending?.cancel()
        pending = item
        lock.unlock()
    }

    func cancel() {
        lock.lock()
        pending?.cancel()
        pending = nil
        lock.unlock()
    }
}

private let crashDebounceBox = CrashDebounceBox()

// MARK: - Monitor

@MainActor
final class CrashReportMonitor: ObservableObject {
    static let shared = CrashReportMonitor()

    /// Reports for any other process on the Mac are ignored outright.
    nonisolated static let watchedProcessNames: Set<String> = [
        "AntigravityHUD",
        "AntigravityRemote",
        "AntigravityWatch"
    ]

    @Published private(set) var records: [CrashRecord] = []
    @Published private(set) var unacknowledgedCount: Int = 0

    /// Newest unacknowledged crash, the one the quiet HUD marker describes.
    var latestUnacknowledged: CrashRecord? {
        guard unacknowledgedCount > 0 else { return nil }
        return records.first
    }

    nonisolated let scanQueue = DispatchQueue(
        label: "com.solotounicorn.AntigravityHUD.crash-report-scan",
        qos: .utility
    )

    private var watcher: DispatchSourceFileSystemObject?
    private var terminationObserver: NSObjectProtocol?
    private var isStarted = false

    private init() {}

    // MARK: Lifecycle

    func start() {
        guard !isStarted else { return }
        isStarted = true

        let observer = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil,
            queue: .main
        ) { _ in
            CrashReportMonitor.clearRunningMarker()
        }
        terminationObserver = observer

        let marker = Self.currentRunningMarker()
        scanQueue.async { [weak self] in
            let state = Self.loadState()
            let merged = Self.mergeScan(into: state, previousMarker: Self.readPreviousMarker())
            Self.writeRunningMarker(marker)
            Self.saveState(merged)
            Self.publish(merged)
            Task { @MainActor [weak self] in
                self?.applyState(merged)
            }
        }

        startWatching()
    }

    func stop() {
        crashDebounceBox.cancel()
        watcher?.cancel()
        watcher = nil
        if let terminationObserver {
            NotificationCenter.default.removeObserver(terminationObserver)
        }
        terminationObserver = nil
        isStarted = false
    }

    private func applyState(_ state: CrashMonitorState) {
        records = state.records
        let acknowledged = Set(state.acknowledgedIds)
        unacknowledgedCount = state.records.filter { !acknowledged.contains($0.id) }.count
    }

    // MARK: Kernel Directory Watch (kqueue / EVFILT_VNODE, zero idle CPU)

    private func startWatching() {
        let dir = Self.diagnosticReportsPath
        guard FileManager.default.fileExists(atPath: dir) else { return }
        let fd = Darwin.open(dir, O_EVTONLY)
        guard fd >= 0 else { return }

        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .extend, .attrib, .rename, .delete],
            queue: scanQueue
        )
        source.setEventHandler { [weak self, weak source] in
            guard let self else { return }
            let data = source?.data ?? []
            if data.contains(.delete) || data.contains(.rename) {
                Task { @MainActor [weak self] in
                    self?.rebindWatcher()
                }
                return
            }
            self.scheduleDebouncedScan()
        }
        source.setCancelHandler {
            Darwin.close(fd)
        }
        source.resume()
        watcher = source
    }

    private func rebindWatcher() {
        watcher?.cancel()
        watcher = nil
        startWatching()
        scheduleDebouncedScan()
    }

    /// macOS writes an `.ips` in several steps. Settle first, then parse once, on the scan queue.
    nonisolated private func scheduleDebouncedScan() {
        let work = DispatchWorkItem { [weak self] in
            let state = Self.loadState()
            let merged = Self.mergeScan(into: state, previousMarker: nil)
            guard merged.records != state.records else { return }
            Self.saveState(merged)
            Self.publish(merged)
            Task { @MainActor [weak self] in
                self?.applyState(merged)
            }
        }
        crashDebounceBox.replace(with: work)
        scanQueue.asyncAfter(deadline: .now() + 1.5, execute: work)
    }

    // MARK: Acknowledge

    /// Marks everything currently known as seen. The HUD marker goes away until the next crash.
    func acknowledgeAll() {
        let known = records.map(\.id)
        unacknowledgedCount = 0
        scanQueue.async {
            var state = Self.loadState()
            state.acknowledgedIds = Array(Set(state.acknowledgedIds).union(known)).sorted()
            Self.saveState(state)
            Self.publish(state)
        }
    }

    /// Same, callable from the bridge queue.
    nonisolated static func acknowledgeAllFromBridge() {
        Task { @MainActor in
            CrashReportMonitor.shared.acknowledgeAll()
        }
    }

    // MARK: Device Breadcrumbs (iPhone & Watch)

    /// Stores one breadcrumb the iPhone or the Watch reported after relaunching from a crash.
    nonisolated static func recordDeviceBreadcrumb(
        device: String,
        shortVersion: String,
        buildVersion: String,
        reason: String,
        detail: String,
        appState: String,
        occurredAtMs: Int64
    ) -> CrashRecord {
        let cleanDevice = device == "watch" ? "watch" : "iphone"
        let process = cleanDevice == "watch" ? "AntigravityWatch" : "AntigravityRemote"
        let ms = occurredAtMs > 0 ? occurredAtMs : Int64(Date().timeIntervalSince1970 * 1000)
        let cleanReason = sanitize(reason.isEmpty ? "unknown" : reason)
        let cleanDetail = sanitize(detail)
        let record = CrashRecord(
            id: "device-\(cleanDevice)-\(ms)-\(cleanReason)",
            process: process,
            shortVersion: sanitize(shortVersion),
            buildVersion: sanitize(buildVersion),
            bundleID: "",
            occurredAtMs: ms,
            exceptionType: cleanReason,
            signalName: cleanReason.hasPrefix("SIG") ? cleanReason : "",
            terminationReason: cleanDetail,
            osVersion: "",
            frames: [],
            reportName: "",
            kind: "device",
            device: cleanDevice,
            appState: appState == "background" ? "background" : (appState == "foreground" ? "foreground" : "")
        )
        Task { @MainActor in
            CrashReportMonitor.shared.appendDeviceRecord(record)
        }
        return record
    }

    private func appendDeviceRecord(_ record: CrashRecord) {
        scanQueue.async { [weak self] in
            var state = Self.loadState()
            guard !state.records.contains(where: { $0.id == record.id }) else { return }
            state.records.append(record)
            state.records = Self.trim(state.records)
            Self.saveState(state)
            Self.publish(state)
            Task { @MainActor [weak self] in
                self?.applyState(state)
            }
        }
    }

    // MARK: Off-MainActor Readers

    nonisolated static func recentSnapshot(limit: Int) -> [CrashRecord] {
        crashSnapshotBox.recent(limit: limit)
    }

    nonisolated static func unacknowledgedSnapshotCount() -> Int {
        crashSnapshotBox.unacknowledgedCount()
    }

    /// Compact block embedded in the status snapshot the phone already polls.
    nonisolated static func statusSummaryPayload(limit: Int = 5) -> [String: Any] {
        let recent = recentSnapshot(limit: limit)
        var payload: [String: Any] = [
            "count": recent.count,
            "unacknowledged": unacknowledgedSnapshotCount(),
            "items": recent.map { $0.compactJSONDictionary() }
        ]
        if let newest = recent.first {
            payload["latestHeadline"] = newest.headline
            payload["latestAtMs"] = newest.occurredAtMs
        }
        return payload
    }

    private nonisolated static func publish(_ state: CrashMonitorState) {
        let acknowledged = Set(state.acknowledgedIds)
        let pending = state.records.filter { !acknowledged.contains($0.id) }.count
        crashSnapshotBox.store(records: state.records, unacknowledged: pending)
    }

    // MARK: Paths

    nonisolated static var diagnosticReportsPath: String {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/DiagnosticReports", isDirectory: true)
            .path
    }

    private nonisolated static var supportDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/AntigravityHUD", isDirectory: true)
    }

    private nonisolated static var stateURL: URL {
        supportDirectory.appendingPathComponent("crash_reports.json")
    }

    private nonisolated static var runningMarkerURL: URL {
        supportDirectory.appendingPathComponent("hud_running_marker.json")
    }

    // MARK: Dirty Exit Marker

    private nonisolated static func currentRunningMarker() -> HUDRunningMarker {
        let info = Bundle.main.infoDictionary ?? [:]
        return HUDRunningMarker(
            pid: ProcessInfo.processInfo.processIdentifier,
            shortVersion: (info["CFBundleShortVersionString"] as? String) ?? "",
            buildVersion: (info["CFBundleVersion"] as? String) ?? "",
            startedAtMs: Int64(Date().timeIntervalSince1970 * 1000),
            bootTimeSec: bootTimeSeconds()
        )
    }

    /// `KERN_BOOTTIME`. Returns 0 when the kernel will not say, which disables the boot check.
    private nonisolated static func bootTimeSeconds() -> Int64 {
        var tv = timeval()
        var size = MemoryLayout<timeval>.stride
        var mib: [Int32] = [CTL_KERN, KERN_BOOTTIME]
        guard sysctl(&mib, 2, &tv, &size, nil, 0) == 0 else { return 0 }
        return Int64(tv.tv_sec)
    }

    /// Boot time can drift by a second or two across sleep and wake, so compare with slack.
    private nonisolated static func isSameBoot(as recorded: Int64) -> Bool {
        let current = bootTimeSeconds()
        if current == 0 || recorded == 0 { return true }
        return abs(current - recorded) <= 5
    }

    private nonisolated static func readPreviousMarker() -> HUDRunningMarker? {
        guard let data = try? Data(contentsOf: runningMarkerURL) else { return nil }
        return try? JSONDecoder().decode(HUDRunningMarker.self, from: data)
    }

    private nonisolated static func writeRunningMarker(_ marker: HUDRunningMarker) {
        try? FileManager.default.createDirectory(at: supportDirectory, withIntermediateDirectories: true)
        guard let data = try? JSONEncoder().encode(marker) else { return }
        try? data.write(to: runningMarkerURL, options: .atomic)
    }

    /// Called on a clean `NSApplication` termination so the next launch stays quiet.
    nonisolated static func clearRunningMarker() {
        try? FileManager.default.removeItem(at: runningMarkerURL)
    }

    private nonisolated static func dirtyExitRecord(for marker: HUDRunningMarker) -> CrashRecord {
        CrashRecord(
            id: "dirty-exit-\(marker.startedAtMs)-\(marker.pid)",
            process: "AntigravityHUD",
            shortVersion: sanitize(marker.shortVersion),
            buildVersion: sanitize(marker.buildVersion),
            bundleID: "com.solotounicorn.AntigravityHUD",
            occurredAtMs: marker.startedAtMs,
            exceptionType: "DIRTY_EXIT",
            signalName: "",
            terminationReason: "previous run ended unexpectedly (no report filed)",
            osVersion: "",
            frames: [],
            reportName: "",
            kind: "dirty_exit",
            device: "mac",
            appState: ""
        )
    }

    // MARK: State I/O

    private nonisolated static func loadState() -> CrashMonitorState {
        guard let data = try? Data(contentsOf: stateURL),
              let decoded = try? JSONDecoder().decode(CrashMonitorState.self, from: data) else {
            return CrashMonitorState()
        }
        return decoded
    }

    private nonisolated static func saveState(_ state: CrashMonitorState) {
        try? FileManager.default.createDirectory(at: supportDirectory, withIntermediateDirectories: true)
        guard let data = try? JSONEncoder().encode(state) else { return }
        try? data.write(to: stateURL, options: .atomic)
    }

    private nonisolated static func trim(_ records: [CrashRecord]) -> [CrashRecord] {
        var unique: [CrashRecord] = []
        var seen = Set<String>()
        for record in records.sorted(by: { $0.occurredAtMs > $1.occurredAtMs }) {
            guard seen.insert(record.id).inserted else { continue }
            unique.append(record)
            if unique.count >= crashMaxRecords { break }
        }
        return unique
    }

    // MARK: Scan

    /// Reads the report directory, parses anything new, and folds in a dirty exit when one is due.
    /// Runs on `scanQueue` only.
    private nonisolated static func mergeScan(
        into state: CrashMonitorState,
        previousMarker: HUDRunningMarker?
    ) -> CrashMonitorState {
        var next = state
        let known = Set(state.records.map(\.id))
        let fm = FileManager.default
        let dir = diagnosticReportsPath
        let names = (try? fm.contentsOfDirectory(atPath: dir)) ?? []
        let formatter = reportDateFormatter()

        for name in names where name.hasSuffix(".ips") {
            guard looksLikeWatchedProcess(fileName: name) else { continue }
            let path = (dir as NSString).appendingPathComponent(name)
            guard let record = parseReport(atPath: path, fileName: name, formatter: formatter) else { continue }
            guard !known.contains(record.id) else { continue }
            next.records.append(record)
        }

        if let previousMarker {
            let alreadyFiled = next.records.contains { record in
                record.process == "AntigravityHUD"
                    && record.kind == "report"
                    && record.occurredAtMs >= previousMarker.startedAtMs
            }
            if !alreadyFiled && isSameBoot(as: previousMarker.bootTimeSec) {
                next.records.append(dirtyExitRecord(for: previousMarker))
            }
        }

        next.records = trim(next.records)
        let liveIds = Set(next.records.map(\.id))
        next.acknowledgedIds = next.acknowledgedIds.filter { liveIds.contains($0) }
        return next
    }

    /// Cheap pre-filter on the file name so we never read reports for unrelated processes.
    /// macOS names them `<Process>-<date>.ips`, sometimes with an `ExcUserFault_` style prefix.
    private nonisolated static func looksLikeWatchedProcess(fileName: String) -> Bool {
        for process in watchedProcessNames where fileName.contains(process) {
            return true
        }
        return false
    }

    nonisolated static func reportDateFormatter() -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SS Z"
        return formatter
    }

    // MARK: Parser

    /// Parses one `.ips`: the JSON header line, then the JSON payload that follows it.
    /// `allowedProcesses` exists so the parser can be exercised against other `.ips` files on the
    /// machine without ever widening what the running HUD actually keeps.
    nonisolated static func parseReport(
        atPath path: String,
        fileName: String,
        formatter: DateFormatter,
        allowedProcesses: Set<String> = watchedProcessNames
    ) -> CrashRecord? {
        guard let data = readReportData(path) else { return nil }
        guard let split = splitHeaderAndPayload(data) else { return nil }
        guard let header = decodeObject(split.header), let payload = decodeObject(split.payload) else {
            return nil
        }

        let process = firstNonEmpty([
            header["app_name"] as? String,
            header["name"] as? String,
            payload["procName"] as? String
        ])
        guard allowedProcesses.contains(process) else { return nil }

        let bundleInfo = payload["bundleInfo"] as? [String: Any] ?? [:]
        let shortVersion = firstNonEmpty([
            header["app_version"] as? String,
            bundleInfo["CFBundleShortVersionString"] as? String
        ])
        let buildVersion = firstNonEmpty([
            header["build_version"] as? String,
            bundleInfo["CFBundleVersion"] as? String
        ])
        let bundleID = firstNonEmpty([
            header["bundleID"] as? String,
            bundleInfo["CFBundleIdentifier"] as? String
        ])

        let exception = payload["exception"] as? [String: Any] ?? [:]
        let termination = payload["termination"] as? [String: Any] ?? [:]
        let incident = firstNonEmpty([
            header["incident_id"] as? String,
            payload["incident"] as? String
        ])

        let occurredAtMs = timestampMs(
            header: header,
            payload: payload,
            path: path,
            formatter: formatter
        )

        return CrashRecord(
            id: incident.isEmpty ? "report-\(fileName)" : incident,
            process: process,
            shortVersion: sanitize(shortVersion),
            buildVersion: sanitize(buildVersion),
            bundleID: sanitize(bundleID),
            occurredAtMs: occurredAtMs,
            exceptionType: sanitize((exception["type"] as? String) ?? ""),
            signalName: sanitize((exception["signal"] as? String) ?? ""),
            terminationReason: formatTermination(termination),
            osVersion: sanitize((header["os_version"] as? String) ?? ""),
            frames: crashedThreadFrames(payload),
            reportName: sanitize(fileName),
            kind: "report",
            device: "mac",
            appState: ""
        )
    }

    private nonisolated static func readReportData(_ path: String) -> Data? {
        try? Data(contentsOf: URL(fileURLWithPath: path), options: [.mappedIfSafe])
    }

    private nonisolated static func decodeObject(_ data: Data) -> [String: Any]? {
        let raw = try? JSONSerialization.jsonObject(with: data, options: [])
        return raw as? [String: Any]
    }

    /// The first line is a compact JSON header. Everything after it is the payload object.
    private nonisolated static func splitHeaderAndPayload(_ data: Data) -> (header: Data, payload: Data)? {
        guard let newline = data.firstIndex(of: 0x0A) else { return nil }
        let header = data.subdata(in: data.startIndex..<newline)
        let payloadStart = data.index(after: newline)
        guard payloadStart < data.endIndex else { return nil }
        return (header, data.subdata(in: payloadStart..<data.endIndex))
    }

    private nonisolated static func firstNonEmpty(_ candidates: [String?]) -> String {
        for candidate in candidates {
            guard let value = candidate?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else {
                continue
            }
            return value
        }
        return ""
    }

    private nonisolated static func timestampMs(
        header: [String: Any],
        payload: [String: Any],
        path: String,
        formatter: DateFormatter
    ) -> Int64 {
        let raw = firstNonEmpty([
            header["timestamp"] as? String,
            payload["captureTime"] as? String
        ])
        if !raw.isEmpty, let parsed = formatter.date(from: raw) {
            return Int64(parsed.timeIntervalSince1970 * 1000)
        }
        let attrs = try? FileManager.default.attributesOfItem(atPath: path)
        if let modified = attrs?[.modificationDate] as? Date {
            return Int64(modified.timeIntervalSince1970 * 1000)
        }
        return 0
    }

    /// `CODESIGNING: Launch Constraint Violation`. The `reasons` array is deliberately dropped:
    /// dyld puts absolute user paths in there.
    private nonisolated static func formatTermination(_ termination: [String: Any]) -> String {
        let namespace = (termination["namespace"] as? String) ?? ""
        let indicator = (termination["indicator"] as? String) ?? ""
        if namespace.isEmpty && indicator.isEmpty { return "" }
        if namespace.isEmpty { return sanitize(indicator) }
        if indicator.isEmpty { return sanitize(namespace) }
        return sanitize("\(namespace): \(indicator)")
    }

    /// Top frames of the thread that triggered, formatted like the Console backtrace.
    private nonisolated static func crashedThreadFrames(_ payload: [String: Any]) -> [String] {
        guard let threads = payload["threads"] as? [[String: Any]], !threads.isEmpty else { return [] }
        let images = payload["usedImages"] as? [[String: Any]] ?? []
        let faultingIndex = payload["faultingThread"] as? Int ?? 0
        let thread: [String: Any]
        if faultingIndex >= 0 && faultingIndex < threads.count {
            thread = threads[faultingIndex]
        } else if let triggered = threads.first(where: { ($0["triggered"] as? Bool) == true }) {
            thread = triggered
        } else {
            thread = threads[0]
        }
        let rawFrames = thread["frames"] as? [[String: Any]] ?? []
        var lines: [String] = []
        for (index, frame) in rawFrames.enumerated() {
            if lines.count >= crashMaxFrames { break }
            lines.append(formatFrame(frame, index: index, images: images))
        }
        return lines
    }

    private nonisolated static func formatFrame(
        _ frame: [String: Any],
        index: Int,
        images: [[String: Any]]
    ) -> String {
        let imageIndex = frame["imageIndex"] as? Int ?? -1
        var imageName = "???"
        if imageIndex >= 0 && imageIndex < images.count {
            let image = images[imageIndex]
            let named = firstNonEmpty([image["name"] as? String])
            if !named.isEmpty {
                imageName = named
            }
        }
        let offset = frame["imageOffset"] as? Int ?? 0
        let symbol = firstNonEmpty([frame["symbol"] as? String])
        let position = String(format: "%-3d", index)
        if symbol.isEmpty {
            return sanitize("\(position) \(imageName)  +\(offset)")
        }
        let symbolOffset = frame["symbolLocation"] as? Int ?? 0
        return sanitize("\(position) \(imageName)  \(symbol) + \(symbolOffset)")
    }

    // MARK: Redaction

    /// Strips the home directory prefix, collapses any other `/Users/<name>` it finds, and caps
    /// the length. Every string that reaches a record goes through this.
    nonisolated static func sanitize(_ raw: String) -> String {
        var text = raw.replacingOccurrences(of: "\n", with: " ")
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        if !home.isEmpty {
            text = text.replacingOccurrences(of: home, with: "~")
        }
        text = collapseUserPaths(in: text)
        if text.count > crashMaxFieldLength {
            text = String(text.prefix(crashMaxFieldLength)) + "..."
        }
        return text.trimmingCharacters(in: .whitespaces)
    }

    private nonisolated static func collapseUserPaths(in text: String) -> String {
        let marker = "/Users/"
        guard text.contains(marker) else { return text }
        var out = ""
        var remainder = Substring(text)
        while let range = remainder.range(of: marker) {
            out += remainder[remainder.startIndex..<range.lowerBound]
            out += "/Users/USER"
            var cursor = range.upperBound
            while cursor < remainder.endIndex, remainder[cursor] != "/", remainder[cursor] != " " {
                cursor = remainder.index(after: cursor)
            }
            remainder = remainder[cursor...]
        }
        out += remainder
        return out
    }
}
