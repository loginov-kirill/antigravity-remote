import AppKit
import SwiftUI
import Combine

final class FloatingHUDPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    /// Allow the panel to sit inside the top 38pt MacBook Notch / Menu Bar band above `visibleFrame.maxY`.
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        return frameRect
    }
}

class FirstMouseHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        return true
    }
}

final class HoverTrackingHostingView<Content: View>: FirstMouseHostingView<Content> {
    var onPointerActive: (() -> Void)?
    var onPointerExited: (() -> Void)?
    private var trackingAreaRef: NSTrackingArea?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingAreaRef {
            removeTrackingArea(existing)
        }
        let options: NSTrackingArea.Options = [
            .mouseEnteredAndExited,
            .mouseMoved,
            .activeAlways,
            .inVisibleRect
        ]
        let area = NSTrackingArea(rect: .zero, options: options, owner: self, userInfo: nil)
        addTrackingArea(area)
        trackingAreaRef = area
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        onPointerActive?()
    }

    override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        onPointerActive?()
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        onPointerExited?()
    }
}

@MainActor
final class HUDInteractionState: ObservableObject {
    @Published var isHoverExpanded: Bool = false
    @Published var topHorizontalAlignment: HorizontalAlignment = .trailing
    @Published var topStripHeight: CGFloat = 25

    func isDrawerExpanded(settings: HUDSettings) -> Bool {
        if settings.dockPosition.isDocked {
            return isHoverExpanded || settings.isDrawerPinnedOpen
        }
        return !settings.isCollapsedToPill
    }
}

@MainActor
final class HUDPanelController {
    private let panel: FloatingHUDPanel
    private let interaction = HUDInteractionState()
    private var hostingView: HoverTrackingHostingView<HUDRootView>!
    private var cancellables = Set<AnyCancellable>()
    private var isProgrammaticFrameUpdate = false
    private var isComposingInline = false

    private var hoverOpenWorkItem: DispatchWorkItem?
    private var hoverWatchdogTimer: Timer?
    private var pointerOutsideSince: Date?
    private var suppressHoverOpenUntil: Date = .distantPast
    private var isMenuTrackingActive = false

    init(monitor: AntigravityMonitor, settings: HUDSettings) {
        let style: NSWindow.StyleMask = [.borderless, .nonactivatingPanel]
        self.panel = FloatingHUDPanel(
            contentRect: NSRect(x: 0, y: 0, width: 160, height: 32),
            styleMask: style,
            backing: .buffered,
            defer: false
        )

        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.isMovableByWindowBackground = false
        panel.ignoresMouseEvents = settings.isClickThrough

        let rootView = HUDRootView(
            monitor: monitor,
            settings: settings,
            interaction: interaction,
            onLayoutChanged: { [weak self] in
                self?.recalculateSizeAndPosition()
            },
            onRequestKeyboardFocus: { [weak self] in
                self?.focusPanelForTyping()
            },
            onComposingStateChanged: { [weak self] composing in
                guard let self else { return }
                self.isComposingInline = composing
                if composing {
                    self.pointerOutsideSince = nil
                }
                self.updateVisibilityAndPosition()
            },
            onCollapseHoverAfterAction: { [weak self] in
                self?.collapseHoverImmediately(suppressFor: 0.50)
            },
            onDockDragLocation: { [weak self] screenPoint in
                self?.handleDockDrag(at: screenPoint)
            }
        )

        let hv = HoverTrackingHostingView(rootView: rootView)
        hv.sizingOptions = [.intrinsicContentSize]
        hv.onPointerActive = { [weak self] in
            self?.handlePointerEnteredOrMoved()
        }
        hv.onPointerExited = { [weak self] in
            self?.handlePointerExited()
        }
        self.hostingView = hv
        panel.contentView = hv

        applyWindowLevel()
        bindState(monitor: monitor, settings: settings)
        observeWindowNotifications()
        updateVisibilityAndPosition()
    }

    func resetPositionToTopRight() {
        let settings = HUDSettings.shared
        settings.savedTopRightX = nil
        settings.savedTopRightY = nil
        settings.clearAllDockOffsets()
        recalculateSizeAndPosition()
    }

    func focusPanelForTyping() {
        guard !HUDSettings.shared.isClickThrough else { return }
        panel.orderFrontRegardless()
        panel.makeKey()
    }

    func collapseHoverImmediately(suppressFor seconds: TimeInterval = 0.45) {
        hoverOpenWorkItem?.cancel()
        hoverOpenWorkItem = nil
        pointerOutsideSince = nil
        suppressHoverOpenUntil = Date().addingTimeInterval(seconds)
        stopHoverWatchdog()
        if interaction.isHoverExpanded {
            interaction.isHoverExpanded = false
            if panel.isKeyWindow {
                panel.resignKey()
            }
            recalculateSizeAndPosition()
        }
    }

    // MARK: - Hover Auto-Expand & Auto-Collapse Engine

    private func handlePointerEnteredOrMoved() {
        let settings = HUDSettings.shared
        guard settings.dockPosition.isDocked,
              settings.expandDockedOnHover,
              !settings.isClickThrough else {
            return
        }

        pointerOutsideSince = nil

        if interaction.isHoverExpanded || settings.isDrawerPinnedOpen {
            return
        }

        if Date() < suppressHoverOpenUntil {
            return
        }

        guard hoverOpenWorkItem == nil else { return }

        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.hoverOpenWorkItem = nil
            let s = HUDSettings.shared
            guard s.dockPosition.isDocked,
                  s.expandDockedOnHover,
                  !s.isClickThrough,
                  self.panel.isVisible,
                  Date() >= self.suppressHoverOpenUntil,
                  self.isMouseInsidePanelBounds(padding: 6) else {
                return
            }
            self.interaction.isHoverExpanded = true
            self.recalculateSizeAndPosition()
            self.startHoverWatchdogIfNeeded()
        }
        hoverOpenWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.11, execute: work)
    }

    private func handlePointerExited() {
        hoverOpenWorkItem?.cancel()
        hoverOpenWorkItem = nil
        if interaction.isHoverExpanded {
            startHoverWatchdogIfNeeded()
        }
    }

    private func startHoverWatchdogIfNeeded() {
        guard hoverWatchdogTimer == nil else { return }
        let timer = Timer(timeInterval: 0.12, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.evaluateHoverWatchdogTick()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        hoverWatchdogTimer = timer
    }

    private func stopHoverWatchdog() {
        hoverWatchdogTimer?.invalidate()
        hoverWatchdogTimer = nil
    }

    private func isMouseInsidePanelBounds(padding: CGFloat) -> Bool {
        guard panel.isVisible else { return false }
        let mouse = NSEvent.mouseLocation
        return panel.frame.insetBy(dx: -padding, dy: -padding).contains(mouse)
    }

    private func hasActivePopupOrMenu() -> Bool {
        if isMenuTrackingActive || panel.attachedSheet != nil {
            return true
        }
        for win in NSApp.windows where win != panel && win.isVisible {
            if win.level.rawValue >= NSWindow.Level.popUpMenu.rawValue {
                return true
            }
        }
        return false
    }

    private func evaluateHoverWatchdogTick() {
        let settings = HUDSettings.shared
        guard settings.dockPosition.isDocked, interaction.isHoverExpanded else {
            pointerOutsideSince = nil
            stopHoverWatchdog()
            return
        }

        if settings.isDrawerPinnedOpen || isComposingInline || hasActivePopupOrMenu() {
            pointerOutsideSince = nil
            return
        }

        if isMouseInsidePanelBounds(padding: 10) {
            pointerOutsideSince = nil
            return
        }

        let now = Date()
        if let since = pointerOutsideSince {
            if now.timeIntervalSince(since) >= 0.22 {
                pointerOutsideSince = nil
                stopHoverWatchdog()
                interaction.isHoverExpanded = false
                if panel.isKeyWindow {
                    panel.resignKey()
                }
                recalculateSizeAndPosition()
            }
        } else {
            pointerOutsideSince = now
        }
    }

    // MARK: - Magnetic 4-Edge Drag & 1D Edge Sliding

    private func handleDockDrag(at mousePoint: NSPoint) {
        let settings = HUDSettings.shared
        guard settings.dockPosition.isDocked else { return }
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(mousePoint) }) ?? targetScreen() else {
            return
        }

        let frame = screen.frame
        let visible = screen.visibleFrame

        // Magnetic edge switching when dragged close to another screen edge
        let topSnapThreshold = visible.maxY - 24
        let bottomSnapThreshold = visible.minY + 46
        let leftSnapThreshold = frame.minX + 48
        let rightSnapThreshold = frame.maxX - 48

        var activeDock = settings.dockPosition
        if mousePoint.y >= topSnapThreshold {
            activeDock = .top
        } else if mousePoint.y <= bottomSnapThreshold {
            activeDock = .bottom
        } else if mousePoint.x <= leftSnapThreshold {
            activeDock = .left
        } else if mousePoint.x >= rightSnapThreshold {
            activeDock = .right
        }

        if activeDock != settings.dockPosition {
            settings.dockPosition = activeDock
        }

        switch activeDock {
        case .top:
            let clampedX = min(max(mousePoint.x, frame.minX + 74), frame.maxX - 74)
            settings.setDockEdgeOffset(Double(clampedX), for: .top)
        case .bottom:
            let clampedX = min(max(mousePoint.x, visible.minX + 80), visible.maxX - 80)
            settings.setDockEdgeOffset(Double(clampedX), for: .bottom)
        case .left, .right:
            let clampedTopY = min(max(mousePoint.y + 36, visible.minY + 110), visible.maxY - 8)
            settings.setDockEdgeOffset(Double(clampedTopY), for: activeDock)
        case .floating:
            break
        }

        recalculateSizeAndPosition()
    }

    // MARK: - Window Level & Fullscreen Handling

    private func applyWindowLevel(didJustUnpin: Bool = false) {
        let settings = HUDSettings.shared
        let isDocked = settings.dockPosition.isDocked
        let pinned = isDocked ? true : settings.isPinnedOnTop

        panel.isFloatingPanel = pinned
        if isDocked {
            // Layer 26 (`statusBar + 1`) renders cleanly inside the top 38pt menu-bar/Notch band while keeping macOS popUpMenus (101) above
            panel.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .stationary]
        } else {
            panel.level = pinned ? .statusBar : .normal
            panel.collectionBehavior = pinned
                ? [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
                : [.ignoresCycle, .fullScreenNone]
        }

        if pinned {
            if panel.isVisible {
                panel.orderFrontRegardless()
            } else {
                updateVisibilityAndPosition()
            }
        } else if didJustUnpin && panel.isVisible {
            if let screen = targetScreen(), isFullscreenWindowActive(on: screen) {
                panel.orderOut(nil)
            } else {
                panel.orderBack(nil)
            }
        }
    }

    private func isFullscreenWindowActive(on screen: NSScreen) -> Bool {
        guard let frontApp = NSWorkspace.shared.frontmostApplication else { return false }
        let frontPID = frontApp.processIdentifier
        if frontPID == ProcessInfo.processInfo.processIdentifier { return false }
        if frontApp.bundleIdentifier == "com.apple.finder" || frontApp.bundleIdentifier == "com.apple.dock" {
            return false
        }

        let screenFrame = screen.frame
        let primaryHeight = NSScreen.screens.first?.frame.height ?? screenFrame.height
        let screenCGFrame = CGRect(
            x: screenFrame.minX,
            y: primaryHeight - screenFrame.maxY,
            width: screenFrame.width,
            height: screenFrame.height
        )

        guard let infoList = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return false
        }

        for win in infoList {
            guard let pid = win[kCGWindowOwnerPID as String] as? pid_t, pid == frontPID else { continue }
            guard let layer = win[kCGWindowLayer as String] as? Int, layer >= 0 else { continue }
            guard let boundsDict = win[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsDict) else { continue }

            let intersection = bounds.intersection(screenCGFrame)
            if intersection.width >= screenCGFrame.width - 2 && intersection.height >= screenCGFrame.height - 2 {
                return true
            }
        }
        return false
    }

    func updateVisibilityAndPosition() {
        let settings = HUDSettings.shared
        let monitor = AntigravityMonitor.shared

        panel.ignoresMouseEvents = settings.isClickThrough

        guard let screen = targetScreen() else {
            if panel.isVisible {
                panel.orderOut(nil)
            }
            return
        }

        let hiddenByFullscreen = !settings.isPinnedOnTop && !settings.dockPosition.isDocked && isFullscreenWindowActive(on: screen)
        let isClaudeMode = settings.isClaudeCodeMode
        let hasCloudItems = !isClaudeMode && settings.showCloudAgentsInHUD && !CloudFleetMonitor.shared.activeItems.isEmpty
        let hasProviderItems = isClaudeMode ? !ClaudeCodeMonitor.shared.items.isEmpty : !monitor.items.isEmpty
        let shouldShow = settings.isHUDVisible
            && !hiddenByFullscreen
            && (hasProviderItems || hasCloudItems || settings.alwaysShowWhenIdle || isComposingInline || settings.isDrawerPinnedOpen)
        if shouldShow {
            recalculateSizeAndPosition()
            panel.alphaValue = 1.0
            if !panel.isVisible {
                if settings.dockPosition.isDocked || settings.isPinnedOnTop {
                    panel.orderFrontRegardless()
                } else {
                    panel.orderBack(nil)
                }
            }
        } else {
            collapseHoverImmediately(suppressFor: 0)
            if panel.isVisible {
                panel.orderOut(nil)
            }
        }
    }

    func recalculateSizeAndPosition() {
        guard let hostingView, let screen = targetScreen() else { return }
        let settings = HUDSettings.shared
        let frame = screen.frame
        let visible = screen.visibleFrame

        // Keep top strip height proportional to the active display's menu bar (24pt on 38pt Notch bar, 22pt on 24pt menu bar)
        let menuBarHeight = max(0, frame.maxY - visible.maxY)
        let desiredStripH: CGFloat = menuBarHeight >= 30 ? 24 : 22
        if abs(interaction.topStripHeight - desiredStripH) > 0.5 {
            interaction.topStripHeight = desiredStripH
        }

        if settings.dockPosition == .top {
            let desiredAlignment = computeTopAlignment(on: screen, savedCenterX: settings.dockEdgeOffset(for: .top).map { CGFloat($0) })
            if interaction.topHorizontalAlignment != desiredAlignment {
                interaction.topHorizontalAlignment = desiredAlignment
            }
        }

        hostingView.layoutSubtreeIfNeeded()
        let fitting = hostingView.fittingSize

        let maxAllowedHeight: CGFloat = settings.dockPosition == .top
            ? max(120, frame.height - max(8, visible.minY - frame.minY) - 8)
            : max(120, visible.height - 12)
        let width = max(28, ceil(fitting.width))
        let height = min(max(24, ceil(fitting.height)), maxAllowedHeight)

        let targetFrame: NSRect
        switch settings.dockPosition {
        case .top:
            targetFrame = computeTopDockedFrame(screen: screen, width: width, height: height, menuBarHeight: menuBarHeight)
        case .bottom:
            targetFrame = computeBottomDockedFrame(screen: screen, width: width, height: height)
        case .left:
            targetFrame = computeSideDockedFrame(screen: screen, width: width, height: height, isLeft: true)
        case .right:
            targetFrame = computeSideDockedFrame(screen: screen, width: width, height: height, isLeft: false)
        case .floating:
            targetFrame = computeFloatingFrame(screen: screen, width: max(120, width), height: max(36, height))
        }

        if panel.frame != targetFrame {
            isProgrammaticFrameUpdate = true
            panel.setFrame(targetFrame, display: true, animate: false)
            isProgrammaticFrameUpdate = false
        }
    }

    // MARK: - Per-Edge Frame Geometry (Pixel-Locked Strip Coordinates)

    private func computeTopAlignment(on screen: NSScreen, savedCenterX: CGFloat?) -> HorizontalAlignment {
        let hasNotch = screen.safeAreaInsets.top > 0 || screen.auxiliaryTopLeftArea != nil
        if let cx = savedCenterX {
            if hasNotch {
                return cx <= screen.frame.midX ? .trailing : .leading
            }
            if cx < screen.frame.minX + 200 { return .leading }
            if cx > screen.frame.maxX - 200 { return .trailing }
            return .center
        }
        return hasNotch ? .trailing : .center
    }

    private func computeTopDockedFrame(screen: NSScreen, width: CGFloat, height: CGFloat, menuBarHeight: CGFloat) -> NSRect {
        let frame = screen.frame
        let visible = screen.visibleFrame
        let stripH = interaction.topStripHeight

        // Match macOS native Menu Bar optical baseline (`frame.maxY - 18.75pt` on 38pt notched displays, `frame.maxY - 12pt` on 24pt displays)
        let anchorMaxY: CGFloat
        if menuBarHeight >= 30 {
            let opticalCenterY = frame.maxY - 19.0
            anchorMaxY = round(opticalCenterY + (stripH / 2.0)) // frame.maxY - 7 for 24pt strip
        } else if menuBarHeight >= 22 {
            let opticalCenterY = visible.maxY + (menuBarHeight / 2.0)
            anchorMaxY = min(frame.maxY - 1, round(opticalCenterY + (stripH / 2.0)))
        } else {
            anchorMaxY = frame.maxY - 3
        }

        let auxLeft = screen.auxiliaryTopLeftArea
        let auxRight = screen.auxiliaryTopRightArea
        let hasNotch = (screen.safeAreaInsets.top > 0) || (auxLeft != nil && auxRight != nil)
        let savedX = HUDSettings.shared.dockEdgeOffset(for: .top).map { CGFloat($0) }

        var originX: CGFloat
        if let cx = savedX {
            if hasNotch {
                let notchLeft = auxLeft?.maxX ?? (frame.midX - 110)
                let notchRight = auxRight?.minX ?? (frame.midX + 110)
                if cx <= frame.midX {
                    // Anchor right edge (`maxX`), clamped safely to the left of the physical Notch
                    let approxStripHalfW: CGFloat = 68
                    let desiredMaxX = min(notchLeft - 8, max(frame.minX + 140, cx + approxStripHalfW))
                    originX = desiredMaxX - width
                } else {
                    // Anchor left edge (`minX`), clamped safely to the right of the physical Notch
                    let approxStripHalfW: CGFloat = 68
                    let desiredMinX = max(notchRight + 8, min(frame.maxX - 150, cx - approxStripHalfW))
                    originX = desiredMinX
                }
            } else {
                switch interaction.topHorizontalAlignment {
                case .leading:
                    originX = max(frame.minX + 8, cx - 68)
                case .trailing:
                    originX = min(frame.maxX - 8, cx + 68) - width
                default:
                    originX = cx - (width / 2.0)
                }
            }
        } else if hasNotch {
            // Default on Notched MacBook: tucked cleanly right beside the left edge of the Notch (100% visible, 0 menu/icon overlap)
            let notchLeft = auxLeft?.maxX ?? (frame.midX - 110)
            let anchorRightX = notchLeft - 10
            originX = anchorRightX - width
        } else {
            // Default on non-notched external monitor: centered in the empty middle of the menu bar
            originX = frame.midX - (width / 2.0)
        }

        originX = min(max(frame.minX + 6, originX), frame.maxX - width - 6)
        let originY = max(visible.minY + 6, anchorMaxY - height)
        return NSRect(x: round(originX), y: round(originY), width: width, height: height)
    }

    private func computeBottomDockedFrame(screen: NSScreen, width: CGFloat, height: CGFloat) -> NSRect {
        let visible = screen.visibleFrame
        let savedX = HUDSettings.shared.dockEdgeOffset(for: .bottom).map { CGFloat($0) }
        let centerX = savedX ?? visible.midX
        var originX = centerX - (width / 2.0)
        originX = min(max(visible.minX + 6, originX), visible.maxX - width - 6)
        let originY = visible.minY + 4
        return NSRect(x: round(originX), y: round(originY), width: width, height: height)
    }

    private func computeSideDockedFrame(screen: NSScreen, width: CGFloat, height: CGFloat, isLeft: Bool) -> NSRect {
        let frame = screen.frame
        let visible = screen.visibleFrame
        let pos: HUDDockPosition = isLeft ? .left : .right
        let defaultTopY = min(visible.maxY - 18, round(visible.midY + 140))
        let savedTopY = HUDSettings.shared.dockEdgeOffset(for: pos).map { CGFloat($0) } ?? defaultTopY
        let clampedTopY = min(max(visible.minY + 108, savedTopY), visible.maxY - 6)
        var originY = clampedTopY - height
        if originY < visible.minY + 6 {
            originY = visible.minY + 6
        }
        let originX: CGFloat = isLeft ? frame.minX : (frame.maxX - width)
        return NSRect(x: round(originX), y: round(originY), width: width, height: height)
    }

    private func computeFloatingFrame(screen: NSScreen, width: CGFloat, height: CGFloat) -> NSRect {
        let visible = screen.visibleFrame
        let defaultTopRightX = visible.maxX - 8
        let defaultTopRightY = visible.maxY - 6

        let settings = HUDSettings.shared
        var anchorMaxX = settings.savedTopRightX.map { CGFloat($0) } ?? defaultTopRightX
        var anchorMaxY = settings.savedTopRightY.map { CGFloat($0) } ?? defaultTopRightY

        let allScreensUnion = NSScreen.screens.reduce(NSRect.null) { $0.union($1.visibleFrame) }
        if !allScreensUnion.isNull && !allScreensUnion.insetBy(dx: -40, dy: -40).contains(NSPoint(x: anchorMaxX - 20, y: anchorMaxY - 20)) {
            anchorMaxX = defaultTopRightX
            anchorMaxY = defaultTopRightY
        }

        var originX = anchorMaxX - width
        var originY = anchorMaxY - height

        if originY < visible.minY + 6 {
            originY = visible.minY + 6
        }
        if !allScreensUnion.isNull && originX < allScreensUnion.minX + 6 {
            originX = allScreensUnion.minX + 6
        }

        return NSRect(x: round(originX), y: round(originY), width: width, height: height)
    }

    private func targetScreen() -> NSScreen? {
        let settings = HUDSettings.shared
        if settings.dockPosition == .floating,
           let savedX = settings.savedTopRightX,
           let savedY = settings.savedTopRightY {
            let pt = NSPoint(x: savedX - 20, y: savedY - 20)
            if let match = NSScreen.screens.first(where: { $0.frame.contains(pt) }) {
                return match
            }
        }
        if settings.dockPosition == .top || settings.dockPosition == .bottom,
           let savedX = settings.dockEdgeOffset(for: settings.dockPosition) {
            if let match = NSScreen.screens.first(where: { $0.frame.minX <= CGFloat(savedX) && CGFloat(savedX) <= $0.frame.maxX }) {
                return match
            }
        }
        return NSScreen.main ?? NSScreen.screens.first
    }

    private func bindState(monitor: AntigravityMonitor, settings: HUDSettings) {
        monitor.$items
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.updateVisibilityAndPosition()
            }
            .store(in: &cancellables)

        CloudFleetMonitor.shared.$activeItems
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.updateVisibilityAndPosition()
            }
            .store(in: &cancellables)

        ClaudeCodeMonitor.shared.$items
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.updateVisibilityAndPosition()
            }
            .store(in: &cancellables)

        settings.$agentProvider
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                DispatchQueue.main.async { self?.updateVisibilityAndPosition() }
            }
            .store(in: &cancellables)

        CloudFleetMonitor.shared.$recentItems
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.recalculateSizeAndPosition()
            }
            .store(in: &cancellables)

        QuotaBurnMonitor.shared.$primaryBucket
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.recalculateSizeAndPosition()
            }
            .store(in: &cancellables)

        Publishers.MergeMany(
            settings.$isHUDVisible.map { _ in () }.eraseToAnyPublisher(),
            settings.$alwaysShowWhenIdle.map { _ in () }.eraseToAnyPublisher(),
            settings.$isClickThrough.map { _ in () }.eraseToAnyPublisher(),
            settings.$isCollapsedToPill.map { _ in () }.eraseToAnyPublisher(),
            settings.$isListExpanded.map { _ in () }.eraseToAnyPublisher(),
            settings.$isDrawerPinnedOpen.map { _ in () }.eraseToAnyPublisher(),
            settings.$expandDockedOnHover.map { _ in () }.eraseToAnyPublisher(),
            settings.$showCloudAgentsInHUD.map { _ in () }.eraseToAnyPublisher(),
            settings.$hudFleetScope.map { _ in () }.eraseToAnyPublisher(),
            settings.$showQuotaBarInHUD.map { _ in () }.eraseToAnyPublisher()
        )
        .receive(on: RunLoop.main)
        .sink { [weak self] _ in
            self?.updateVisibilityAndPosition()
        }
        .store(in: &cancellables)

        settings.$dockPosition
            .dropFirst()
            .receive(on: RunLoop.main)
            .sink { [weak self] pos in
                guard let self else { return }
                if !pos.isDocked {
                    self.collapseHoverImmediately(suppressFor: 0)
                }
                self.applyWindowLevel()
                self.updateVisibilityAndPosition()
            }
            .store(in: &cancellables)

        settings.$isPinnedOnTop
            .dropFirst()
            .receive(on: RunLoop.main)
            .sink { [weak self] pinned in
                self?.applyWindowLevel(didJustUnpin: !pinned)
            }
            .store(in: &cancellables)
    }

    private func observeWindowNotifications() {
        NotificationCenter.default.addObserver(
            forName: NSWindow.didMoveNotification,
            object: panel,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self,
                      !self.isProgrammaticFrameUpdate,
                      self.panel.isVisible,
                      HUDSettings.shared.dockPosition == .floating else { return }
                let frame = self.panel.frame
                HUDSettings.shared.savedTopRightX = Double(frame.maxX)
                HUDSettings.shared.savedTopRightY = Double(frame.maxY)
            }
        }

        NotificationCenter.default.addObserver(
            forName: NSMenu.didBeginTrackingNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.isMenuTrackingActive = true
                self?.pointerOutsideSince = nil
            }
        }

        NotificationCenter.default.addObserver(
            forName: NSMenu.didEndTrackingNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.isMenuTrackingActive = false
            }
        }

        NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.updateVisibilityAndPosition()
            }
        }

        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.updateVisibilityAndPosition()
                if (HUDSettings.shared.dockPosition.isDocked || HUDSettings.shared.isPinnedOnTop) && self.panel.isVisible {
                    self.panel.orderFrontRegardless()
                } else if !HUDSettings.shared.isPinnedOnTop {
                    try? await Task.sleep(nanoseconds: 600_000_000)
                    self.updateVisibilityAndPosition()
                }
            }
        }

        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self, !HUDSettings.shared.dockPosition.isDocked, !HUDSettings.shared.isPinnedOnTop else { return }
                self.updateVisibilityAndPosition()
            }
        }
    }
}
