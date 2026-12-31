import SwiftUI

/// Chat list and chat side by side on iPad, with a divider that can be dragged to resize them.
///
/// The width lives here and not in the parent, so a drag never re-evaluates the whole home screen.
/// Wrapping a long chat again takes longer than a frame, so while the finger moves the chat only
/// slides along, and its text is wrapped again once the finger pauses or lets go.
struct TabletSplitView<Sidebar: View, Detail: View>: View {
    @Binding var isSidebarHidden: Bool
    let background: Color
    let border: Color
    let accent: Color
    let sidebar: Sidebar
    let detail: Detail

    private static var widthKey: String { "tabletSidebarWidthV1" }
    private static var handleWidth: CGFloat { 44 }

    @State private var chosenWidth: CGFloat? = Self.savedWidth()
    // Set from touch down. Resets on its own when the system cancels the drag, so the divider
    // can't stay stuck.
    @GestureState private var drag: CGFloat?
    /// Where the finger last paused in the current drag. The chat is laid out for this width.
    @State private var pausedWidth: CGFloat?

    init(
        isSidebarHidden: Binding<Bool>,
        background: Color,
        border: Color,
        accent: Color,
        @ViewBuilder sidebar: () -> Sidebar,
        @ViewBuilder detail: () -> Detail
    ) {
        _isSidebarHidden = isSidebarHidden
        self.background = background
        self.border = border
        self.accent = accent
        self.sidebar = sidebar()
        self.detail = detail()
    }

    var body: some View {
        GeometryReader { geo in
            let container = geo.size.width
            let width = TabletSplitWidth.sidebar(chosen: chosenWidth, drag: drag ?? 0, container: container)
            let detailWidth = isSidebarHidden ? container : container - width
            let resting = TabletSplitWidth.sidebar(chosen: chosenWidth, container: container)
            let settledDetailWidth = drag == nil ? detailWidth : container - (pausedWidth ?? resting)
            ZStack(alignment: .leading) {
                background.ignoresSafeArea()

                // The list stays mounted while hidden, so it keeps its scroll position and search.
                sidebar
                    .frame(width: TabletSplitWidth.sidebarLayout(visible: width))
                    .offset(x: isSidebarHidden ? -(TabletSplitWidth.sidebarLayout(visible: width) + geo.safeAreaInsets.leading) : 0)
                    .allowsHitTesting(!isSidebarHidden)
                    .accessibilityHidden(isSidebarHidden)

                detail
                    .frame(width: TabletSplitWidth.detailLayout(visible: settledDetailWidth))
                    .background(background.ignoresSafeArea())
                    .offset(x: container - detailWidth)

                if !isSidebarHidden {
                    divider(width: width, container: container)
                        .offset(x: width - Self.handleWidth / 2)
                        .transition(.opacity)
                }
            }
            // A pane wider than its share must not push the split off center.
            .frame(width: container, alignment: .leading)
            .task(id: drag) {
                guard drag != nil else {
                    pausedWidth = nil
                    return
                }
                try? await Task.sleep(for: .milliseconds(120))
                if !Task.isCancelled { pausedWidth = width }
            }
        }
    }

    private func divider(width: CGFloat, container: CGFloat) -> some View {
        let isDragging = drag != nil
        return ZStack {
            Rectangle()
                .fill(isDragging ? accent : border)
                .frame(width: isDragging ? 2 : 1)
                .ignoresSafeArea()
            Capsule()
                .fill(isDragging ? accent : Color(white: 0.45))
                .frame(width: isDragging ? 7 : 5, height: isDragging ? 56 : 44)
        }
        .frame(width: Self.handleWidth)
        .frame(maxHeight: .infinity)
        .contentShape(Rectangle())
        .highPriorityGesture(resizeGesture(container: container).simultaneously(with: resetGesture))
        .accessibilityElement()
        .accessibilityIdentifier("tablet-split-divider")
        .accessibilityLabel("Chat list width")
        .accessibilityValue("\(Int(width)) points")
        .accessibilityAdjustableAction { direction in
            let step: CGFloat = direction == .increment ? 40 : -40
            setWidth(TabletSplitWidth.sidebar(chosen: width, drag: step, container: container), animated: true)
        }
    }

    /// Starts on touch down, with no distance to cross first.
    /// Global space on purpose: the divider moves under the finger, so its own space would jitter.
    private func resizeGesture(container: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .global)
            .updating($drag) { value, state, _ in
                state = value.translation.width
            }
            .onEnded { value in
                let moved = value.translation.width
                guard abs(moved) >= 1 else { return }
                setWidth(TabletSplitWidth.sidebar(chosen: chosenWidth, drag: moved, container: container), animated: false)
            }
    }

    /// Runs alongside the drag. On its own it would make the drag wait for a second tap.
    private var resetGesture: some Gesture {
        TapGesture(count: 2).onEnded { setWidth(nil, animated: true) }
    }

    private func setWidth(_ width: CGFloat?, animated: Bool) {
        withAnimation(animated ? .easeInOut(duration: 0.22) : nil) { chosenWidth = width }
        if let width {
            UserDefaults.standard.set(Double(width), forKey: Self.widthKey)
        } else {
            UserDefaults.standard.removeObject(forKey: Self.widthKey)
        }
    }

    private static func savedWidth() -> CGFloat? {
        let saved = UserDefaults.standard.double(forKey: widthKey)
        return saved > 0 ? CGFloat(saved) : nil
    }
}
