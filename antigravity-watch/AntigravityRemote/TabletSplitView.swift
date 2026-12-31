import SwiftUI

/// Chat list and chat side by side on iPad, with a divider that can be dragged to resize them.
///
/// The width lives here and not in the parent, so a drag never re-evaluates the whole home screen.
/// Wrapping a long chat again takes longer than a frame, so while the finger moves the chat only
/// slides along, and its text is wrapped again once the finger pauses or lets go.
struct TabletSplitView<Sidebar: View, Detail: View>: View {
    @Binding var isSidebarHidden: Bool
    /// Off while the chat side has a screen to go back to, whose own edge swipe has to win.
    let allowsEdgeSwipe: Bool
    let sidebar: Sidebar
    let detail: Detail

    @State private var stored = StoredPaneWidth(key: "tabletSidebarWidthV1")
    // Set from touch down. Both reset on their own when the system cancels the drag, so nothing can
    // stay stuck halfway.
    @GestureState private var drag: CGFloat?
    @GestureState(resetTransaction: Transaction(animation: tabletPaneAnimation)) private var pull: CGFloat = 0
    /// Where the finger last paused in the current drag. The chat is laid out for this width.
    @State private var pausedWidth: CGFloat?

    init(
        isSidebarHidden: Binding<Bool>,
        allowsEdgeSwipe: Bool,
        @ViewBuilder sidebar: () -> Sidebar,
        @ViewBuilder detail: () -> Detail
    ) {
        _isSidebarHidden = isSidebarHidden
        self.allowsEdgeSwipe = allowsEdgeSwipe
        self.sidebar = sidebar()
        self.detail = detail()
    }

    var body: some View {
        GeometryReader { geo in
            let container = geo.size.width
            let width = TabletSplitWidth.sidebar(chosen: stored.chosen, drag: drag ?? 0, container: container)
            let listLayout = TabletSplitWidth.sidebarLayout(visible: width)
            let resting = TabletSplitWidth.sidebar(chosen: stored.chosen, container: container)
            // How much of the list is in view. A swipe from the edge pulls a hidden one out.
            let shown = isSidebarHidden ? TabletSplitWidth.revealed(drag: pull, sidebar: width) : width
            let detailWidth = isSidebarHidden ? container : container - width
            let settledDetailWidth = drag == nil ? detailWidth : container - (pausedWidth ?? resting)
            ZStack(alignment: .leading) {
                AGYTheme.bg.ignoresSafeArea()

                // The list stays mounted while hidden, so it keeps its scroll position and search.
                // Its right edge stays at the border, that is where the dates and buttons are.
                sidebar
                    .environment(\.tabletListWidth, listLayout)
                    .frame(width: listLayout)
                    .offset(x: shown > 0 ? shown - listLayout : -(listLayout + geo.safeAreaInsets.leading))
                    .allowsHitTesting(!isSidebarHidden)
                    .accessibilityHidden(isSidebarHidden)

                detail
                    .environment(\.tabletWindowWidth, container)
                    .frame(width: TabletSplitWidth.detailLayout(visible: settledDetailWidth))
                    .background(AGYTheme.bg.ignoresSafeArea())
                    .offset(x: shown)

                if !isSidebarHidden {
                    TabletPaneDivider(
                        isDragging: drag != nil,
                        label: "Chat list width",
                        value: width,
                        drag: resizeGesture(container: container),
                        onReset: { save(nil) },
                        onAdjust: { step in
                            save(TabletSplitWidth.sidebar(chosen: width, drag: step, container: container))
                        }
                    )
                    .accessibilityIdentifier("tablet-split-divider")
                    .offset(x: width - TabletPaneDividerMetrics.width / 2)
                    .transition(.opacity)
                } else if allowsEdgeSwipe {
                    edgeStrip(listWidth: width)
                }
            }
            // A pane wider than its share must not push the split off center.
            .frame(width: container, alignment: .leading)
            .task(id: drag) { await followPauses(isDragging: drag != nil, width: width, paused: $pausedWidth) }
        }
    }

    private func save(_ width: CGFloat?) {
        withAnimation(tabletPaneAnimation) { stored.save(width) }
    }

    /// Catches a swipe that starts at the left edge and pulls the hidden list out under the finger.
    private func edgeStrip(listWidth: CGFloat) -> some View {
        Color.clear
            .frame(width: 20)
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
            .ignoresSafeArea()
            .gesture(
                DragGesture(minimumDistance: 8, coordinateSpace: .global)
                    .updating($pull) { value, state, _ in
                        state = value.translation.width
                    }
                    .onEnded { value in
                        guard TabletSplitWidth.shouldReveal(
                            drag: value.translation.width,
                            predicted: value.predictedEndTranslation.width,
                            sidebar: listWidth
                        ) else { return }
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        withAnimation(tabletPaneAnimation) { isSidebarHidden = false }
                    }
            )
            .accessibilityHidden(true)
    }

    private func resizeGesture(container: CGFloat) -> some Gesture {
        tabletResizeDrag
            .updating($drag) { value, state, _ in
                state = value.translation.width
            }
            .onEnded { value in
                let moved = value.translation.width
                guard abs(moved) >= 1 else { return }
                stored.save(TabletSplitWidth.sidebar(chosen: stored.chosen, drag: moved, container: container))
            }
    }
}

/// The open chat with an optional column on its right, resized the same way as the list. The column
/// steps aside on its own when the chat gets too narrow for both, and comes back when there is room.
struct TabletFilesSplitView<Main: View, Files: View>: View {
    let isFilesOpen: Bool
    /// The width the chat and the column share.
    @Binding var availableWidth: CGFloat
    let main: Main
    let files: Files

    @State private var stored = StoredPaneWidth(key: "tabletFilesWidthV1")
    @GestureState private var drag: CGFloat?
    @State private var pausedWidth: CGFloat?

    init(
        isFilesOpen: Bool,
        availableWidth: Binding<CGFloat>,
        @ViewBuilder main: () -> Main,
        @ViewBuilder files: () -> Files
    ) {
        self.isFilesOpen = isFilesOpen
        _availableWidth = availableWidth
        self.main = main()
        self.files = files()
    }

    var body: some View {
        GeometryReader { geo in
            let container = geo.size.width
            let isShown = isFilesOpen && TabletSplitWidth.fitsFiles(container: container)
            let chosen = stored.chosen ?? TabletSplitWidth.defaultFiles(container: container)
            let resting = TabletSplitWidth.sidebar(chosen: chosen, container: container)
            let width = TabletSplitWidth.sidebar(chosen: chosen, drag: -(drag ?? 0), container: container)
            let settled = drag == nil ? width : (pausedWidth ?? resting)
            ZStack(alignment: .leading) {
                main
                    .frame(width: isShown ? TabletSplitWidth.detailLayout(visible: container - settled) : container)

                if isShown {
                    files
                        .frame(width: TabletSplitWidth.filesLayout(visible: settled))
                        // Covers the chat behind it, also where the files are not wrapped again yet.
                        .frame(width: max(width, TabletSplitWidth.filesLayout(visible: settled)), alignment: .leading)
                        .background(AGYTheme.bg.ignoresSafeArea())
                        .offset(x: container - width)
                        .transition(.move(edge: .trailing))

                    TabletPaneDivider(
                        isDragging: drag != nil,
                        label: "Files column width",
                        value: width,
                        drag: resizeGesture(chosen: chosen, container: container),
                        // Mostly on the files side, the chat has its scrollbar right at the border.
                        reach: TabletPaneDividerMetrics.filesReach,
                        onReset: { save(nil) },
                        onAdjust: { step in
                            save(TabletSplitWidth.sidebar(chosen: width, drag: step, container: container))
                        }
                    )
                    .accessibilityIdentifier("tablet-files-divider")
                    .offset(x: container - width - TabletPaneDividerMetrics.width / 2)
                    .transition(.opacity)
                }
            }
            .frame(width: container, alignment: .leading)
            .task(id: drag) { await followPauses(isDragging: drag != nil, width: width, paused: $pausedWidth) }
            .onChange(of: container, initial: true) { _, newWidth in
                availableWidth = newWidth
            }
        }
    }

    private func save(_ width: CGFloat?) {
        withAnimation(tabletPaneAnimation) { stored.save(width) }
    }

    private func resizeGesture(chosen: CGFloat, container: CGFloat) -> some Gesture {
        tabletResizeDrag
            .updating($drag) { value, state, _ in
                state = value.translation.width
            }
            .onEnded { value in
                let moved = -value.translation.width
                guard abs(moved) >= 1 else { return }
                stored.save(TabletSplitWidth.sidebar(chosen: chosen, drag: moved, container: container))
            }
    }
}

// MARK: - Shared parts

let tabletPaneAnimation = Animation.easeInOut(duration: 0.22)

/// Starts on touch down, with no distance to cross first.
/// Global space on purpose: the divider moves under the finger, so its own space would jitter.
private var tabletResizeDrag: DragGesture {
    DragGesture(minimumDistance: 0, coordinateSpace: .global)
}

/// Runs again on every move of the finger, so only a pause lasts long enough to be stored.
@MainActor
private func followPauses(isDragging: Bool, width: CGFloat, paused: Binding<CGFloat?>) async {
    guard isDragging else {
        paused.wrappedValue = nil
        return
    }
    try? await Task.sleep(for: .milliseconds(120))
    if !Task.isCancelled { paused.wrappedValue = width }
}

private enum TabletPaneDividerMetrics {
    static let width: CGFloat = 44
    /// Points of the strip that take touches on the left and on the right of the border.
    static let fullReach = (leading: CGFloat(22), trailing: CGFloat(22))
    static let filesReach = (leading: CGFloat(5), trailing: CGFloat(17))
}

/// A pane width the user picked, nil until the first drag.
private struct StoredPaneWidth {
    let key: String
    private(set) var chosen: CGFloat?

    init(key: String) {
        self.key = key
        let saved = UserDefaults.standard.double(forKey: key)
        chosen = saved > 0 ? CGFloat(saved) : nil
    }

    mutating func save(_ width: CGFloat?) {
        chosen = width
        if let width {
            UserDefaults.standard.set(Double(width), forKey: key)
        } else {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }
}

private struct TabletPaneDivider<Resize: Gesture>: View {
    let isDragging: Bool
    let label: String
    let value: CGFloat
    let drag: Resize
    var reach = TabletPaneDividerMetrics.fullReach
    let onReset: () -> Void
    let onAdjust: (CGFloat) -> Void

    var body: some View {
        ZStack {
            Rectangle()
                .fill(isDragging ? AGYTheme.accent : AGYTheme.border)
                .frame(width: isDragging ? 2 : 1)
                .ignoresSafeArea()
            Capsule()
                .fill(isDragging ? AGYTheme.accent : Color(white: 0.45))
                .frame(width: isDragging ? 7 : 5, height: isDragging ? 56 : 44)
        }
        .frame(width: TabletPaneDividerMetrics.width)
        .frame(maxHeight: .infinity)
        .allowsHitTesting(false)
        .overlay {
            Color.clear
                .contentShape(Rectangle())
                // The double tap runs alongside the drag. On its own it would make the drag wait for
                // a second tap.
                .highPriorityGesture(drag.simultaneously(with: TapGesture(count: 2).onEnded(onReset)))
                .padding(.leading, TabletPaneDividerMetrics.width / 2 - reach.leading)
                .padding(.trailing, TabletPaneDividerMetrics.width / 2 - reach.trailing)
        }
        .accessibilityElement()
        .accessibilityLabel(label)
        .accessibilityValue("\(Int(value)) points")
        .accessibilityAdjustableAction { direction in
            onAdjust(direction == .increment ? 40 : -40)
        }
    }
}

private struct TabletWindowWidthKey: EnvironmentKey {
    static let defaultValue: CGFloat = 0
}

private struct ChatTextScaleKey: EnvironmentKey {
    static let defaultValue: CGFloat = 1
}

extension EnvironmentValues {
    /// Width of the iPad window around the open chat, 0 on iPhone and in a narrow window.
    var tabletWindowWidth: CGFloat {
        get { self[TabletWindowWidthKey.self] }
        set { self[TabletWindowWidthKey.self] = newValue }
    }

    var chatTextScale: CGFloat {
        get { self[ChatTextScaleKey.self] }
        set { self[ChatTextScaleKey.self] = newValue }
    }
}

// MARK: - Pinch to resize the text

extension View {
    /// Pinch changes the text size saved under `key`, iPad only. `onStep` runs right before the text
    /// is laid out again and gets the point between the fingers, so the reader's place can be held.
    @ViewBuilder
    func pinchesText(
        key: String = ChatTextScale.storageKey,
        isEnabled: Bool = true,
        onStep: @escaping (CGPoint) -> Void,
        onEnd: @escaping () -> Void = {}
    ) -> some View {
        if UIDevice.current.userInterfaceIdiom == .pad {
            modifier(TextPinch(key: key, isEnabled: isEnabled, onStep: onStep, onEnd: onEnd))
        } else {
            self
        }
    }
}

private struct TextPinch: ViewModifier {
    let isEnabled: Bool
    let onStep: (CGPoint) -> Void
    let onEnd: () -> Void

    @AppStorage private var storedScale: Double
    @GestureState private var isPinching = false
    @State private var startScale: CGFloat?
    @State private var showsPercent = false
    @State private var hideTask: Task<Void, Never>?

    init(key: String, isEnabled: Bool, onStep: @escaping (CGPoint) -> Void, onEnd: @escaping () -> Void) {
        self.isEnabled = isEnabled
        self.onStep = onStep
        self.onEnd = onEnd
        _storedScale = AppStorage(wrappedValue: 1, key)
    }

    func body(content: Content) -> some View {
        let scale = ChatTextScale.clamp(storedScale)
        content
            .environment(\.isPinchingText, isPinching)
            .simultaneousGesture(
                MagnifyGesture()
                    .updating($isPinching) { _, state, _ in state = true }
                    .onChanged { value in
                        let start = startScale ?? scale
                        startScale = start
                        let next = ChatTextScale.pinched(from: start, magnification: value.magnification)
                        guard next != scale else { return }
                        onStep(value.startLocation)
                        storedScale = Double(next)
                    }
                    .onEnded { _ in startScale = nil },
                including: isEnabled ? .all : .subviews
            )
            .overlay {
                if showsPercent {
                    Text("\(ChatTextScale.percent(scale))%")
                        .font(.system(size: 20, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(AGYTheme.textPrimary)
                        .padding(.horizontal, 18)
                        .padding(.vertical, 10)
                        .background(AGYTheme.surfaceElevated, in: Capsule())
                        .overlay(Capsule().stroke(AGYTheme.border, lineWidth: 1))
                        .allowsHitTesting(false)
                        .transition(.opacity)
                }
            }
            // Unlike `onEnded` this also runs when the system cancels the pinch.
            .onChange(of: isPinching) { _, isPinching in
                if !isPinching { onEnd() }
            }
            // Also covers a change from the keyboard.
            .onChange(of: storedScale) { _, _ in
                withAnimation(.easeOut(duration: 0.12)) { showsPercent = true }
                hideTask?.cancel()
                hideTask = Task {
                    try? await Task.sleep(nanoseconds: 900_000_000)
                    guard !Task.isCancelled else { return }
                    withAnimation(.easeOut(duration: 0.25)) { showsPercent = false }
                }
            }
    }
}
