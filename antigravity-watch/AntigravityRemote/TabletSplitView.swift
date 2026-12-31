import SwiftUI

/// Chat list and chat side by side on iPad, with a divider that can be dragged to resize them.
///
/// The width lives here and not in the parent, so a drag only lays the two panes out again and
/// never re-evaluates the whole home screen.
struct TabletSplitView<Sidebar: View, Detail: View>: View {
    @Binding var isSidebarHidden: Bool
    let background: Color
    let border: Color
    let accent: Color
    let sidebar: Sidebar
    let detail: Detail

    private static var widthKey: String { "tabletSidebarWidthV1" }
    private static var handleWidth: CGFloat { 28 }

    @State private var chosenWidth: CGFloat? = Self.savedWidth()
    // Resets on its own when the system cancels the drag, so the divider can't stay stuck.
    @GestureState private var drag: CGFloat?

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
            ZStack(alignment: .leading) {
                background.ignoresSafeArea()

                // The list stays mounted while hidden, so it keeps its scroll position and search.
                sidebar
                    .frame(width: width)
                    .offset(x: isSidebarHidden ? -(width + geo.safeAreaInsets.leading) : 0)
                    .allowsHitTesting(!isSidebarHidden)
                    .accessibilityHidden(isSidebarHidden)

                detail
                    .padding(.leading, isSidebarHidden ? 0 : width)

                if !isSidebarHidden {
                    divider(width: width, container: container)
                        .offset(x: width - Self.handleWidth / 2)
                        .transition(.opacity)
                }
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
                .frame(width: 5, height: 44)
        }
        .frame(width: Self.handleWidth)
        .frame(maxHeight: .infinity)
        .contentShape(Rectangle())
        .hoverEffect(.highlight)
        .onTapGesture(count: 2) { setWidth(nil, animated: true) }
        .gesture(resizeGesture(container: container))
        .accessibilityElement()
        .accessibilityIdentifier("tablet-split-divider")
        .accessibilityLabel("Chat list width")
        .accessibilityValue("\(Int(width)) points")
        .accessibilityAdjustableAction { direction in
            let step: CGFloat = direction == .increment ? 40 : -40
            setWidth(TabletSplitWidth.sidebar(chosen: width, drag: step, container: container), animated: true)
        }
    }

    /// Global space on purpose: the divider moves under the finger, so its own space would jitter.
    private func resizeGesture(container: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 2, coordinateSpace: .global)
            .updating($drag) { value, state, _ in
                state = value.translation.width
            }
            .onEnded { value in
                let moved = value.translation.width
                if TabletSplitWidth.shouldCollapse(chosen: chosenWidth, drag: moved, container: container) {
                    withAnimation(.easeInOut(duration: 0.22)) { isSidebarHidden = true }
                } else {
                    setWidth(TabletSplitWidth.sidebar(chosen: chosenWidth, drag: moved, container: container), animated: false)
                }
            }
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
