import SwiftUI

// How the chat list adapts on iPad: a narrow list gives up text and keeps its dates and buttons,
// and a pinch changes the text size. On iPhone all of this stays at its defaults.

private struct TabletListWidthKey: EnvironmentKey {
    static let defaultValue: CGFloat = 0
}

private struct ListTextScaleKey: EnvironmentKey {
    static let defaultValue: CGFloat = 1
}

private struct IsPinchingTextKey: EnvironmentKey {
    static let defaultValue = false
}

private struct ListPinchAnchorKey: EnvironmentKey {
    static let defaultValue: ListPinchAnchor? = nil
}

private struct IsCompactListKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    /// Width the chat list is laid out at in the iPad split, 0 without a split.
    var tabletListWidth: CGFloat {
        get { self[TabletListWidthKey.self] }
        set { self[TabletListWidthKey.self] = newValue }
    }

    var listTextScale: CGFloat {
        get { self[ListTextScaleKey.self] }
        set { self[ListTextScaleKey.self] = newValue }
    }

    /// Two fingers are resizing the text, so a row must not take the movement for a swipe.
    var isPinchingText: Bool {
        get { self[IsPinchingTextKey.self] }
        set { self[IsPinchingTextKey.self] = newValue }
    }

    fileprivate var listPinchAnchor: ListPinchAnchor? {
        get { self[ListPinchAnchorKey.self] }
        set { self[ListPinchAnchorKey.self] = newValue }
    }

    /// Rows read this and not the width, so a drag of the border updates them once and not per frame.
    fileprivate var isCompactList: Bool {
        get { self[IsCompactListKey.self] }
        set { self[IsCompactListKey.self] = newValue }
    }
}

/// Hands the list width to a part of the header that changes its layout with it.
struct ListWidthReader<Content: View>: View {
    @Environment(\.tabletListWidth) private var width
    @ViewBuilder let content: (CGFloat) -> Content

    var body: some View { content(width) }
}

extension View {
    /// Goes around the scroll view of the chat list.
    func sizesChatList(isPinchEnabled: Bool) -> some View {
        modifier(ChatListSizing(isPinchEnabled: isPinchEnabled))
    }

    /// Marks a row the list can hold on to while a pinch changes the height of all rows.
    func holdsPlaceInPinch() -> some View {
        modifier(ListPinchRow())
    }

    /// A system font that follows the pinch in the chat list. Outside of it this is a plain font.
    func listFont(_ size: CGFloat, weight: Font.Weight = .regular, design: Font.Design = .default) -> some View {
        modifier(ListFont(size: size, weight: weight, design: design))
    }

    /// For dates, badges and buttons: one line at full width, the text next to it gives way.
    func keepsWidth() -> some View {
        lineLimit(1).fixedSize()
    }

    /// Two lines, but one in a narrow list, so a row does not get taller as the list gets narrower.
    func listSummaryLines() -> some View {
        modifier(ListSummaryLines())
    }
}

private struct ChatListSizing: ViewModifier {
    let isPinchEnabled: Bool

    @AppStorage(ChatTextScale.listStorageKey) private var storedScale = 1.0
    @Environment(\.tabletListWidth) private var width
    @State private var anchor = ListPinchAnchor()

    func body(content: Content) -> some View {
        content
            .environment(\.listPinchAnchor, UIDevice.current.userInterfaceIdiom == .pad ? anchor : nil)
            .pinchesText(
                key: ChatTextScale.listStorageKey,
                isEnabled: isPinchEnabled,
                onStep: { anchor.hold(at: $0.y) },
                onEnd: { anchor.release() }
            )
            .environment(\.listTextScale, ChatTextScale.clamp(storedScale))
            .environment(\.isCompactList, TabletSplitWidth.isCompactList(width: width))
    }
}

private struct ListFont: ViewModifier {
    let size: CGFloat
    let weight: Font.Weight
    let design: Font.Design
    @Environment(\.listTextScale) private var scale

    func body(content: Content) -> some View {
        content.font(.system(size: size * scale, weight: weight, design: design))
    }
}

private struct ListSummaryLines: ViewModifier {
    @Environment(\.isCompactList) private var isCompact

    func body(content: Content) -> some View {
        content
            .lineLimit(isCompact ? 1 : 2)
            .fixedSize(horizontal: false, vertical: true)
    }
}

// MARK: - Holding the place during a pinch

/// Keeps the row between the fingers where it is while the rows above it grow or shrink.
@MainActor
private final class ListPinchAnchor {
    private let rows = NSHashTable<ListPinchRowView>.weakObjects()
    private weak var scrollView: UIScrollView?
    private weak var row: ListPinchRowView?
    /// The held spot: how far down the row it is, and how far down the screen it has to stay.
    private var fraction: CGFloat = 0
    private var viewportY: CGFloat = 0

    func register(_ view: ListPinchRowView) {
        rows.add(view)
    }

    /// Call before every change of the text size. Picks the row on the first call of a pinch, and
    /// again if a status update has replaced it since.
    func hold(at y: CGFloat) {
        guard row?.window == nil else { return settleSoon() }
        let mounted = rows.allObjects.filter { $0.window != nil && $0.bounds.height > 1 }
        guard let scrollView = mounted.lazy.compactMap(\.enclosingScrollView).first else { return }
        let target = scrollView.contentOffset.y + y
        func distance(_ frame: CGRect) -> CGFloat { max(frame.minY - target, target - frame.maxY, 0) }
        let nearest = mounted
            .map { (view: $0, frame: $0.convert($0.bounds, to: scrollView)) }
            .min { distance($0.frame) < distance($1.frame) }
        guard let nearest else { return }
        fraction = min(1, max(0, (target - nearest.frame.minY) / nearest.frame.height))
        viewportY = nearest.frame.minY + fraction * nearest.frame.height - scrollView.contentOffset.y
        row = nearest.view
        self.scrollView = scrollView
        // The scroll view follows one of the two fingers otherwise.
        scrollView.panGestureRecognizer.isEnabled = false
        settleSoon()
    }

    func release() {
        scrollView?.panGestureRecognizer.isEnabled = true
        // The last step may not be laid out yet.
        DispatchQueue.main.async { [weak self] in
            self?.settle()
            self?.row = nil
            self?.scrollView = nil
        }
    }

    /// Puts the held spot back. Runs from the layout of the row, so it lands in the same frame.
    func settle() {
        guard let row, let scrollView, row.window != nil else { return }
        let frame = row.convert(row.bounds, to: scrollView)
        let inset = scrollView.adjustedContentInset
        let lowest = max(-inset.top, scrollView.contentSize.height + inset.bottom - scrollView.bounds.height)
        let wanted = min(lowest, max(-inset.top, frame.minY + fraction * frame.height - viewportY))
        guard abs(wanted - scrollView.contentOffset.y) > 0.5 else { return }
        scrollView.contentOffset.y = wanted
    }

    private func settleSoon() {
        DispatchQueue.main.async { [weak self] in self?.settle() }
    }
}

private final class ListPinchRowView: UIView {
    weak var anchor: ListPinchAnchor?

    var enclosingScrollView: UIScrollView? {
        var view = superview
        while let current = view {
            if let scrollView = current as? UIScrollView { return scrollView }
            view = current.superview
        }
        return nil
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        anchor?.settle()
    }
}

private struct ListPinchRow: ViewModifier {
    @Environment(\.listPinchAnchor) private var anchor

    func body(content: Content) -> some View {
        content.background {
            if let anchor { ListPinchRowProbe(anchor: anchor) }
        }
    }
}

private struct ListPinchRowProbe: UIViewRepresentable {
    let anchor: ListPinchAnchor

    func makeUIView(context: Context) -> ListPinchRowView {
        let view = ListPinchRowView()
        view.isUserInteractionEnabled = false
        view.anchor = anchor
        anchor.register(view)
        return view
    }

    func updateUIView(_ uiView: ListPinchRowView, context: Context) {}
}
