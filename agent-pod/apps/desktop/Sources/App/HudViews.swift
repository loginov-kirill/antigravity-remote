import AppKit

/// The strip of the status widget: the Pod mark, then one dot and one number per status.
/// It draws itself, so the counters line up on the pixel inside a 20pt menu bar strip.
final class HudStripView: NSView {
    /// A click landed on a status, or on the mark when the status is nil.
    var onClick: ((HudStatus?) -> Void)?
    /// The user is dragging the strip: the new middle of it, in screen coordinates.
    var onMove: ((CGFloat) -> Void)?
    /// The drag ended, so the new place can be saved.
    var onMoveEnded: (() -> Void)?
    var onContextMenu: ((NSEvent) -> Void)?

    private struct Cell {
        let status: HudStatus?
        let count: Int
        var rect: NSRect
    }

    private static let padding: CGFloat = 8
    private static let markWidth: CGFloat = 15
    private static let dotDiameter: CGFloat = 7
    private static let dotTextGap: CGFloat = 5
    /// Room between two counters, with the middle dot separator in the middle of it.
    private static let cellGap: CGFloat = 11

    private let mark = BrandDotsView()
    private var cells: [Cell] = []
    private var isReachable = false
    private var dragOrigin: NSPoint?
    /// Middle of the strip in screen coordinates when the drag started.
    private var dragStartCenterX: CGFloat = 0
    private var didDrag = false

    private(set) var measuredWidth: CGFloat = 80

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        addSubview(mark)
        show(summary: AttentionSummary(), isReachable: false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("HudStripView is created in code")
    }

    override var isFlipped: Bool { false }

    /// Lays the counters out and reports how wide the strip has to be.
    @discardableResult
    func show(summary: AttentionSummary, isReachable: Bool) -> CGFloat {
        self.isReachable = isReachable
        let height = HudPlacement.stripHeight
        var x = HudStripView.padding
        var built: [Cell] = []
        built.append(Cell(status: nil, count: 0, rect: NSRect(x: x, y: 0, width: HudStripView.markWidth, height: height)))
        x += HudStripView.markWidth + HudStripView.cellGap - 2

        for status in HudStatus.stripOrder {
            let count = summary.count(status)
            // Failures are rare, so that counter only shows up when there is one.
            if status == .failed, count == 0 { continue }
            let text = HudStripView.countText(count)
            let width = HudStripView.dotDiameter + HudStripView.dotTextGap + ceil(text.size().width)
            built.append(Cell(status: status, count: count, rect: NSRect(x: x, y: 0, width: width, height: height)))
            x += width + HudStripView.cellGap
        }
        x += HudStripView.padding - HudStripView.cellGap
        cells = built
        measuredWidth = x.rounded()
        mark.frame = NSRect(x: HudStripView.padding, y: (height - 13) / 2, width: HudStripView.markWidth, height: 13)
        mark.alphaValue = isReachable ? 1 : 0.45
        needsDisplay = true
        return measuredWidth
    }

    /// The status under a point, nil for the mark, and nothing outside the counters.
    func status(at point: NSPoint) -> HudStatus?? {
        let local = convert(point, from: nil)
        for cell in cells where cell.rect.insetBy(dx: -4, dy: 0).contains(local) {
            return .some(cell.status)
        }
        return nil
    }

    override func draw(_ dirtyRect: NSRect) {
        Theme.widgetSurface.setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 7, yRadius: 7).fill()
        Theme.widgetBorder.setStroke()
        let border = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 6.5, yRadius: 6.5)
        border.lineWidth = 1
        border.stroke()

        var previous: Cell?
        for cell in cells {
            if let previous, previous.status != nil || cell.status != nil {
                HudStripView.drawSeparator(between: previous.rect, and: cell.rect, height: bounds.height)
            }
            previous = cell
            guard let status = cell.status else { continue }
            let color = Theme.color(for: status)
            let isOn = isReachable && cell.count > 0
            let dot = NSRect(
                x: cell.rect.minX,
                y: (bounds.height - HudStripView.dotDiameter) / 2,
                width: HudStripView.dotDiameter,
                height: HudStripView.dotDiameter
            )
            color.withAlphaComponent(isOn ? 1 : 0.3).setFill()
            NSBezierPath(ovalIn: dot).fill()

            let text = HudStripView.countText(isReachable ? cell.count : 0, dimmed: !isOn)
            let size = text.size()
            text.draw(at: NSPoint(
                x: dot.maxX + HudStripView.dotTextGap,
                y: (bounds.height - size.height) / 2
            ))
        }
    }

    private static func drawSeparator(between left: NSRect, and right: NSRect, height: CGFloat) {
        let dot = NSRect(x: (left.maxX + right.minX) / 2 - 1, y: height / 2 - 1, width: 2, height: 2)
        Theme.tertiaryText.withAlphaComponent(0.5).setFill()
        NSBezierPath(ovalIn: dot).fill()
    }

    private static func countText(_ count: Int, dimmed: Bool = false) -> NSAttributedString {
        NSAttributedString(
            string: String(count),
            attributes: [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium),
                .foregroundColor: dimmed ? Theme.tertiaryText : Theme.primaryText,
            ]
        )
    }

    // MARK: - Mouse

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        dragOrigin = NSEvent.mouseLocation
        dragStartCenterX = (window?.frame.minX ?? 0) + frame.midX
        didDrag = false
    }

    override func mouseDragged(with event: NSEvent) {
        guard let dragOrigin else { return }
        let now = NSEvent.mouseLocation
        let travelled = abs(now.x - dragOrigin.x) + abs(now.y - dragOrigin.y)
        guard didDrag || travelled > 3 else { return }
        didDrag = true
        onMove?(dragStartCenterX + (now.x - dragOrigin.x))
    }

    override func mouseUp(with event: NSEvent) {
        defer { dragOrigin = nil }
        guard !didDrag else {
            onMoveEnded?()
            return
        }
        guard let hit = status(at: event.locationInWindow) else { return }
        onClick?(hit)
    }

    override func rightMouseDown(with event: NSEvent) {
        onContextMenu?(event)
    }
}

/// One session in the list: a dot for its status, the project and title, and what it is doing.
final class HudRowView: NSView {
    var onClick: (() -> Void)?

    private let dot = HudDotView()
    private let title = NSTextField(labelWithString: "")
    private let detail = NSTextField(labelWithString: "")
    private var isHovered = false
    private var tracking: NSTrackingArea?

    init(status: HudStatus, row: SessionRow, width: CGFloat) {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 6
        dot.color = Theme.color(for: status)

        title.attributedStringValue = HudRowView.titleText(row)
        title.lineBreakMode = .byTruncatingTail
        title.maximumNumberOfLines = 1

        detail.stringValue = row.detail ?? ""
        detail.font = .systemFont(ofSize: 11)
        detail.textColor = Theme.tertiaryText
        detail.lineBreakMode = .byTruncatingTail
        detail.maximumNumberOfLines = 2
        detail.isHidden = row.detail == nil
        detail.preferredMaxLayoutWidth = width - HudRowView.textInset - 10

        for view in [dot, title, detail] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        var constraints: [NSLayoutConstraint] = [
            dot.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            dot.topAnchor.constraint(equalTo: topAnchor, constant: 9),
            title.leadingAnchor.constraint(equalTo: leadingAnchor, constant: HudRowView.textInset),
            title.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            title.topAnchor.constraint(equalTo: topAnchor, constant: 4),
            detail.leadingAnchor.constraint(equalTo: title.leadingAnchor),
            detail.trailingAnchor.constraint(equalTo: title.trailingAnchor),
        ]
        if row.detail == nil {
            constraints.append(title.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -5))
        } else {
            constraints.append(detail.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 1))
            constraints.append(detail.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -5))
        }
        NSLayoutConstraint.activate(constraints)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("HudRowView is created in code")
    }

    private static let textInset: CGFloat = 22

    /// The project, then the title of the session.
    private static func titleText(_ row: SessionRow) -> NSAttributedString {
        let text = NSMutableAttributedString()
        if !row.projectName.isEmpty {
            text.append(NSAttributedString(
                string: "\(row.projectName) · ",
                attributes: [
                    .font: NSFont.systemFont(ofSize: 12),
                    .foregroundColor: Theme.tertiaryText,
                ]
            ))
        }
        text.append(NSAttributedString(
            string: row.title,
            attributes: [
                .font: NSFont.systemFont(ofSize: 12, weight: .medium),
                .foregroundColor: Theme.primaryText,
            ]
        ))
        return text
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self
        )
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        layer?.backgroundColor = Theme.widgetHighlight.cgColor
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        layer?.backgroundColor = nil
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseUp(with event: NSEvent) {
        guard bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        onClick?()
    }
}

/// A small filled circle, used for the status of a row.
final class HudDotView: NSView {
    var color = Theme.idle { didSet { needsDisplay = true } }

    override var intrinsicContentSize: NSSize { NSSize(width: 7, height: 7) }

    override func draw(_ dirtyRect: NSRect) {
        color.setFill()
        NSBezierPath(ovalIn: bounds).fill()
    }
}

/// The list that unfolds under the strip: one group per status, the newest session first.
final class HudListView: NSView {
    static let width: CGFloat = 330
    /// Rows listed per group before the rest is folded into one line.
    static let rowsPerGroup = 5

    var onSelect: ((String) -> Void)?

    private let stack = NSStackView()
    private static let padding: CGFloat = 8

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = Theme.widgetSurface.cgColor
        layer?.cornerRadius = 10
        layer?.borderWidth = 1
        layer?.borderColor = Theme.widgetBorder.cgColor
        layer?.shadowColor = NSColor.black.cgColor
        layer?.shadowOpacity = 0.38
        layer?.shadowRadius = 14
        layer?.shadowOffset = CGSize(width: 0, height: -4)

        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 2
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: HudListView.padding),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -HudListView.padding),
            stack.topAnchor.constraint(equalTo: topAnchor, constant: HudListView.padding),
            stack.bottomAnchor.constraint(lessThanOrEqualTo: bottomAnchor, constant: -HudListView.padding),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("HudListView is created in code")
    }

    override var isFlipped: Bool { false }

    /// Fills the list and reports how tall it wants to be, within the room it has.
    func show(summary: AttentionSummary, isReachable: Bool, maxHeight: CGFloat) -> CGFloat {
        // Measuring needs the width the rows will have, and the frame is set after this.
        if frame.width != HudListView.width {
            setFrameSize(NSSize(width: HudListView.width, height: max(frame.height, 1)))
        }
        for view in stack.arrangedSubviews {
            stack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }

        guard isReachable else {
            add(note: "\(ProductName.display) is not running")
            return height(within: maxHeight)
        }
        guard !summary.isQuiet else {
            add(note: "Nothing needs you")
            return height(within: maxHeight)
        }

        // Rows are added while there is room for them, so a long list never runs off the screen.
        var budget = maxHeight - HudListView.padding * 2
        for status in HudStatus.listOrder {
            let rows = summary.rows(status)
            guard !rows.isEmpty, budget > 60 else { continue }
            add(header: status.title, count: rows.count)
            budget -= 22
            var shown = 0
            for row in rows.prefix(HudListView.rowsPerGroup) {
                let cost: CGFloat = row.detail == nil ? 26 : 42
                guard budget >= cost else { break }
                budget -= cost
                shown += 1
                let view = HudRowView(status: status, row: row, width: HudListView.width)
                view.onClick = { [weak self] in self?.onSelect?(row.id) }
                addFullWidth(view)
            }
            let hidden = rows.count - shown
            if hidden > 0, budget >= 22 {
                budget -= 22
                add(note: "and \(hidden) more")
            }
        }
        return height(within: maxHeight)
    }

    private func height(within maxHeight: CGFloat) -> CGFloat {
        layoutSubtreeIfNeeded()
        return min(maxHeight, (stack.fittingSize.height + HudListView.padding * 2).rounded())
    }

    private func add(header title: String, count: Int) {
        let label = NSTextField(labelWithString: "\(title.uppercased())  \(count)")
        label.font = .systemFont(ofSize: 10, weight: .semibold)
        label.textColor = Theme.tertiaryText
        let holder = NSView()
        label.translatesAutoresizingMaskIntoConstraints = false
        holder.addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: holder.leadingAnchor, constant: 8),
            label.trailingAnchor.constraint(lessThanOrEqualTo: holder.trailingAnchor, constant: -8),
            label.topAnchor.constraint(equalTo: holder.topAnchor, constant: 6),
            label.bottomAnchor.constraint(equalTo: holder.bottomAnchor, constant: -2),
        ])
        addFullWidth(holder)
    }

    private func add(note text: String) {
        let label = NSTextField(labelWithString: text)
        label.font = .systemFont(ofSize: 12)
        label.textColor = Theme.tertiaryText
        let holder = NSView()
        label.translatesAutoresizingMaskIntoConstraints = false
        holder.addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: holder.leadingAnchor, constant: 8),
            label.trailingAnchor.constraint(lessThanOrEqualTo: holder.trailingAnchor, constant: -8),
            label.topAnchor.constraint(equalTo: holder.topAnchor, constant: 4),
            label.bottomAnchor.constraint(equalTo: holder.bottomAnchor, constant: -4),
        ])
        addFullWidth(holder)
    }

    private func addFullWidth(_ view: NSView) {
        stack.addArrangedSubview(view)
        view.translatesAutoresizingMaskIntoConstraints = false
        view.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
    }
}
