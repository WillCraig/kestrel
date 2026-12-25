import CoreText
import KestrelEditor
import KestrelRender
import KestrelText
import UIKit
import XCTest

@testable import Kestrel

/// Issue #194: breakpoint red-dot gutter markers and their coexistence
/// with run-problem gutter markers painted by `EditorFrameBuilder`.
final class BreakpointGutterTests: XCTestCase {
    private let builder = EditorFrameBuilder()
    private lazy var font: CTFont = MetalEditorView.ctFont(
        from: UIFont.monospacedSystemFont(ofSize: 17, weight: .regular))
    private lazy var metrics = EditorFontMetrics.metrics(for: font)

    private typealias Rect = (x: Float, y: Float, w: Float, h: Float)

    private func redDots(in frame: DisplayListFrame) -> [Rect] {
        frame.primitives.compactMap { primitive in
            guard case .rect(let x, let y, let w, let h, let rgba) = primitive,
                  rgba == 0xE74C3CFF else { return nil }
            return (x, y, w, h)
        }
    }

    func testBreakpointLinesPaintRedGutterDots() {
        let text = "one\ntwo\nthree"
        let frame = builder.build(
            text: text, viewportSize: CGSize(width: 300, height: 200),
            scrollOffset: .zero, caretCharIndex: 0, selection: nil,
            font: font, metrics: metrics, breakpointLines: [1, 2, 99, -1])
        let dots = redDots(in: frame)
        XCTAssertEqual(dots.count, 2, "only in-document 0-based lines paint")
        let dotSize = Float(min(max(6, metrics.lineHeight - 8), 10))
        for dot in dots {
            XCTAssertEqual(dot.x, 3)
            XCTAssertEqual(dot.w, dotSize)
            XCTAssertEqual(dot.h, dotSize)
        }
        let offset = Float(max(0, (metrics.lineHeight - CGFloat(dotSize)) / 2))
        XCTAssertEqual(
            dots[0].y, Float(builder.contentInsetTop + metrics.lineHeight) + offset,
            accuracy: 0.01)
        XCTAssertEqual(
            dots[1].y, Float(builder.contentInsetTop + metrics.lineHeight * 2) + offset,
            accuracy: 0.01)
    }

    func testHiddenLinesAndEmptyBreakpointsPaintNoDots() {
        let text = "one\ntwo\nthree"
        let empty = builder.build(
            text: text, viewportSize: CGSize(width: 300, height: 200),
            scrollOffset: .zero, caretCharIndex: 0, selection: nil,
            font: font, metrics: metrics, breakpointLines: [])
        XCTAssertTrue(redDots(in: empty).isEmpty)

        // Scrolled far past the breakpoints: dots only for visible rows.
        let long = (0..<200).map { "line \($0)" }.joined(separator: "\n")
        let scrolled = builder.build(
            text: long, viewportSize: CGSize(width: 300, height: metrics.lineHeight * 5),
            scrollOffset: CGPoint(x: 0, y: metrics.lineHeight * 100),
            caretCharIndex: 0, selection: nil, font: font, metrics: metrics,
            breakpointLines: [0, 101])
        XCTAssertEqual(redDots(in: scrolled).count, 1)
    }

    func testProblemsAndBreakpointsCoexistInGutter() {
        let frame = builder.build(
            text: "one\ntwo", viewportSize: CGSize(width: 300, height: 200),
            scrollOffset: .zero, caretCharIndex: 0, selection: nil,
            font: font, metrics: metrics,
            problemUnderlines: [
                RunProblemUnderline(lineIndex: 0, columnIndex: 0, length: 2, severity: .error),
            ],
            breakpointLines: [0, 1])
        let dots = redDots(in: frame)
        XCTAssertEqual(dots.count, 2)
        let theme = EditorFrameBuilder.Theme.kestrelNight
        let problemBars = frame.primitives.compactMap { primitive -> Rect? in
            guard case .rect(let x, let y, let w, let h, let rgba) = primitive,
                  rgba == theme.diagnosticError, x == 3, w == 4 else { return nil }
            return (x, y, w, h)
        }
        XCTAssertEqual(problemBars.count, 1, "problem gutter bar stays alongside the dot")
        XCTAssertNotEqual(dots[0].w, 4, "breakpoint marker is a dot, not the problem bar")
    }
}
