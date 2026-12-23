import CoreGraphics
import Foundation

/// Which kind of touch is driving selection. Pencil and pointer
/// (mouse/trackpad) land precisely, so they never need the loupe;
/// Pencil and pointer can hover, so they get a caret preview.
/// (`UITouchType` itself stays in the UIKit glue that maps it here.)
public enum TouchInputKind: Equatable {
    case finger
    case pencil
    case pointer

    /// Whether a press of this kind escalates to the tap-hold loupe.
    public var showsLoupe: Bool { self == .finger }

    /// Whether this kind gets a hover caret preview on hardware
    /// that supports hover (M2 iPad Pro Pencil, pointer devices).
    public var showsHoverPreview: Bool { self != .finger }
}

/// Actions the three-/two-finger productivity gestures map to
/// (issue #6). The view performs them; this is only the plan.
public enum TouchGestureAction: Equatable {
    case undo
    case redo
    case cut
    case copy
    case paste
}

/// Swipe direction for a multi-finger swipe, in view coordinates.
public enum TouchSwipeDirection: Equatable {
    case left
    case right
    case up
    case down
}

/// A multi-finger gesture, reduced to the counts/direction the
/// planner maps on. UIKit recognizers are translated into this in
/// `MetalEditorView+Touch`.
public enum TouchGestureKind: Equatable {
    case tap(touchCount: Int, tapCount: Int)
    case swipe(touchCount: Int, direction: TouchSwipeDirection)
    case pinchOut(touchCount: Int)
}

/// Which visual selection handle is being dragged: the one anchored
/// at the selection's lower bound, or at its upper bound.
public enum SelectionHandleKind: Equatable {
    case start
    case end
}

/// Pure planning for touch/Pencil selection (issue #6): turning
/// points into caret positions, taps into word/line selections,
/// long presses into loupe drags, handle drags into new selections,
/// and multi-finger gestures into edit actions.
///
/// Everything here is a value-in/value-out function of the document
/// text and `EditorFrameBuilder` line layout — no view, window or
/// gesture recognizer — so the ergonomics rules are unit-testable
/// headlessly. All indices are `Character` (grapheme cluster)
/// indices, the same unit the caret model and kestrel-core use, so
/// a tap can never land inside an emoji or a combining sequence:
/// `EditorFrameBuilder.charIndex(forLine:displayColumn:)` already
/// snaps at cluster midpoints.
public enum TouchSelectionPlanner {

    // MARK: - Point → caret

    /// Character index for a point in view coordinates: the line is
    /// floored, the column snaps at the midpoint of each grapheme
    /// (tabs included), via the frame builder. This is the single
    /// formula `MetalEditorView.charIndex(forPoint:)` delegates to,
    /// so tap placement, loupe drags, handle drags and hover
    /// previews can never disagree about where a point lands.
    public static func charIndex(
        forPoint point: CGPoint,
        in text: String,
        builder: EditorFrameBuilder,
        metrics: EditorFontMetrics,
        scrollOffset: CGPoint,
        theme: EditorFrameBuilder.Theme = .kestrelNight,
        foldMap: FoldDisplayMap? = nil
    ) -> Int {
        guard metrics.lineHeight > 0, metrics.charAdvance > 0 else { return 0 }
        let lines = builder.splitLines(text)
        let activeFoldMap: FoldDisplayMap? =
            foldMap?.logicalLineCount == lines.count ? foldMap : nil
        let rowCount = activeFoldMap?.displayRowCount ?? lines.count
        let line = max(0, min(
            Int(floor((point.y + scrollOffset.y - builder.contentInsetTop) / metrics.lineHeight)),
            max(0, rowCount - 1)))
        // Column 0 sits after the gutter strip when the theme
        // shows line numbers (issue #45) — same inset the builder
        // paints with, so taps land where glyphs are drawn.
        let leftInset = builder.textLeftInset(
            lineCount: lines.count, metrics: metrics, theme: theme)
        let column = Double(point.x + scrollOffset.x - leftInset) / metrics.charAdvance
        return builder.charIndex(
            forDisplayRow: line, displayColumn: column, in: text, foldMap: activeFoldMap)
    }

    // MARK: - Word / line ranges (double-/triple-tap)

    /// Classification of one `Character` for word selection. Code
    /// identifiers (letters, digits, `_`) form one run; a
    /// double-tap on `foo.bar` selects `foo`, not `foo.bar`, and a
    /// tap on `.` selects just the punctuation run.
    enum CharacterCategory: Equatable {
        case word
        case whitespace
        case other

        init(_ character: Character) {
            if character == "_" || character.isLetter || character.isNumber {
                self = .word
            } else if character.isWhitespace {
                self = .whitespace
            } else {
                self = .other
            }
        }
    }

    static func isLineBreak(_ character: Character) -> Bool {
        character == "\n" || character == "\r" || character == "\r\n"
    }

    /// The maximal same-category run on one line containing
    /// `charIndex` — what double-tap selects. A caret past the last
    /// character probes that character (tapping the right half of
    /// a word's last letter already lands there); a caret on an
    /// empty line selects nothing. Runs never cross a line break,
    /// and a break character itself selects alone. An emoji or
    /// other single grapheme selects itself.
    ///
    /// O(n) in the text length (the frame builder splits lines the
    /// same way today); the view signposts this on the hot path.
    public static func wordRange(at charIndex: Int, in text: String) -> Range<Int> {
        let characters = Array(text)
        guard !characters.isEmpty else { return 0..<0 }
        let clamped = max(0, min(charIndex, characters.count))
        let probe = clamped < characters.count ? clamped : characters.count - 1
        let probed = characters[probe]
        if isLineBreak(probed) {
            return probe..<(probe + 1)
        }
        let category = CharacterCategory(probed)
        var lower = probe
        while lower > 0 {
            let previous = characters[lower - 1]
            guard !isLineBreak(previous), CharacterCategory(previous) == category else { break }
            lower -= 1
        }
        var upper = probe + 1
        while upper < characters.count {
            let next = characters[upper]
            guard !isLineBreak(next), CharacterCategory(next) == category else { break }
            upper += 1
        }
        return lower..<upper
    }

    /// Index of the line containing `charIndex` (a caret on the
    /// line-break character itself belongs to the line it ends;
    /// a caret at a line's start belongs to that line).
    static func lineIndex(forCharIndex charIndex: Int, lines: [EditorFrameBuilder.TextLine]) -> Int {
        guard !lines.isEmpty else { return 0 }
        let clamped = max(0, charIndex)
        var result = lines.count - 1
        for (index, line) in lines.enumerated() where clamped >= line.startCharIndex {
            result = index
        }
        return result
    }

    /// The full line containing `charIndex`, excluding its line
    /// break — what triple-tap selects. The break is excluded so
    /// copy/cut carry line content, matching how the keyboard
    /// line motions treat a line.
    public static func lineRange(
        at charIndex: Int,
        in text: String,
        builder: EditorFrameBuilder
    ) -> Range<Int> {
        let lines = builder.splitLines(text)
        guard !lines.isEmpty else { return 0..<0 }
        let line = lines[lineIndex(forCharIndex: charIndex, lines: lines)]
        return line.startCharIndex..<(line.startCharIndex + line.text.count)
    }

    // MARK: - Loupe

    /// Same-line context for the loupe magnifier around the caret:
    /// up to `contextRadius` characters either side, tabs expanded
    /// for display, plus the caret's offset in the *displayed*
    /// string so the loupe view can draw its caret bar. Never
    /// crosses a line break.
    public static func loupeSnippet(
        in text: String,
        caretCharIndex: Int,
        builder: EditorFrameBuilder,
        contextRadius: Int = 14
    ) -> (text: String, caretOffset: Int) {
        let lines = builder.splitLines(text)
        guard !lines.isEmpty else { return ("", 0) }
        let line = lines[lineIndex(forCharIndex: caretCharIndex, lines: lines)]
        let caretInLine = max(0, min(caretCharIndex - line.startCharIndex, line.text.count))
        let radius = max(0, contextRadius)
        let lower = max(0, caretInLine - radius)
        let upper = min(line.text.count, caretInLine + radius)
        let window = String(line.text.prefix(upper).suffix(upper - lower))
        let displayCaret = builder.expandedLine(
            String(window.prefix(caretInLine - lower))).count
        return (builder.expandedLine(window), displayCaret)
    }

    // MARK: - Selection handles

    /// New `(anchor, caret)` after dragging one selection handle
    /// to `targetCharIndex`. The dragged end moves; the other end
    /// is fixed. Orientation is preserved: if the anchor was the
    /// lower end it stays the lower end, so shift-extended
    /// selections keep their direction. Dragging an end past the
    /// other end crosses (the range is `min..<max` either way),
    /// matching how system handles swap roles. The target clamps
    /// to the document bounds.
    public static func selectionAfterHandleDrag(
        kind: SelectionHandleKind,
        targetCharIndex: Int,
        selection: Range<Int>,
        anchorCharIndex: Int?,
        caretCharIndex: Int,
        textCount: Int
    ) -> (anchorCharIndex: Int, caretCharIndex: Int) {
        let target = max(0, min(targetCharIndex, textCount))
        let lower: Int
        let upper: Int
        switch kind {
        case .start:
            lower = target
            upper = selection.upperBound
        case .end:
            lower = selection.lowerBound
            upper = target
        }
        let anchorWasLower = (anchorCharIndex ?? caretCharIndex) <= caretCharIndex
        return anchorWasLower ? (lower, upper) : (upper, lower)
    }

    // MARK: - Hover preview

    /// Clamps a hover-computed candidate into the document for the
    /// Pencil/pointer caret preview. Hovering in the empty area
    /// below the last line previews the end of the document (the
    /// same clamping tap placement applies), never outside it.
    public static func hoverPreviewCharIndex(candidate: Int, textCount: Int) -> Int {
        max(0, min(candidate, textCount))
    }

    // MARK: - Multi-finger gestures

    /// The productivity-gesture map (issue #6): two-finger tap
    /// undoes (the iOS text-editing convention), three-finger tap
    /// redoes, three-finger swipes undo/redo/cut/copy, and a
    /// three-finger pinch-out pastes. Everything else — one-finger
    /// input, two-finger swipes (scrolling), four-finger gestures —
    /// is unmapped and left to its existing handling.
    public static func gestureAction(for kind: TouchGestureKind) -> TouchGestureAction? {
        switch kind {
        case .tap(let touchCount, let tapCount):
            if tapCount != 1 { return nil }
            if touchCount == 2 { return .undo }
            if touchCount == 3 { return .redo }
            return nil
        case .swipe(let touchCount, let direction):
            guard touchCount == 3 else { return nil }
            switch direction {
            case .left: return .undo
            case .right: return .redo
            case .down: return .cut
            case .up: return .copy
            }
        case .pinchOut(let touchCount):
            return touchCount == 3 ? .paste : nil
        }
    }
}

/// Counts completed taps so single/double/triple taps escalate
/// without delaying single-tap caret placement: the first tap
/// places the caret immediately (in `touchesBegan`), and each
/// further tap landing within the window and slop upgrades the
/// selection to word, then line. A drag, scroll or timeout resets
/// the sequence; after a triple tap the next tap starts fresh.
public struct TapSequenceTracker: Equatable {
    /// Seconds a follow-up tap may lag the previous one and still
    /// count as a double/triple tap.
    public var doubleTapWindow: TimeInterval
    /// Points a follow-up tap may land from the previous tap's
    /// point and still count — generous for finger landing
    /// variance, far below a deliberate retarget.
    public var tapSlop: CGFloat

    private var count = 0
    private var lastTime: TimeInterval = 0
    private var lastPoint: CGPoint = .zero

    public init(doubleTapWindow: TimeInterval = 0.35, tapSlop: CGFloat = 28) {
        self.doubleTapWindow = doubleTapWindow
        self.tapSlop = tapSlop
    }

    /// Registers a completed tap and returns the sequence length
    /// it belongs to: 1 (place caret), 2 (select word) or 3
    /// (select line). The fourth rapid tap starts a new sequence.
    public mutating func registerTap(at point: CGPoint, time: TimeInterval) -> Int {
        let withinWindow = count > 0 && time - lastTime <= doubleTapWindow && time >= lastTime
        let withinSlop = hypot(point.x - lastPoint.x, point.y - lastPoint.y) <= tapSlop
        count = (withinWindow && withinSlop) ? count + 1 : 1
        lastTime = time
        lastPoint = point
        let result = min(count, 3)
        if count >= 3 {
            count = 0
        }
        return result
    }

    /// Invalidates any in-progress sequence (drag, scroll, loupe).
    public mutating func reset() {
        count = 0
    }
}

/// State of one in-flight single-touch press — the planner half of
/// the tap / drag / tap-hold-loupe discrimination. The view feeds
/// it touchbegan/moved events and a long-press timer; it decides
/// when the press becomes a loupe drag (held still past
/// `longPressDelay`) versus an ordinary selection drag (moved
/// past `movementSlop` first). Times are `TimeInterval`s from
/// whatever clock the caller uses (`Date` reference-converted).
public struct TouchPressState: Equatable {
    /// Hold time after which a still finger becomes a loupe drag.
    public static let longPressDelay: TimeInterval = 0.35
    /// Movement that turns a press into a drag and cancels a
    /// pending loupe.
    public static let movementSlop: CGFloat = 12
    /// How far above the finger the loupe caret sits, in points,
    /// so the finger never occludes where the caret will land.
    public static let loupeVerticalOffset: CGFloat = 84

    public private(set) var isActive = false
    public private(set) var kind: TouchInputKind = .finger
    public private(set) var startPoint: CGPoint = .zero
    public private(set) var startTime: TimeInterval = 0
    public private(set) var startCharIndex: Int = 0
    public private(set) var movedBeyondSlop = false
    public private(set) var loupeActive = false

    public init() {}

    /// Begins tracking a press that landed at `charIndex`.
    public mutating func begin(kind: TouchInputKind, point: CGPoint, time: TimeInterval, charIndex: Int) {
        self.kind = kind
        startPoint = point
        startTime = time
        startCharIndex = charIndex
        movedBeyondSlop = false
        loupeActive = false
        isActive = true
    }

    /// Records movement; once past `movementSlop` from the start
    /// point the press is a drag and can no longer become a loupe.
    public mutating func updateMovement(to point: CGPoint) {
        guard isActive else { return }
        if hypot(point.x - startPoint.x, point.y - startPoint.y) > TouchPressState.movementSlop {
            movedBeyondSlop = true
        }
    }

    /// Whether the long-press timer may activate the loupe now:
    /// a still-held finger press (Pencil/pointer never loupe —
    /// they land precisely) that has not turned into a drag.
    public func shouldActivateLoupe(at time: TimeInterval) -> Bool {
        isActive && kind.showsLoupe && !movedBeyondSlop && !loupeActive
            && time - startTime >= TouchPressState.longPressDelay
    }

    /// Marks the loupe active; the caret then tracks
    /// `effectivePoint(for:)` instead of the finger point.
    public mutating func activateLoupe() {
        if isActive {
            loupeActive = true
        }
    }

    /// The point the caret tracks: while the loupe is active, the
    /// finger point shifted up by `loupeVerticalOffset` so the
    /// caret sits under the loupe bubble, clear of the finger.
    public func effectivePoint(for point: CGPoint) -> CGPoint {
        guard loupeActive else { return point }
        return CGPoint(x: point.x, y: point.y - TouchPressState.loupeVerticalOffset)
    }

    /// Ends the press (lift, cancel, second finger, scroll).
    public mutating func cancel() {
        isActive = false
        movedBeyondSlop = false
        loupeActive = false
    }
}

// MARK: - Engine geometry adapter overloads (Stage U3)

@MainActor
extension TouchSelectionPlanner {
    /// Character index for a view point using the shared engine geometry
    /// adapter (layout grapheme clusters, engine metrics/rows/gutter/wrap).
    static func charIndex(
        forPoint point: CGPoint,
        geometry: EditorGeometryAdapter,
        scrollOffset: CGPoint
    ) -> Int {
        geometry.characterIndex(forPoint: point, scrollOffset: scrollOffset)
    }

    /// Word selection range (double-tap) from the engine line model and
    /// shared grapheme boundary map without materialising the full text.
    static func wordRange(at charIndex: Int, geometry: EditorGeometryAdapter) -> Range<Int> {
        let total = geometry.characterCount
        guard total > 0 else { return 0..<0 }
        let clamped = max(0, min(charIndex, total))
        let probe = clamped < total ? clamped : total - 1
        let lineIndex = geometry.logicalLine(forCharacterIndex: probe)
        guard let lineRange = geometry.lineCharacterRange(at: lineIndex),
              let line = geometry.line(at: lineIndex)
        else { return 0..<0 }
        if probe >= lineRange.upperBound {
            // Probe sits on the line terminator (one Character for CRLF);
            // the break selects alone, matching the existing contract.
            return probe..<min(probe + 1, total)
        }
        let offset = probe - lineRange.lowerBound
        let characters = Array(line.text)
        guard offset >= 0, offset < characters.count else { return 0..<0 }
        let probed = characters[offset]
        if isLineBreak(probed) {
            return probe..<min(probe + 1, total)
        }
        let category = CharacterCategory(probed)
        var lower = offset
        while lower > 0 {
            let previous = characters[lower - 1]
            guard !isLineBreak(previous),
                  CharacterCategory(previous) == category
            else { break }
            lower -= 1
        }
        var upper = offset + 1
        while upper < characters.count {
            let next = characters[upper]
            guard !isLineBreak(next),
                  CharacterCategory(next) == category
            else { break }
            upper += 1
        }
        return (lineRange.lowerBound + lower)..<(lineRange.lowerBound + upper)
    }

    /// Full logical line containing `charIndex`, excluding its line break
    /// (triple-tap), from the engine line model.
    static func lineRange(at charIndex: Int, geometry: EditorGeometryAdapter) -> Range<Int> {
        let total = geometry.characterCount
        guard total > 0 else { return 0..<0 }
        let clamped = max(0, min(charIndex, total))
        let lineIndex = geometry.logicalLine(forCharacterIndex: clamped)
        return geometry.lineCharacterRange(at: lineIndex) ?? 0..<0
    }

    /// Same-line loupe snippet around `caretCharIndex`, using the engine
    /// line model and tab expansion; never crosses a line break.
    static func loupeSnippet(
        in geometry: EditorGeometryAdapter,
        caretCharIndex: Int,
        contextRadius: Int = 14
    ) -> (text: String, caretOffset: Int) {
        let total = geometry.characterCount
        guard total > 0 else { return ("", 0) }
        let clamped = max(0, min(caretCharIndex, total))
        let lineIndex = geometry.logicalLine(forCharacterIndex: clamped)
        guard let lineRange = geometry.lineCharacterRange(at: lineIndex),
              let line = geometry.line(at: lineIndex)
        else { return ("", 0) }
        let lineText = line.text
        let lineCharCount = lineText.count
        let caretInLine = max(0, min(clamped - lineRange.lowerBound, lineCharCount))
        let radius = max(0, contextRadius)
        let lower = max(0, caretInLine - radius)
        let upper = min(lineCharCount, caretInLine + radius)
        let window = String(lineText.prefix(upper).suffix(upper - lower))
        let expandedPrefix = geometry.expandedLine(
            String(window.prefix(caretInLine - lower)))
        let displayCaret = expandedPrefix.count
        return (geometry.expandedLine(window), displayCaret)
    }
}
