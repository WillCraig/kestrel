import UIKit

/// Theme-derived colours for the completion popup, matching the
/// Which-Key popup surface: the shipped dark surface over dark
/// themes and the day gutter surface over light themes.
struct CompletionPopupPalette: Equatable {
    var background: UIColor
    var border: UIColor
    var foreground: UIColor
    var detail: UIColor
    var selection: UIColor

    static func palette(for theme: EditorFrameBuilder.Theme) -> CompletionPopupPalette {
        let isLight = Self.isLight(theme.background)
        let background: UIColor
        if isLight {
            background = UIColor(
                packedRGBA: theme.gutterBackground != 0 ? theme.gutterBackground : theme.background)
        } else {
            background = UIColor(red: 0x1E / 255, green: 0x1F / 255, blue: 0x29 / 255, alpha: 1)
        }
        let border = isLight
            ? UIColor.black.withAlphaComponent(0.14)
            : UIColor.white.withAlphaComponent(0.14)
        let foreground = UIColor(packedRGBA: theme.foreground)
        let selection = theme.selection != 0
            ? UIColor(packedRGBA: theme.selection)
            : foreground.withAlphaComponent(0.22)
        return CompletionPopupPalette(
            background: background,
            border: border,
            foreground: foreground,
            detail: foreground.withAlphaComponent(0.62),
            selection: selection)
    }

    private static func isLight(_ packedRGBA: UInt32) -> Bool {
        let red = Double((packedRGBA >> 24) & 0xFF) / 255
        let green = Double((packedRGBA >> 16) & 0xFF) / 255
        let blue = Double((packedRGBA >> 8) & 0xFF) / 255
        let luminance = 0.2126 * red + 0.7152 * green + 0.0722 * blue
        return luminance > 0.5
    }
}

extension UIColor {
    /// Initializes from the editor's wire-packed `0xRRGGBBAA` colour.
    convenience init(packedRGBA value: UInt32) {
        self.init(
            red: CGFloat((value >> 24) & 0xFF) / 255,
            green: CGFloat((value >> 16) & 0xFF) / 255,
            blue: CGFloat((value >> 8) & 0xFF) / 255,
            alpha: CGFloat(value & 0xFF) / 255)
    }
}

/// One popup row: label line plus optional detail line, selectable
/// highlight, and a tap target for pointer/touch picks.
final class CompletionPopupRowView: UIView {
    let row: CompletionPopupRow
    private let labelLabel = UILabel()
    private let detailLabel = UILabel()
    var onTap: (() -> Void)?

    init(row: CompletionPopupRow) {
        self.row = row
        super.init(frame: .zero)
        isUserInteractionEnabled = true
        accessibilityTraits = [.button]
        accessibilityLabel = row.detail.map { "\(row.label), \($0)" } ?? row.label
        labelLabel.font = UIFont.monospacedSystemFont(ofSize: 14, weight: .medium)
        labelLabel.lineBreakMode = .byTruncatingTail
        labelLabel.numberOfLines = 1
        addSubview(labelLabel)
        detailLabel.font = UIFont.monospacedSystemFont(ofSize: 11, weight: .regular)
        detailLabel.lineBreakMode = .byTruncatingTail
        detailLabel.numberOfLines = 1
        detailLabel.isHidden = (row.detail ?? "").isEmpty
        addSubview(detailLabel)
        let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap))
        addGestureRecognizer(tap)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("CompletionPopupRowView is created programmatically")
    }

    @objc private func handleTap() {
        onTap?()
    }

    func apply(palette: CompletionPopupPalette, selected: Bool) {
        backgroundColor = selected ? palette.selection : .clear
        labelLabel.text = row.label
        labelLabel.textColor = palette.foreground
        detailLabel.text = row.detail
        detailLabel.textColor = palette.detail
        accessibilityTraits = selected ? [.button, .selected] : [.button]
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let horizontalPadding: CGFloat = 12
        let width = max(0, bounds.width - horizontalPadding * 2)
        if (row.detail ?? "").isEmpty {
            labelLabel.frame = CGRect(
                x: horizontalPadding, y: 0, width: width, height: bounds.height)
            detailLabel.frame = .zero
        } else {
            labelLabel.frame = CGRect(
                x: horizontalPadding, y: 5, width: width, height: 19)
            detailLabel.frame = CGRect(
                x: horizontalPadding, y: 24, width: width, height: 15)
        }
    }
}

/// Caret-anchored floating completion popup: a UIKit overlay subview
/// of the editor view, styled from the active editor theme (the same
/// dark/light surfaces as the Which-Key popup). Shows at most
/// `maxVisibleRows` rows and scrolls for more; hides itself whenever
/// the caret rectangle is unavailable so it can never be misplaced.
final class CompletionPopupView: UIView {
    static let maxVisibleRows = 8
    static let rowHeight: CGFloat = 46
    static let maxWidth: CGFloat = 360
    static let margin: CGFloat = 8
    static let gap: CGFloat = 4

    private let scrollView = UIScrollView()
    private var rowViews: [CompletionPopupRowView] = []
    private var rows: [CompletionPopupRow] = []
    private var selectedIndex = 0
    var onPick: ((Int) -> Void)?
    private(set) var isShowingPopup = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        isHidden = true
        isAccessibilityElement = false
        accessibilityIdentifier = "completion.popup"
        layer.cornerRadius = 10
        layer.cornerCurve = .continuous
        layer.borderWidth = 1
        layer.shadowColor = UIColor.black.cgColor
        layer.shadowRadius = 12
        layer.shadowOffset = CGSize(width: 0, height: 4)
        layer.shadowOpacity = 0.4
        clipsToBounds = false

        scrollView.showsVerticalScrollIndicator = true
        scrollView.alwaysBounceVertical = false
        scrollView.backgroundColor = .clear
        addSubview(scrollView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("CompletionPopupView is created programmatically")
    }

    /// Shows/updates the popup anchored to `caretRect` (in the same
    /// coordinate space as `editorBounds`, i.e. the editor's bounds)
    /// using the editor's current theme palette. Hides when the
    /// snapshot is empty/hidden or the caret rect is unknown.
    func show(
        snapshot: CompletionPopupSnapshot,
        caretRect: CGRect?,
        editorBounds: CGRect,
        theme: EditorFrameBuilder.Theme
    ) {
        guard snapshot.isVisible, !snapshot.rows.isEmpty,
              let caretRect,
              editorBounds.width > 0, editorBounds.height > 0,
              caretRect.minX.isFinite, caretRect.minY.isFinite,
              caretRect.intersects(editorBounds)
        else {
            hide()
            return
        }

        let palette = CompletionPopupPalette.palette(for: theme)
        backgroundColor = palette.background
        layer.borderColor = palette.border.cgColor

        if snapshot.rows != rows {
            rebuildRows(snapshot.rows, palette: palette)
        }
        selectedIndex = max(0, min(snapshot.selectedIndex, max(0, rowViews.count - 1)))
        for (index, rowView) in rowViews.enumerated() {
            rowView.apply(palette: palette, selected: index == selectedIndex)
        }

        let availableWidth = max(0, editorBounds.width - Self.margin * 2)
        guard availableWidth > 0 else {
            hide()
            return
        }
        let width = min(Self.maxWidth, availableWidth)
        let desiredHeight = CGFloat(min(rowViews.count, Self.maxVisibleRows)) * Self.rowHeight
        let availableHeight = max(Self.rowHeight, editorBounds.height - Self.margin * 2)
        let height = min(desiredHeight, availableHeight)

        let x = max(
            editorBounds.minX + Self.margin,
            min(caretRect.minX, editorBounds.maxX - Self.margin - width))
        let below = caretRect.maxY + Self.gap
        let above = caretRect.minY - Self.gap - height
        let y: CGFloat
        if below + height <= editorBounds.maxY - Self.margin {
            y = below
        } else if above >= editorBounds.minY + Self.margin {
            y = above
        } else {
            y = max(
                editorBounds.minY + Self.margin,
                min(below, editorBounds.maxY - Self.margin - height))
        }
        frame = CGRect(x: x, y: y, width: width, height: height)
        layoutRows()
        let selectedRect = CGRect(
            x: 0, y: CGFloat(selectedIndex) * Self.rowHeight,
            width: bounds.width, height: Self.rowHeight)
        scrollView.scrollRectToVisible(selectedRect, animated: false)
        isHidden = false
        isShowingPopup = true
    }

    func hide() {
        isHidden = true
        isShowingPopup = false
    }

    private func rebuildRows(_ newRows: [CompletionPopupRow], palette: CompletionPopupPalette) {
        for view in rowViews { view.removeFromSuperview() }
        rowViews = []
        rows = newRows
        for (index, row) in newRows.enumerated() {
            let view = CompletionPopupRowView(row: row)
            view.onTap = { [weak self] in
                self?.onPick?(index)
            }
            scrollView.addSubview(view)
            rowViews.append(view)
        }
    }

    private func layoutRows() {
        scrollView.frame = bounds
        let contentHeight = CGFloat(rowViews.count) * Self.rowHeight
        scrollView.contentSize = CGSize(width: bounds.width, height: contentHeight)
        for (index, rowView) in rowViews.enumerated() {
            rowView.frame = CGRect(
                x: 0, y: CGFloat(index) * Self.rowHeight,
                width: bounds.width, height: Self.rowHeight)
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        layoutRows()
    }
}
