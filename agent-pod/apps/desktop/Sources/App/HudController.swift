import AppKit

/// A panel that is allowed to sit in the menu bar band and never takes the keyboard.
final class HudPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    /// macOS keeps windows under the menu bar unless they say otherwise.
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
}

/// The content of the panel: the strip, and the list that unfolds under it. The pointer is
/// followed across the whole panel, but a click in the empty corner beside the strip is not ours.
final class HudContentView: NSView {
    var onPointerInside: (() -> Void)?
    var onPointerOutside: (() -> Void)?

    let strip = HudStripView()
    let list = HudListView()

    private var tracking: NSTrackingArea?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        list.isHidden = true
        addSubview(list)
        addSubview(strip)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("HudContentView is created in code")
    }

    override var isFlipped: Bool { false }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: nil)
        let inside = strip.frame.contains(local) || (!list.isHidden && list.frame.contains(local))
        return inside ? super.hitTest(point) : nil
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
            owner: self
        )
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) { onPointerInside?() }
    override func mouseMoved(with event: NSEvent) { onPointerInside?() }
    override func mouseExited(with event: NSEvent) { onPointerOutside?() }
}

/// The status widget: a small strip in the menu bar band that counts running, waiting, failed and
/// finished sessions, and unfolds the list of them when the pointer rests on it. Clicking a
/// counter opens the sessions behind it one after another; the strip can be dragged along the band.
@MainActor
final class HudController {
    /// The Pod mark was clicked, or a counter nothing stands behind.
    var onOpen: (() -> Void)?
    var onSelectSession: ((String) -> Void)?
    /// The widget was turned off from its own menu, so the menus can follow.
    var onPreferencesChange: (() -> Void)?
    var onCopyPairingLink: (() -> Void)?
    var onQuit: (() -> Void)?

    private let panel: HudPanel
    private let content = HudContentView()
    private let store: HudStore
    private var preferences: HudPreferences

    private var summary = AttentionSummary()
    private var isReachable = false
    private var isExpanded = false
    private var isDragging = false
    /// Which session of a status the next click on its counter opens.
    private var cycle: [HudStatus: Int] = [:]

    private var hoverWork: DispatchWorkItem?
    private var watchdog: Timer?

    var isVisible: Bool { preferences.isVisible }

    init(store: HudStore = UserDefaults.standard) {
        self.store = store
        preferences = HudPreferences.read(from: store)
        panel = HudPanel(
            contentRect: NSRect(x: 0, y: 0, width: 120, height: HudPlacement.stripHeight),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.isMovableByWindowBackground = false
        panel.animationBehavior = .none
        panel.appearance = NSAppearance(named: .darkAqua)
        // One layer above the menu bar, which still leaves menus and their windows on top.
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .stationary]
        panel.contentView = content
        // Out of the accessibility tree: window managers move every window they are told about,
        // and this one has to stay in the menu bar band. The menu bar item carries the same
        // sessions and stays reachable for VoiceOver.
        panel.setAccessibilityElement(false)

        content.onPointerInside = { [weak self] in self?.pointerCameIn() }
        content.onPointerOutside = { [weak self] in self?.pointerWentOut() }
        content.strip.onClick = { [weak self] status in self?.clicked(status) }
        content.strip.onMove = { [weak self] centerX in self?.drag(to: centerX) }
        content.strip.onMoveEnded = { [weak self] in self?.dragEnded() }
        content.strip.onContextMenu = { [weak self] event in self?.showMenu(for: event) }
        content.list.onSelect = { [weak self] id in self?.selected(id) }

        let workspace = NSWorkspace.shared.notificationCenter
        workspace.addObserver(self, selector: #selector(screenChanged), name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
        workspace.addObserver(self, selector: #selector(screenChanged), name: NSWorkspace.didActivateApplicationNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(screenChanged), name: NSApplication.didChangeScreenParametersNotification, object: nil)

        content.strip.show(summary: summary, isReachable: false)
        // A list the user pinned open comes back open.
        isExpanded = preferences.isPinned
        refresh()
    }

    // MARK: - Content

    func update(summary: AttentionSummary, isReachable: Bool) {
        guard summary != self.summary || isReachable != self.isReachable else { return }
        self.summary = summary
        self.isReachable = isReachable
        content.strip.show(summary: summary, isReachable: isReachable)
        content.strip.toolTip = HudController.description(summary: summary, isReachable: isReachable)
        content.strip.setAccessibilityLabel(content.strip.toolTip)
        refresh()
    }

    /// The same sentence the menu bar item shows.
    static func description(summary: AttentionSummary, isReachable: Bool) -> String {
        guard isReachable else { return "\(ProductName.display) is not running" }
        guard !summary.isQuiet else { return "\(ProductName.display): nothing needs you" }
        var parts: [String] = []
        if !summary.waiting.isEmpty { parts.append("\(summary.waiting.count) waiting for you") }
        if !summary.failed.isEmpty { parts.append("\(summary.failed.count) failed") }
        if !summary.running.isEmpty { parts.append("\(summary.running.count) running") }
        if !summary.finished.isEmpty { parts.append("\(summary.finished.count) finished") }
        return "\(ProductName.display): \(parts.joined(separator: ", "))"
    }

    // MARK: - Visibility

    func setVisible(_ visible: Bool) {
        guard visible != preferences.isVisible else { return }
        preferences.isVisible = visible
        preferences.write(to: store)
        if !visible { collapse() }
        refresh()
        onPreferencesChange?()
    }

    func toggleVisible() {
        setVisible(!preferences.isVisible)
    }

    /// Places the panel and decides whether it can be seen right now.
    func refresh() {
        guard preferences.isVisible, !HudController.isFullScreenWindowInFront() else {
            if panel.isVisible { panel.orderOut(nil) }
            return
        }
        relayout()
        panel.orderFrontRegardless()
    }

    /// One log line that says where the widget ended up, next to the one for the menu bar item.
    func logPlacement() {
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard let self else { return }
            guard self.preferences.isVisible else {
                Log.info("Status widget: turned off")
                return
            }
            let frame = self.panel.frame
            let band = self.targetScreen().map { Int(HudScreen($0).bandHeight) } ?? 0
            Log.info(
                "Status widget: visible \(self.panel.isVisible ? "yes" : "no"), "
                    + "\(self.preferences.edge.rawValue) "
                    + "at \(Int(frame.minX)),\(Int(frame.minY)) \(Int(frame.width))x\(Int(frame.height)), "
                    + "menu bar band \(band)pt"
            )
        }
    }

    @objc private func screenChanged() {
        // A pinned list stays open while apps and spaces come and go.
        if !preferences.isPinned { collapse() }
        refresh()
    }

    /// A window that covers a whole screen is in front, so the menu bar band is not ours.
    private static func isFullScreenWindowInFront() -> Bool {
        guard let front = NSWorkspace.shared.frontmostApplication else { return false }
        guard let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return false
        }
        let height = NSScreen.screens.first?.frame.height ?? 0
        let screens = NSScreen.screens.map { screen in
            // Core Graphics counts from the top left of the first screen.
            CGRect(x: screen.frame.minX, y: height - screen.frame.maxY, width: screen.frame.width, height: screen.frame.height)
        }
        for window in windows {
            guard let pid = window[kCGWindowOwnerPID as String] as? pid_t, pid == front.processIdentifier else { continue }
            guard let layer = window[kCGWindowLayer as String] as? Int, layer == 0 else { continue }
            guard let description = window[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: description) else { continue }
            for screen in screens where bounds.intersection(screen).insetBy(dx: -2, dy: -2).contains(screen) {
                return true
            }
        }
        return false
    }

    // MARK: - Placement

    private func relayout() {
        guard let screen = targetScreen() else { return }
        let metrics = HudScreen(screen)
        let width = content.strip.measuredWidth
        let edge = preferences.edge
        let centerX = preferences.centerX.map { CGFloat($0) }
            ?? HudPlacement.defaultCenterX(width: width, edge: edge, on: metrics)
        let strip = HudPlacement.stripFrame(width: width, centerX: centerX, edge: edge, on: metrics)

        var frame = strip
        var list = CGRect.zero
        if isExpanded {
            let room = HudPlacement.room(from: strip, edge: edge, on: metrics)
            let wanted = content.list.show(summary: summary, isReachable: isReachable, maxHeight: room)
            list = HudPlacement.listFrame(from: strip, width: HudListView.width, height: wanted, edge: edge, on: metrics)
            frame = strip.union(list)
        }

        if panel.frame != frame {
            panel.setFrame(frame, display: true)
        }
        content.strip.frame = NSRect(
            x: strip.minX - frame.minX,
            y: strip.minY - frame.minY,
            width: strip.width,
            height: strip.height
        )
        content.list.isHidden = !isExpanded
        if isExpanded {
            content.list.frame = NSRect(x: list.minX - frame.minX, y: list.minY - frame.minY, width: list.width, height: list.height)
        }
    }

    /// The screen the strip was dragged to, or the one the user is working on.
    private func targetScreen() -> NSScreen? {
        if let centerX = preferences.centerX.map({ CGFloat($0) }),
           let match = NSScreen.screens.first(where: { $0.frame.minX <= centerX && centerX <= $0.frame.maxX }) {
            return match
        }
        return NSScreen.main ?? NSScreen.screens.first
    }

    // MARK: - The list

    private func expand() {
        guard !isExpanded, preferences.isVisible else { return }
        isExpanded = true
        relayout()
        startWatchdog()
    }

    private func collapse() {
        hoverWork?.cancel()
        hoverWork = nil
        watchdog?.invalidate()
        watchdog = nil
        guard isExpanded else { return }
        isExpanded = false
        relayout()
    }

    private func pointerCameIn() {
        guard !isExpanded, hoverWork == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.hoverWork = nil
            guard self.isPointerInside(padding: 6) else { return }
            self.expand()
        }
        hoverWork = work
        // A short wait, so the pointer can cross the strip on its way to the menu bar.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12, execute: work)
    }

    private func pointerWentOut() {
        hoverWork?.cancel()
        hoverWork = nil
        guard isExpanded, !preferences.isPinned, !isDragging else { return }
        collapse()
    }

    /// A non-activating panel can miss the pointer leaving it, so while the list is open its
    /// place is checked four times a second.
    private func startWatchdog() {
        watchdog?.invalidate()
        watchdog = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.isExpanded, !self.preferences.isPinned, !self.isDragging else { return }
                if !self.isPointerInside(padding: 6) { self.collapse() }
            }
        }
    }

    private func isPointerInside(padding: CGFloat) -> Bool {
        panel.frame.insetBy(dx: -padding, dy: -padding).contains(NSEvent.mouseLocation)
    }

    // MARK: - Actions

    private func clicked(_ status: HudStatus?) {
        guard let status else {
            onOpen?()
            return
        }
        let rows = summary.rows(status)
        guard !rows.isEmpty else {
            onOpen?()
            return
        }
        // Clicking the same counter again walks through the sessions behind it. The list keeps
        // changing underneath, so the place in it is only ever a starting point.
        let next = ((cycle[status] ?? -1) + 1) % rows.count
        cycle[status] = next
        onSelectSession?(rows[next].id)
    }

    private func selected(_ id: String) {
        if !preferences.isPinned { collapse() }
        onSelectSession?(id)
    }

    private func drag(to centerX: CGFloat) {
        isDragging = true
        collapse()
        preferences.centers[preferences.edge] = Double(centerX)
        relayout()
    }

    private func dragEnded() {
        isDragging = false
        // Keep the place the strip actually took, not the one the pointer asked for.
        preferences.centers[preferences.edge] = Double(panel.frame.midX.rounded())
        preferences.write(to: store)
    }

    private func showMenu(for event: NSEvent) {
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.addItem(item("Open \(ProductName.display)", #selector(openPod(_:))))
        menu.addItem(.separator())
        let place = NSMenu()
        for edge in HudEdge.allCases {
            let entry = item(edge.title, #selector(moveToEdge(_:)))
            entry.representedObject = edge.rawValue
            entry.state = preferences.edge == edge ? .on : .off
            place.addItem(entry)
        }
        let placeHolder = NSMenuItem(title: "Place", action: nil, keyEquivalent: "")
        placeHolder.submenu = place
        menu.addItem(placeHolder)
        let pin = item("Keep the list open", #selector(togglePinned(_:)))
        pin.state = preferences.isPinned ? .on : .off
        menu.addItem(pin)
        let reset = item("Put the widget back", #selector(resetPlace(_:)))
        reset.isEnabled = preferences.centerX != nil
        menu.addItem(reset)
        menu.addItem(.separator())
        let pairing = item("Copy phone pairing link", #selector(copyPairingLink(_:)))
        pairing.isEnabled = isReachable
        menu.addItem(pairing)
        menu.addItem(.separator())
        menu.addItem(item("Hide the widget", #selector(hideWidget(_:))))
        menu.addItem(item("Quit \(ProductName.display)", #selector(quit(_:))))
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: -4), in: content.strip)
    }

    private func item(_ title: String, _ selector: Selector) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: selector, keyEquivalent: "")
        item.target = self
        return item
    }

    @objc private func openPod(_ sender: Any?) {
        onOpen?()
    }

    @objc private func togglePinned(_ sender: Any?) {
        preferences.isPinned.toggle()
        preferences.write(to: store)
        if preferences.isPinned {
            expand()
        } else {
            collapse()
        }
    }

    @objc private func moveToEdge(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let edge = HudEdge(rawValue: raw), edge != preferences.edge else {
            return
        }
        preferences.edge = edge
        preferences.write(to: store)
        relayout()
    }

    @objc private func resetPlace(_ sender: Any?) {
        preferences.centers[preferences.edge] = nil
        preferences.write(to: store)
        relayout()
    }

    @objc private func hideWidget(_ sender: Any?) {
        setVisible(false)
    }

    @objc private func copyPairingLink(_ sender: Any?) {
        onCopyPairingLink?()
    }

    @objc private func quit(_ sender: Any?) {
        onQuit?()
    }
}

extension HudScreen {
    init(_ screen: NSScreen) {
        self.init(
            frame: screen.frame,
            visibleTop: screen.visibleFrame.maxY,
            visibleBottom: screen.visibleFrame.minY,
            notchLeft: screen.auxiliaryTopLeftArea?.maxX,
            notchRight: screen.auxiliaryTopRightArea?.minX
        )
    }
}
