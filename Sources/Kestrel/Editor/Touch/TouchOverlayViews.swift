import UIKit

/// Magnifier bubble shown during a tap-hold (loupe) drag
/// (issue #6). UIKit exposes no public loupe, so this draws its
/// own: a dark pill above the finger showing the same-line text
/// around the caret at larger size with a caret bar, fed by
/// `TouchSelectionPlanner.loupeSnippet`. Transient chrome only —
/// it never takes touches and is hidden from accessibility (the
/// caret it previews is the editor's, which announces itself).
public final class TouchLoupeView: UIView {
    /// Points of padding around the snippet text.
    static let contentPadding: CGFloat = 12

    private let snippetLabel = UILabel()
    private let caretBar = UIView()
    /// Last shown snippet, so a Dynamic Type change mid-loupe
    /// re-lays-out at the new size instead of leaving a stale box.
    private var lastSnippet: String?
    private var lastCaretOffset = 0

    /// The loupe snippet font, scaled with Dynamic Type (issue
    /// #5): a fixed 22pt ignored the user's text-size setting in
    /// the one place low-vision users look closest.
    static func scaledSnippetFont() -> UIFont {
        UIFontMetrics(forTextStyle: .body).scaledFont(
            for: UIFont.monospacedSystemFont(ofSize: 22, weight: .medium))
    }

    public override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = UIColor(red: 0x1E / 255, green: 0x1F / 255, blue: 0x29 / 255, alpha: 0.97)
        layer.cornerRadius = 12
        layer.cornerCurve = .continuous
        layer.borderWidth = 1
        layer.borderColor = UIColor.white.withAlphaComponent(0.22).cgColor
        layer.shadowColor = UIColor.black.cgColor
        layer.shadowRadius = 10
        layer.shadowOffset = CGSize(width: 0, height: 4)
        layer.shadowOpacity = 0.35
        isUserInteractionEnabled = false
        isAccessibilityElement = false
        accessibilityElementsHidden = true
        isHidden = true

        snippetLabel.font = Self.scaledSnippetFont()
        snippetLabel.textColor = UIColor(red: 0xF8 / 255, green: 0xF8 / 255, blue: 0xF2 / 255, alpha: 1)
        snippetLabel.numberOfLines = 1
        addSubview(snippetLabel)

        caretBar.backgroundColor = .systemBlue
        caretBar.layer.cornerRadius = 1
        addSubview(caretBar)

        NotificationCenter.default.addObserver(
            self, selector: #selector(contentSizeCategoryChanged),
            name: UIContentSizeCategory.didChangeNotification, object: nil)
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    @objc private func contentSizeCategoryChanged() {
        snippetLabel.font = Self.scaledSnippetFont()
        if !isHidden, let lastSnippet {
            show(snippet: lastSnippet, caretOffset: lastCaretOffset)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("TouchLoupeView is created programmatically")
    }

    /// Shows `snippet` with its caret bar after
    /// `caretOffset` display characters (the planner's loupe
    /// snippet contract) and sizes the bubble to fit. A caret at
    /// the very end of the snippet draws just past the last
    /// glyph, where the caret would actually land.
    public func show(snippet: String, caretOffset: Int) {
        lastSnippet = snippet
        lastCaretOffset = caretOffset
        snippetLabel.text = snippet.isEmpty ? " " : snippet
        let font = snippetLabel.font ?? Self.scaledSnippetFont()
        let textWidth = (snippet as NSString).size(
            withAttributes: [.font: font]).width
        let advance = snippet.isEmpty ? font.pointSize * 0.6 : textWidth / CGFloat(snippet.count)
        let labelWidth = max(textWidth, advance)
        let labelHeight = font.pointSize * 1.45
        snippetLabel.frame = CGRect(
            x: Self.contentPadding, y: Self.contentPadding,
            width: labelWidth, height: labelHeight)
        let caretX = Self.contentPadding
            + CGFloat(max(0, min(caretOffset, snippet.count))) * advance
        caretBar.frame = CGRect(x: caretX - 1, y: Self.contentPadding + 2, width: 2,
                                height: labelHeight - 4)
        frame.size = CGSize(width: labelWidth + Self.contentPadding * 2,
                            height: labelHeight + Self.contentPadding * 2)
        isHidden = false
    }

    /// Hides the bubble (finger lifted or loupe drag ended).
    public func hide() {
        isHidden = true
    }
}

/// One selection handle (issue #6): the teardrop you drag to
/// adjust a selection's start or end. Drawn as a filled circle
/// with a tail pointing at the text line — the start handle hangs
/// below its line, the end handle floats above its line, matching
/// system editors. The visible glyph is 18pt but the hit area
/// expands to at least 44pt so a finger can grab it, and it is a
/// VoiceOver-adjustable element (increment/decrement move that
/// end of the selection by one character).
public final class SelectionHandleView: UIView {
    /// How far the handle's centre sits from its text line: the
    /// circle clears the line by this much, tail pointing back
    /// at it. The editor shifts drag points by this offset when
    /// converting a handle location back to a character index.
    public static let textLineOffset: CGFloat = 14

    /// Points of transparent hit-area padding around the glyph.
    private static let hitPadding: CGFloat = 14

    public let kind: SelectionHandleKind

    /// Called with the drag point in the superview's coordinates
    /// while the handle is dragged (began + changed).
    public var onDrag: ((CGPoint) -> Void)?
    /// Called when a handle drag ends or is cancelled.
    public var onDragEnded: (() -> Void)?
    /// Called with +1/-1 from VoiceOver adjustment.
    public var onAdjust: ((Int) -> Void)?

    public init(kind: SelectionHandleKind) {
        self.kind = kind
        super.init(frame: CGRect(x: 0, y: 0, width: 24, height: 24))
        // Handles appear only via the editor's overlay refresh
        // for a non-empty selection; never flash at the origin.
        isHidden = true
        backgroundColor = .clear
        isAccessibilityElement = true
        accessibilityLabel = kind == .start ? "Selection start" : "Selection end"
        accessibilityHint = "Drag to adjust the selection."
        accessibilityTraits = [.adjustable]
        let pan = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
        pan.minimumNumberOfTouches = 1
        pan.maximumNumberOfTouches = 1
        addGestureRecognizer(pan)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("SelectionHandleView is created programmatically")
    }

    public override func draw(_ rect: CGRect) {
        let circleDiameter: CGFloat = 18
        let circleRect = CGRect(
            x: (rect.width - circleDiameter) / 2,
            y: kind == .start ? rect.height - circleDiameter : 0,
            width: circleDiameter, height: circleDiameter)
        let center = CGPoint(x: circleRect.midX, y: circleRect.midY)
        UIColor.systemBlue.setFill()
        UIBezierPath(
            arcCenter: center, radius: circleDiameter / 2,
            startAngle: 0, endAngle: .pi * 2, clockwise: true).fill()
        // Tail from the circle toward the text line, tapering to
        // the edge nearest the line: the hanging start handle's
        // tip touches the line from below (top edge), the floating
        // end handle's tip touches it from above (bottom edge).
        let tail = UIBezierPath()
        if kind == .start {
            tail.move(to: CGPoint(x: center.x - 5, y: circleRect.minY + 4))
            tail.addLine(to: CGPoint(x: center.x, y: 0))
            tail.addLine(to: CGPoint(x: center.x + 5, y: circleRect.minY + 4))
        } else {
            tail.move(to: CGPoint(x: center.x - 5, y: circleRect.maxY - 4))
            tail.addLine(to: CGPoint(x: center.x, y: rect.height))
            tail.addLine(to: CGPoint(x: center.x + 5, y: circleRect.maxY - 4))
        }
        tail.close()
        tail.fill()
        // White core dot so the handle reads over any text.
        UIColor.white.setFill()
        UIBezierPath(ovalIn: circleRect.insetBy(dx: 6, dy: 6)).fill()
    }

    public override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        let expanded = bounds.insetBy(dx: -Self.hitPadding, dy: -Self.hitPadding)
        return expanded.contains(point)
    }

    @objc private func handlePan(_ gesture: UIPanGestureRecognizer) {
        switch gesture.state {
        case .began, .changed:
            if let superview {
                onDrag?(gesture.location(in: superview))
            }
        case .ended, .cancelled, .failed:
            onDragEnded?()
        case .possible:
            break
        @unknown default:
            onDragEnded?()
        }
    }

    // MARK: - VoiceOver adjustment

    public override func accessibilityIncrement() {
        onAdjust?(1)
    }

    public override func accessibilityDecrement() {
        onAdjust?(-1)
    }
}

/// Translucent caret shown where a hovering Pencil (M2 iPad Pro
/// and later) or pointer sits above the text (issue #6): the
/// insertion point is previewed before contact, so targeting a
/// precise column stops being guesswork. Pure chrome — no
/// touches, no accessibility presence; the real caret announces
/// placements when they happen.
public final class PencilHoverPreviewView: UIView {
    public override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = UIColor.systemBlue.withAlphaComponent(0.55)
        layer.cornerRadius = 1
        isUserInteractionEnabled = false
        isAccessibilityElement = false
        accessibilityElementsHidden = true
        isHidden = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("PencilHoverPreviewView is created programmatically")
    }

    /// Shows the preview at `rect` (a caret rect from the frame
    /// builder), narrowed to a 2.5pt bar at its leading edge.
    public func show(at rect: CGRect) {
        frame = CGRect(x: rect.minX, y: rect.minY, width: 2.5, height: rect.height)
        isHidden = false
    }

    /// Hides the preview (hover ended, touch began, or the hover
    /// left the text).
    public func hide() {
        isHidden = true
    }
}
