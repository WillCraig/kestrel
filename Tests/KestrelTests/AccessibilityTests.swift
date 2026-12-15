import UIKit
import XCTest

@testable import Kestrel

/// Issue #5: accessibility — VoiceOver reading content, rotors,
/// announcements, Dynamic Type/contrast/motion preferences. The
/// pure planners/extractors are tested directly; the view paths
/// are driven through the same internal entry points the touch
/// and pointer handlers call. VoiceOver itself and the system
/// accessibility toggles are not available in the test host, so
/// announcements are asserted through an injected spy and Reduce
/// Motion through the view's override seam. (XCUITests are
/// deliberately not added tonight per the round's rules.)
final class AccessibilityTests: XCTestCase {

    // MARK: - Symbol extraction

    private let swiftSample = """
    import Foundation
    struct Point { var x: Int }
    final class Solver {
        func solve(_ lines: [String]) -> Int {
            let answer = 42
            return answer
        }
        var cache: [String: Int] = [:]
    }
    func helper() {}
    let topLevel = 1
    """

    func testExtractorFindsSwiftDeclarationsWithNameRanges() {
        let symbols = TextSymbolExtractor.symbols(in: swiftSample)
        let byName = Dictionary(uniqueKeysWithValues: symbols.map { ($0.name, $0) })

        XCTAssertEqual(byName["Point"]?.kind, .struct)
        XCTAssertEqual(byName["Solver"]?.kind, .class)
        XCTAssertEqual(byName["solve"]?.kind, .method, "indented func is a method")
        XCTAssertEqual(byName["answer"]?.kind, .constant)
        XCTAssertEqual(byName["cache"]?.kind, .variable)
        XCTAssertEqual(byName["helper"]?.kind, .function)
        XCTAssertEqual(byName["topLevel"]?.kind, .constant)
        XCTAssertEqual(symbols.map(\.name).sorted(),
                       ["Point", "Solver", "answer", "cache", "helper", "solve", "topLevel"].sorted())

        for symbol in symbols {
            let name = String(swiftSample.prefix(symbol.charRange.upperBound)
                .suffix(symbol.charRange.count))
            XCTAssertEqual(name, symbol.name, "charRange must select exactly the name")
        }
    }

    func testExtractorFindsPythonDeclarationsOnlyAtModuleLevelAssignments() {
        let python = """
        def solve():
            total = 0
            return total

        class Solver:
            def step(self):
                return 1

        answer = solve()
        """
        let symbols = TextSymbolExtractor.symbols(in: python)
        XCTAssertEqual(
            symbols.map { "\($0.kind.spokenName) \($0.name)" },
            ["Function solve", "Class Solver", "Method step", "Variable answer"],
            "indented locals (total) are not jump targets")
    }

    func testExtractorFindsRustDeclarations() {
        let rust = """
        pub fn solve() -> i32 { 1 }
        struct Point { x: i32 }
        trait Grid {}
        """
        let symbols = TextSymbolExtractor.symbols(in: rust)
        XCTAssertEqual(symbols.map(\.name), ["solve", "Point", "Grid"])
        XCTAssertEqual(symbols.map(\.kind), [.function, .struct, .trait])
    }

    func testExtractorFindsJavaDeclarations() {
        // Issue #31: the AoC Java outline — class, constructor,
        // methods (incl. main/throws), record, interface — without
        // mistaking calls or keyword-led statements for decls.
        let java = """
        import java.util.List;

        public class Day01 {
            private final List<String> lines;

            public Day01(List<String> lines) {
                this.lines = lines;
            }

            public static void main(String[] args) {
                System.out.println(String.valueOf(42));
            }

            public int solvePart1() {
                return compute(lines);
            }

            private int compute(List<String> input) throws Exception {
                return 0;
            }
        }

        record Point(int x, int y) {}
        interface Grid {}
        """
        let symbols = TextSymbolExtractor.symbols(in: java)
        XCTAssertEqual(
            symbols.map { "\($0.kind.spokenName) \($0.name)" },
            [
                "Class Day01",
                "Method Day01",
                "Method main",
                "Method solvePart1",
                "Method compute",
                "Class Point",
                "Protocol Grid",
            ],
            "fields, calls (String.valueOf), and `return compute(…)` are not symbols")
    }

    func testExtractorSkipsCommentedDeclarationsAndEmptyText() {
        let commented = "// func fake() {}\n# def alsoFake():\nlet real = 1"
        XCTAssertEqual(TextSymbolExtractor.symbols(in: commented).map(\.name), ["real"])
        XCTAssertTrue(TextSymbolExtractor.symbols(in: "").isEmpty)
        XCTAssertTrue(TextSymbolExtractor.symbols(in: "just some prose\nwith no decls").isEmpty)
    }

    // MARK: - Line-by-line reading

    private let readingText = "let x = 1\nlet y = 2\n\nlet z = 3"

    private func warningOnLine2() -> EditorDiagnostic {
        EditorDiagnostic(
            severity: .warning, message: "unused variable y",
            charRange: charRange(of: "let y", in: readingText), source: "Swift")
    }

    func testLineContentReadsTextBlankLinesAndDiagnosticSuffixes() {
        let diagnostics = [warningOnLine2()]
        XCTAssertEqual(
            EditorAccessibilityPlanner.lineContent(forLine: 0, in: readingText, diagnostics: diagnostics),
            "let x = 1")
        XCTAssertEqual(
            EditorAccessibilityPlanner.lineContent(forLine: 1, in: readingText, diagnostics: diagnostics),
            "let y = 2. Warning: unused variable y")
        XCTAssertEqual(
            EditorAccessibilityPlanner.lineContent(forLine: 2, in: readingText, diagnostics: diagnostics),
            "Blank line", "an empty line must still be a reading stop")
        XCTAssertNil(
            EditorAccessibilityPlanner.lineContent(forLine: 4, in: readingText, diagnostics: diagnostics))
        XCTAssertNil(
            EditorAccessibilityPlanner.lineContent(forLine: -1, in: readingText, diagnostics: diagnostics))
    }

    func testPageContentIsRawVisibleText() {
        XCTAssertEqual(
            EditorAccessibilityPlanner.pageContent(in: readingText, visibleLines: 0..<2),
            "let x = 1\nlet y = 2")
        XCTAssertEqual(
            EditorAccessibilityPlanner.pageContent(in: readingText, visibleLines: 2..<99),
            "\nlet z = 3", "visible ranges clamp to the document")
        XCTAssertEqual(
            EditorAccessibilityPlanner.pageContent(in: readingText, visibleLines: 9..<9), "")
    }

    func testAccessibilityValueAnnouncesPositionAndLineProblems() {
        let diagnostics = [warningOnLine2()]
        let line2Start = charRange(of: "let y", in: readingText).lowerBound
        XCTAssertEqual(
            EditorAccessibilityPlanner.accessibilityValue(
                caretCharIndex: line2Start, in: readingText, diagnostics: diagnostics),
            "Line 2, column 1. 1 warning on this line")
        XCTAssertEqual(
            EditorAccessibilityPlanner.accessibilityValue(
                caretCharIndex: 0, in: readingText, diagnostics: diagnostics),
            "Line 1, column 1")
    }

    func testSpokenDescriptionsAreOneBasedAndComplete() {
        let diagnostic = EditorDiagnostic(
            severity: .error, message: "boom",
            charRange: charRange(of: "let y", in: readingText), source: "Swift")
        XCTAssertEqual(
            diagnostic.spokenDescription(in: readingText),
            "Error on line 2, column 1: boom (Swift)")

        let symbol = EditorSymbol(kind: .function, name: "solve", charRange: 5..<10)
        XCTAssertEqual(symbol.spokenDescription(in: "func solve() {}"), "Function solve, line 1")
    }

    func testUTF16RangeAccountsForSurrogatePairs() {
        let text = "😀ab\ncd"
        let diagnostic = EditorDiagnostic(severity: .hint, message: "h", charRange: 1..<2)
        XCTAssertEqual(diagnostic.utf16Range(in: text), NSRange(location: 2, length: 1),
                       "the emoji before 'a' is two UTF-16 units, and rotor ranges speak UTF-16")
    }

    // MARK: - Next/previous navigation

    private func twoDiagnostics() -> [EditorDiagnostic] {
        [
            EditorDiagnostic(severity: .warning, message: "first",
                             charRange: charRange(of: "let y", in: readingText)),
            EditorDiagnostic(severity: .error, message: "second",
                             charRange: charRange(of: "let z", in: readingText)),
        ]
    }

    func testNextDiagnosticIsStrictlyPastAndWraps() {
        let diagnostics = twoDiagnostics()
        let first = charRange(of: "let y", in: readingText).lowerBound
        let second = charRange(of: "let z", in: readingText).lowerBound

        XCTAssertEqual(EditorAccessibilityPlanner.nextDiagnostic(afterCharIndex: 0, in: diagnostics)?.message, "first")
        XCTAssertEqual(EditorAccessibilityPlanner.nextDiagnostic(afterCharIndex: first, in: diagnostics)?.message, "second",
                       "sitting on a diagnostic, next moves on")
        XCTAssertEqual(EditorAccessibilityPlanner.nextDiagnostic(afterCharIndex: second, in: diagnostics)?.message, "first",
                       "next wraps to the first diagnostic")
        XCTAssertNil(EditorAccessibilityPlanner.nextDiagnostic(afterCharIndex: 0, in: []))
    }

    func testPreviousDiagnosticWrapsAndHonoursItemStartReference() {
        let diagnostics = twoDiagnostics()
        let first = charRange(of: "let y", in: readingText).lowerBound
        let second = charRange(of: "let z", in: readingText).lowerBound

        // Reference = previous item's start (what the view passes
        // for a selected diagnostic / rotor current item).
        XCTAssertEqual(EditorAccessibilityPlanner.previousDiagnostic(beforeCharIndex: second, in: diagnostics)?.message, "first")
        XCTAssertEqual(EditorAccessibilityPlanner.previousDiagnostic(beforeCharIndex: first, in: diagnostics)?.message, "second",
                       "previous before the first wraps to the last")
        XCTAssertNil(EditorAccessibilityPlanner.previousDiagnostic(beforeCharIndex: 0, in: []))
    }

    func testNextPreviousSymbolWrap() {
        let text = "func a() {}\nfunc b() {}"
        let symbols = TextSymbolExtractor.symbols(in: text)
        XCTAssertEqual(symbols.map(\.name), ["a", "b"])
        let aStart = symbols[0].charRange.lowerBound
        let bStart = symbols[1].charRange.lowerBound
        XCTAssertEqual(EditorAccessibilityPlanner.nextSymbol(afterCharIndex: aStart, in: symbols)?.name, "b")
        XCTAssertEqual(EditorAccessibilityPlanner.nextSymbol(afterCharIndex: bStart, in: symbols)?.name, "a")
        XCTAssertEqual(EditorAccessibilityPlanner.previousSymbol(beforeCharIndex: aStart, in: symbols)?.name, "b")
        XCTAssertEqual(EditorAccessibilityPlanner.previousSymbol(beforeCharIndex: bStart, in: symbols)?.name, "a")
        XCTAssertNil(EditorAccessibilityPlanner.nextSymbol(afterCharIndex: 0, in: []))
    }

    // MARK: - Summaries and announcements

    func testSummaryPluralisation() {
        let error = EditorDiagnostic(severity: .error, message: "e", charRange: 0..<1)
        let warning = EditorDiagnostic(severity: .warning, message: "w", charRange: 0..<1)
        let info = EditorDiagnostic(severity: .information, message: "i", charRange: 0..<1)
        XCTAssertEqual(EditorAccessibilityPlanner.summary([]), "No problems")
        XCTAssertEqual(EditorAccessibilityPlanner.summary([error]), "1 error")
        XCTAssertEqual(EditorAccessibilityPlanner.summary([error, error, warning, info]),
                       "2 errors, 1 warning, 1 information message")
    }

    func testChangeAnnouncementSpeaksIncreasesAndResolutionsOnly() {
        let error1 = EditorDiagnostic(severity: .error, message: "boom", charRange: 10..<11, source: "Swift")
        let error1Shifted = EditorDiagnostic(severity: .error, message: "boom", charRange: 12..<13, source: "Swift")
        let warning = EditorDiagnostic(severity: .warning, message: "careful", charRange: 21..<22)
        let info = EditorDiagnostic(severity: .information, message: "fyi", charRange: 0..<1)

        let appeared = EditorAccessibilityPlanner.changeAnnouncement(
            old: [], new: [error1], in: readingText)
        XCTAssertEqual(appeared?.isUrgent, true)
        XCTAssertTrue(appeared?.message.contains("1 error.") ?? false)
        XCTAssertTrue(appeared?.message.contains("Error on line 2, column 1: boom (Swift)") ?? false)

        XCTAssertNil(
            EditorAccessibilityPlanner.changeAnnouncement(old: [error1], new: [error1Shifted], in: readingText),
            "same problem count with shifted ranges (typing on the line) must not re-announce")
        XCTAssertNil(
            EditorAccessibilityPlanner.changeAnnouncement(old: [], new: [info], in: readingText),
            "information-only churn is not a problem-count change")

        let moreProblems = EditorAccessibilityPlanner.changeAnnouncement(
            old: [warning], new: [warning, error1], in: readingText)
        XCTAssertEqual(moreProblems?.isUrgent, true)
        XCTAssertTrue(moreProblems?.message.contains("1 error, 1 warning.") ?? false)

        let resolved = EditorAccessibilityPlanner.changeAnnouncement(
            old: [error1], new: [], in: readingText)
        XCTAssertEqual(resolved?.message, "All problems resolved.")
        XCTAssertEqual(resolved?.isUrgent, false)
    }

    func testTaskResultAnnouncements() {
        XCTAssertEqual(
            EditorAccessibilityPlanner.taskResultAnnouncement(taskName: "Build", succeeded: true),
            EditorAccessibilityPlanner.Announcement(message: "Build finished.", isUrgent: false))
        XCTAssertEqual(
            EditorAccessibilityPlanner.taskResultAnnouncement(
                taskName: "Build", succeeded: false, detail: " 3 errors. "),
            EditorAccessibilityPlanner.Announcement(message: "Build failed. 3 errors.", isUrgent: true))
        XCTAssertEqual(
            EditorAccessibilityPlanner.taskResultAnnouncement(
                taskName: "Run tests", succeeded: true, detail: "42 passed, 0 failed.").message,
            "Run tests finished. 42 passed, 0 failed.")
    }

    // MARK: - Theme and contrast

    func testThemeResolverFollowsIncreaseContrast() {
        XCTAssertEqual(
            EditorAccessibilityThemeResolver.theme(accessibilityContrast: .high),
            .kestrelNightHighContrast)
        XCTAssertEqual(
            EditorAccessibilityThemeResolver.theme(accessibilityContrast: .normal),
            .kestrelNight)
        XCTAssertEqual(
            EditorAccessibilityThemeResolver.theme(accessibilityContrast: .unspecified),
            .kestrelNight)
    }

    func testThemeContrastRatiosMeetWCAG() {
        typealias Theme = EditorFrameBuilder.Theme
        let night = Theme.kestrelNight
        let high = Theme.kestrelNightHighContrast

        // Text on background: AAA (7:1) in both themes.
        XCTAssertGreaterThanOrEqual(Theme.contrastRatio(foreground: night.foreground, background: night.background), 7)
        XCTAssertGreaterThanOrEqual(Theme.contrastRatio(foreground: high.foreground, background: high.background), 12)

        // Foreground glyphs paint over the selection colour, so
        // that pair must meet AA for normal text (4.5:1).
        XCTAssertGreaterThanOrEqual(Theme.contrastRatio(foreground: night.foreground, background: night.selection), 4.5)
        XCTAssertGreaterThanOrEqual(Theme.contrastRatio(foreground: high.foreground, background: high.selection), 4.5)

        // Caret must read against both surfaces it crosses.
        XCTAssertGreaterThanOrEqual(Theme.contrastRatio(foreground: high.caret, background: high.background), 4.5)
        XCTAssertGreaterThanOrEqual(Theme.contrastRatio(foreground: high.caret, background: high.selection), 4.5)

        XCTAssertEqual(Theme.contrastRatio(foreground: 0x000000FF, background: 0xFFFFFFFF), 21, accuracy: 0.01)
        XCTAssertEqual(Theme.contrastRatio(foreground: 0xFFFFFFFF, background: 0xFFFFFFFF), 1, accuracy: 0.001)
    }

    func testExplicitThemeIsNotOverriddenBySystemContrast() {
        let view = MetalEditorView(text: "abc")
        let custom = EditorFrameBuilder.Theme(
            background: 0x112233FF, foreground: 0xFFFFFFFF,
            caret: 0xFF0000FF, selection: 0x445566FF)
        view.theme = custom
        view.applySystemContrastTheme()
        XCTAssertEqual(view.theme.background, custom.background,
                       "a host-set theme wins over the automatic contrast swap")
    }

    // MARK: - Reduce Motion

    func testMomentumDoesNotStartUnderReduceMotion() {
        var scroller = MomentumScroller()
        scroller.begin(velocity: CGPoint(x: 0, y: 600), reduceMotionEnabled: true)
        XCTAssertFalse(scroller.isActive)
        XCTAssertEqual(scroller.velocity, .zero)
        XCTAssertEqual(scroller.tick(dt: 1.0 / 120.0), .zero)

        scroller.begin(velocity: CGPoint(x: 0, y: 600))
        XCTAssertTrue(scroller.isActive, "without Reduce Motion the glide still starts")
    }

    func testViewMomentumStaysPutUnderReduceMotion() {
        let longText = (0..<100).map { "line\($0) with some text" }.joined(separator: "\n")
        let view = makeView(text: longText)
        view.accessibilityReduceMotionOverride = true

        view.beginMomentum(velocity: CGPoint(x: 0, y: 600))
        view.advanceMomentum(at: 10)
        XCTAssertEqual(view.scrollOffset.y, 0, "Reduce Motion: a flick ends where the finger lifted")
        XCTAssertFalse(view.momentumScroller.isActive)

        view.accessibilityReduceMotionOverride = false
        view.beginMomentum(velocity: CGPoint(x: 0, y: 600))
        view.advanceMomentum(at: 20)
        XCTAssertGreaterThan(view.scrollOffset.y, 0)
    }

    // MARK: - View: ReadingContent

    func testReadingContentLineNumbersAndContent() {
        let view = makeView(text: readingText)
        view.diagnostics = [warningOnLine2()]

        XCTAssertEqual(view.accessibilityLineNumber(for: pointForCell(in: view, line: 0, column: 2)), 0)
        XCTAssertEqual(view.accessibilityLineNumber(for: pointForCell(in: view, line: 1, column: 2)), 1)
        XCTAssertEqual(view.accessibilityLineNumber(for: CGPoint(x: 20, y: 0)), 0,
                       "above the first line clamps to line 0")
        XCTAssertEqual(view.accessibilityLineNumber(for: CGPoint(x: 20, y: 10_000)), 3,
                       "past the end clamps to the last line")

        XCTAssertEqual(view.accessibilityContent(forLineNumber: 0), "let x = 1")
        XCTAssertEqual(view.accessibilityContent(forLineNumber: 1), "let y = 2. Warning: unused variable y")
        XCTAssertEqual(view.accessibilityContent(forLineNumber: 2), "Blank line")
        XCTAssertNil(view.accessibilityContent(forLineNumber: 99))
    }

    func testReadingContentFramesAndPage() throws {
        let view = makeView(text: readingText)
        // `accessibilityFrame` converts to screen coordinates,
        // which is `.zero` for a view outside any window hierarchy;
        // host the view in the test host's window (at origin zero,
        // so screen coordinates equal the view's bounds
        // coordinates) so the assertion exercises the real
        // conversion instead of the windowless artifact.
        let window = try XCTUnwrap(hostWindow(), "test host app must have a window")
        window.addSubview(view)
        window.layoutIfNeeded()
        defer { view.removeFromSuperview() }
        let metrics = view.currentFontMetrics

        let frame = view.accessibilityFrame(forLineNumber: 1)
        XCTAssertEqual(frame.origin.y, view.builder.contentInsetTop + metrics.lineHeight, accuracy: 0.001)
        XCTAssertEqual(frame.height, metrics.lineHeight, accuracy: 0.001)
        // Column 0 sits at the text left inset — the base inset
        // plus the line-number gutter strip (issue #45), via the
        // builder's single-source inset query.
        XCTAssertEqual(
            frame.origin.x,
            view.builder.textLeftInset(
                lineCount: view.accessibilityLines().count, metrics: metrics, theme: view.theme),
            accuracy: 0.001)
        XCTAssertEqual(view.accessibilityFrame(forLineNumber: 99), .zero)

        let page = view.accessibilityPageContent()
        XCTAssertTrue(page?.contains("let x = 1") ?? false)
        XCTAssertTrue(page?.contains("let z = 3") ?? false,
                      "a 400pt viewport pages the whole short document")
    }

    func testReadingContentPageIsViewportBounded() {
        let view = makeView(text: readingText)
        let metrics = view.currentFontMetrics
        view.frame = CGRect(x: 0, y: 0, width: 400, height: metrics.lineHeight)

        let page = view.accessibilityPageContent() ?? ""
        XCTAssertTrue(page.contains("let x = 1"))
        XCTAssertFalse(page.contains("let z = 3"),
                       "page content is the visible page, not the whole file")
    }

    // MARK: - View: diagnostics announcements and value

    func testDiagnosticsChangeAnnouncesThroughInjectedAnnouncer() {
        let view = makeView(text: readingText)
        let spy = AnnouncementSpy()
        view.accessibilityAnnouncer = spy

        let error = EditorDiagnostic(
            severity: .error, message: "boom",
            charRange: charRange(of: "let y", in: readingText), source: "Swift")
        view.diagnostics = [error]
        XCTAssertEqual(spy.messages.count, 1)
        XCTAssertEqual(spy.messages.first?.priority, .high, "new errors are urgent announcements")
        XCTAssertTrue(spy.messages.first?.message.contains("1 error.") ?? false)

        view.diagnostics = [error]
        XCTAssertEqual(spy.messages.count, 1,
                       "republishing the same set must not re-announce")

        view.diagnostics = []
        XCTAssertEqual(spy.messages.count, 2)
        XCTAssertEqual(spy.messages.last?.message, "All problems resolved.")
        XCTAssertEqual(spy.messages.last?.priority, .normal)
    }

    func testAccessibilityValueIncludesProblemsOnCaretLine() {
        let view = makeView(text: readingText)
        view.diagnostics = [warningOnLine2()]
        placeCaret(in: view, charIndex: charRange(of: "let y", in: readingText).lowerBound + 2)
        XCTAssertEqual(view.accessibilityValue, "Line 2, column 3. 1 warning on this line")
    }

    // MARK: - View: rotors and custom actions

    func testRotorsExistOnlyWhenTheyHaveSomewhereToGo() {
        let view = makeView(text: "func solve() {}")
        XCTAssertEqual(view.accessibilityCustomRotors?.map(\.name), ["Symbols"])

        view.diagnostics = [EditorDiagnostic(severity: .error, message: "boom", charRange: 5..<6)]
        XCTAssertEqual(view.accessibilityCustomRotors?.map(\.name), ["Diagnostics", "Symbols"])

        let empty = makeView(text: "")
        XCTAssertEqual(empty.accessibilityCustomRotors?.map(\.name) ?? [],
                       [], "an empty document offers no rotor stops (UIKit surfaces an empty block result as nil)")
        XCTAssertEqual(empty.accessibilityCustomActions?.map(\.name) ?? [], [])
    }

    func testCustomActionsFollowDiagnosticsAndSymbols() {
        let view = makeView(text: "func solve() {}")
        XCTAssertEqual(view.makeEditorAccessibilityActions().map(\.name),
                       ["Next Symbol", "Previous Symbol"])
        XCTAssertEqual(view.accessibilityCustomActions?.map(\.name),
                       ["Next Symbol", "Previous Symbol"],
                       "actions are also published as a stored array refreshed with the value")

        view.diagnostics = [EditorDiagnostic(severity: .error, message: "boom", charRange: 5..<6)]
        XCTAssertEqual(view.accessibilityCustomActions?.map(\.name),
                       ["Next Diagnostic", "Previous Diagnostic", "Next Symbol", "Previous Symbol"])
    }

    func testDiagnosticsRotorJumpsAndReturnsUTF16TargetRange() {
        let view = makeView(text: readingText)
        let diagnostics = twoDiagnostics()
        view.diagnostics = diagnostics
        let rotor = view.accessibilityCustomRotors?.first { $0.name == "Diagnostics" }
        XCTAssertNotNil(rotor)

        let predicate = UIAccessibilityCustomRotorSearchPredicate()
        predicate.searchDirection = .next
        let result = rotor?.itemSearchBlock(predicate)

        let first = diagnostics[0].clampedCharRange(in: readingText)
        XCTAssertEqual(view.selectedRange, first, "rotor jump selects the diagnostic range")
        XCTAssertTrue(result?.targetElement === view)
        let target = result?.targetRange as? EditorTextRange
        XCTAssertEqual(target?.startOffset16, view.utf16Offset(forCharIndex: first.lowerBound))
        XCTAssertEqual(target?.endOffset16, view.utf16Offset(forCharIndex: first.upperBound))
    }

    func testDiagnosticsRotorPreviousWrapsFromFirstItem() {
        let view = makeView(text: readingText)
        let diagnostics = twoDiagnostics()
        view.diagnostics = diagnostics
        let rotor = view.accessibilityCustomRotors?.first { $0.name == "Diagnostics" }

        // Simulate the system reporting we are on the first
        // diagnostic (the range we returned last flick).
        let first = diagnostics[0]
        let current = UIAccessibilityCustomRotorItemResult(
            targetElement: view,
            targetRange: EditorTextRange(
                startOffset16: view.utf16Offset(forCharIndex: first.charRange.lowerBound),
                endOffset16: view.utf16Offset(forCharIndex: first.charRange.upperBound)))
        let predicate = UIAccessibilityCustomRotorSearchPredicate()
        predicate.currentItem = current
        predicate.searchDirection = .previous
        _ = rotor?.itemSearchBlock(predicate)

        XCTAssertEqual(view.selectedRange, diagnostics[1].charRange,
                       "previous from the first diagnostic wraps to the last")
    }

    func testSymbolsRotorJumpsToNextDeclaration() {
        let view = makeView(text: "func a() {}\nfunc b() {}")
        let rotor = view.accessibilityCustomRotors?.first { $0.name == "Symbols" }
        XCTAssertNotNil(rotor)

        let predicate = UIAccessibilityCustomRotorSearchPredicate()
        predicate.searchDirection = .next
        _ = rotor?.itemSearchBlock(predicate)
        XCTAssertEqual(view.selectedRange, view.resolvedSymbols()[0].charRange,
                       "first flick from the document start lands on the first declaration")
    }

    func testKeyboardJumpsCycleDiagnosticsAndAnnounce() {
        let view = makeView(text: readingText)
        let spy = AnnouncementSpy()
        view.accessibilityAnnouncer = spy
        let diagnostics = twoDiagnostics()
        view.diagnostics = diagnostics
        spy.messages.removeAll()

        view.goToNextDiagnostic()
        XCTAssertEqual(view.selectedRange, diagnostics[0].charRange)
        XCTAssertEqual(spy.messages.last?.message,
                       "Warning on line 2, column 1: first")

        view.goToNextDiagnostic()
        XCTAssertEqual(view.selectedRange, diagnostics[1].charRange)

        view.goToNextDiagnostic()
        XCTAssertEqual(view.selectedRange, diagnostics[0].charRange, "next wraps")

        view.goToPreviousDiagnostic()
        XCTAssertEqual(view.selectedRange, diagnostics[1].charRange,
                       "previous from the wrapped first item wraps to the last")
    }

    func testKeyboardJumpWithNoDiagnosticsAnnouncesInsteadOfFailingSilently() {
        let view = makeView(text: readingText)
        let spy = AnnouncementSpy()
        view.accessibilityAnnouncer = spy

        view.goToNextDiagnostic()
        XCTAssertEqual(spy.messages.map(\.message), ["No diagnostics."])
        XCTAssertEqual(view.caretCharIndex, 0, "caret does not move")
    }

    func testSymbolKeyboardJumpsCycleDeclarations() {
        let view = makeView(text: "func a() {}\nfunc b() {}")
        let symbols = view.resolvedSymbols()
        XCTAssertEqual(symbols.map(\.name), ["a", "b"])

        view.goToNextSymbol()
        XCTAssertEqual(view.selectedRange, symbols[0].charRange)
        view.goToNextSymbol()
        XCTAssertEqual(view.selectedRange, symbols[1].charRange)
        view.goToPreviousSymbol()
        XCTAssertEqual(view.selectedRange, symbols[0].charRange)
    }

    func testKeyCommandsIncludeAccessibilityJumps() {
        let actions = EditorKeyCommands.all.map(\.action)
        for required: EditorKeyAction in [.nextDiagnostic, .previousDiagnostic, .nextSymbol, .previousSymbol] {
            XCTAssertTrue(actions.contains(required), "missing key binding for \(required)")
        }
    }

    func testEditorIsAFocusStopForFullKeyboardAccess() {
        let view = MetalEditorView(text: "abc")
        XCTAssertTrue(view.canBecomeFocused)
        XCTAssertTrue(view.canBecomeFirstResponder)
        XCTAssertTrue(view.accessibilityTraits.contains(.causesPageTurn),
                      "page-turn trait enables continuous ReadingContent playback")
    }

    // MARK: - Helpers

    private final class AnnouncementSpy: AccessibilityAnnouncer {
        var messages: [(message: String, priority: EditorAnnouncementPriority)] = []

        func announce(_ message: String, priority: EditorAnnouncementPriority) {
            messages.append((message, priority))
        }
    }

    private func makeView(text: String) -> MetalEditorView {
        let view = MetalEditorView(text: text)
        view.frame = CGRect(x: 0, y: 0, width: 400, height: 400)
        return view
    }

    /// The test host app's key window (or any of its windows), for
    /// tests that need a real window hierarchy — screen-coordinate
    /// conversion returns `.zero` outside one.
    private func hostWindow() -> UIWindow? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let windows = scenes.flatMap(\.windows)
        return windows.first { $0.isKeyWindow } ?? windows.first
    }

    /// Char range of an ASCII needle (tests use ASCII text, where
    /// UTF-16 and character offsets coincide for the search).
    private func charRange(of needle: String, in text: String) -> Range<Int> {
        let range = (text as NSString).range(of: needle)
        return range.location..<(range.location + range.length)
    }

    private func pointForCell(in view: MetalEditorView, line: Int, column: Int) -> CGPoint {
        let metrics = view.currentFontMetrics
        return CGPoint(
            x: view.builder.contentInsetLeft + CGFloat(column) * metrics.charAdvance,
            y: view.builder.contentInsetTop + CGFloat(line) * metrics.lineHeight + metrics.lineHeight / 2)
    }

    private func placeCaret(in view: MetalEditorView, charIndex: Int) {
        let offset16 = view.utf16Offset(forCharIndex: charIndex)
        view.setSelectedTextRange(EditorTextRange(startOffset16: offset16, endOffset16: offset16))
    }
}
