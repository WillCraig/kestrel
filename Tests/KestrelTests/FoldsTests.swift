import XCTest

@testable import Kestrel

/// Issue #741 shell slice S: usable editor-owned folds through the
/// shell's core fold authority (real KestrelCore.xcframework), pure
/// display-row mapping, fold-aware rendering hit-testing, Vim fold
/// keys, navigation never resting on hidden lines, and edit/undo
/// around closed folds without text or fold corruption.
final class FoldsTests: XCTestCase {
    private let javaSource = """
    class FoldDemo {
        static int alpha(int x) {
            int a = x + 1;
            int b = a * 2;
            int c = b - 3;
            return c;
        }

        static int beta(int y) {
            return y + 1;
        }
    }
    """

    private lazy var font: CTFont = MetalEditorView.ctFont(
        from: UIFont.monospacedSystemFont(ofSize: 17, weight: .regular))
    private lazy var metrics = EditorFontMetrics.metrics(for: font)

    // MARK: - Pure display map

    func testFoldDisplayMapIdentity() {
        let map = FoldDisplayMap(logicalLineCount: 4)
        XCTAssertFalse(map.hasFolds)
        XCTAssertTrue(map.isIdentity)
        XCTAssertEqual(map.displayRowCount, 4)
        for line in 0..<4 {
            XCTAssertEqual(map.displayRow(forLogicalLine: line), line)
            XCTAssertEqual(map.logicalLine(forDisplayRow: line), line)
            XCTAssertFalse(map.isHidden(line))
        }
        XCTAssertNil(map.logicalLine(forDisplayRow: 4))
        XCTAssertNil(map.displayRow(forLogicalLine: -1))
    }

    func testFoldDisplayMapHiddenHeaderAndRoundTrips() throws {
        // Display rows 0, 3, 4, 5 out of 7 logical lines: header 0 hides
        // lines 1...2, and the last row 5 hides line 6.
        let map = FoldDisplayMap(
            logicalLines: [0, 3, 4, 5], logicalLineCount: 7)
        XCTAssertTrue(map.hasFolds)
        XCTAssertFalse(map.isIdentity)
        XCTAssertEqual(map.displayRowCount, 4)
        let first = try XCTUnwrap(map.row(at: 0))
        XCTAssertEqual(first.logicalLine, 0)
        XCTAssertEqual(first.hiddenLines, 2)
        XCTAssertEqual(first.endLine, 2)
        XCTAssertEqual(first.placeholderText, "  ... 2 lines")
        XCTAssertEqual(map.row(at: 1)?.hiddenLines, 0)
        XCTAssertTrue(map.isHidden(1))
        XCTAssertTrue(map.isHidden(2))
        XCTAssertFalse(map.isHidden(0))
        XCTAssertEqual(map.displayRow(forLogicalLine: 1), 0)
        XCTAssertEqual(map.displayRow(forLogicalLine: 2), 0)
        XCTAssertEqual(map.logicalLine(forDisplayRow: 0), 0)
        XCTAssertEqual(map.logicalLine(forDisplayRow: 1), 3)
        XCTAssertEqual(map.closedHeader(covering: 0)?.hiddenLines, 2)
        XCTAssertEqual(map.closedHeader(covering: 2)?.endLine, 2)
        XCTAssertNil(map.closedHeader(covering: 3))
        XCTAssertEqual(map.nextVisibleLine(after: 0), 3)
        XCTAssertEqual(map.previousVisibleLine(before: 3), 0)
        XCTAssertEqual(map.rows.map(\.hiddenLines), [2, 0, 0, 1])
        XCTAssertEqual(map.row(at: 3)?.placeholderText, "  ... 1 line")
        XCTAssertEqual(map.row(at: 3)?.endLine, 6)
    }

    // MARK: - Core fold authority (syntax folds, actions, edit/undo)

    func testControllerSyntaxFoldsCloseOpenToggleAndAll() throws {
        let controller = EditorFoldController()
        _ = controller.synchronize(text: javaSource, filename: "Folds.java")
        XCTAssertTrue(controller.isActive)
        XCTAssertFalse(controller.hasClosedFolds,
                       "syntax folds install open by default (identity map)")
        XCTAssertTrue(controller.map.isIdentity)

        // Line 1 is the `alpha` method body's opening brace line; its
        // block is a multi-line Java syntax fold.
        XCTAssertTrue(controller.applyFoldAction("close", line: 1),
                      "closing a syntax fold changes the display map")
        XCTAssertTrue(controller.hasClosedFolds)
        let closedRows = controller.map.rows.map {
            "row \($0.displayRow): logical \($0.logicalLine) hidden \($0.hiddenLines) end \($0.endLine.map(String.init) ?? "-")"
        }.joined(separator: "; ")
        let map = controller.map
        XCTAssertLessThan(map.displayRowCount, map.logicalLineCount)
        let header = try XCTUnwrap(map.closedHeader(covering: 1),
                                   "line 1 should be inside a closed syntax fold: \(closedRows)")
        XCTAssertEqual(header.logicalLine, 1, closedRows)
        XCTAssertGreaterThan(header.hiddenLines, 0, closedRows)
        XCTAssertTrue(map.isHidden(2), closedRows)
        XCTAssertEqual(map.displayRow(forLogicalLine: 2),
                       map.displayRow(forLogicalLine: 1), closedRows)

        // `open` restores the identity map.
        XCTAssertTrue(controller.applyFoldAction("open", line: 1))
        XCTAssertFalse(controller.hasClosedFolds)
        XCTAssertTrue(controller.map.isIdentity)

        // `toggle` closes and opens again.
        XCTAssertTrue(controller.applyFoldAction("toggle", line: 1))
        XCTAssertTrue(controller.hasClosedFolds)
        XCTAssertTrue(controller.applyFoldAction("toggle", line: 1))
        XCTAssertFalse(controller.hasClosedFolds)

        // `close_all` (zM) / `open_all` (zR) work on syntax ranges.
        XCTAssertTrue(controller.applyFoldAction("close_all", line: 0))
        XCTAssertTrue(controller.hasClosedFolds)
        XCTAssertLessThan(controller.map.displayRowCount, controller.map.logicalLineCount)
        XCTAssertTrue(controller.applyFoldAction("open_all", line: 0))
        XCTAssertFalse(controller.hasClosedFolds)

        // Fold actions on a language-less / plain-text document are a
        // no-op, never corrupting the map.
        let plain = EditorFoldController()
        _ = plain.synchronize(text: "one\ntwo\nthree", filename: "notes.txt")
        XCTAssertFalse(plain.applyFoldAction("close", line: 0))
        XCTAssertFalse(plain.hasClosedFolds)
        XCTAssertTrue(plain.map.isIdentity)
    }

    func testControllerEditAndUndoOutsideFoldPreserveClosedFold() throws {
        let controller = EditorFoldController()
        _ = controller.synchronize(text: javaSource, filename: "Folds.java")
        XCTAssertTrue(controller.applyFoldAction("close", line: 1))
        let before = controller.map
        let header = try XCTUnwrap(before.closedHeader(covering: 1))
        let hiddenBefore = header.hiddenLines

        // Insert a comment line above the whole class (edit outside
        // the fold): core remaps fold identity; the fold stays closed
        // and shifts down one logical line.
        let edited = "// header note\n" + javaSource
        XCTAssertTrue(controller.synchronize(text: edited, filename: "Folds.java"),
                      "shifted closed fold changes the display mapping")
        let afterEdit = controller.map
        let shifted = try XCTUnwrap(afterEdit.closedHeader(covering: 2),
                                    "fold header should move from line 1 to line 2")
        XCTAssertEqual(shifted.logicalLine, 2)
        XCTAssertEqual(shifted.hiddenLines, hiddenBefore)
        XCTAssertTrue(afterEdit.isHidden(3))
        XCTAssertFalse(afterEdit.isHidden(1), "the new comment line is visible")

        // Undo the edit by restoring the original text: the fold maps
        // back to line 1 with the same closed state/span.
        XCTAssertTrue(controller.synchronize(text: javaSource, filename: "Folds.java"))
        let afterUndo = controller.map
        let restored = try XCTUnwrap(afterUndo.closedHeader(covering: 1))
        XCTAssertEqual(restored.logicalLine, 1)
        XCTAssertEqual(restored.hiddenLines, hiddenBefore)
        XCTAssertTrue(afterUndo.isHidden(2))
    }

    func testControllerEditInsideHiddenFoldOpensItWithoutCorruptingText() throws {
        let controller = EditorFoldController()
        _ = controller.synchronize(text: javaSource, filename: "Folds.java")
        XCTAssertTrue(controller.applyFoldAction("close", line: 1))
        XCTAssertTrue(controller.hasClosedFolds)

        // Programmatic edit to a hidden body line (the UI cannot do
        // this; core's edit-opens-fold contract must open the fold
        // before applying, matching the new text exactly).
        let edited = javaSource.replacingOccurrences(
            of: "int b = a * 2;", with: "int b = a * 3;")
        XCTAssertTrue(controller.synchronize(text: edited, filename: "Folds.java"))
        XCTAssertEqual(controller.map.logicalLineCount, 12)
        // The edit-opens-fold contract opened the covering fold before
        // applying, so the edited line is visible (identity map) and
        // the core buffer carries the exact new text.
        let dbgRows = controller.map.rows.map {
            "row \($0.displayRow) logical \($0.logicalLine) hidden \($0.hiddenLines) end \($0.endLine.map(String.init) ?? "-")"
        }.joined(separator: "; ")
        XCTAssertEqual(controller.currentText, edited)
        XCTAssertTrue(controller.map.isIdentity, dbgRows)
    }

    func testControllerLargeDocumentDegradesToIdentity() {
        let controller = EditorFoldController()
        let big = String(repeating: "x\n", count: EditorFoldController.maximumBytes / 2 + 10)
        _ = controller.synchronize(text: big, filename: "Folds.java")
        XCTAssertFalse(controller.isActive)
        XCTAssertFalse(controller.hasClosedFolds)
        XCTAssertTrue(controller.map.isIdentity)
    }

    // MARK: - Frame builder rendering / hit-testing

    func testBuilderDrawsPlaceholderGutterIndicatorAndSkipHiddenRows() throws {
        let text = "func a() {\n    one()\n    two()\n}\nlet z = 3"
        let map = FoldDisplayMap(
            logicalLines: [0, 4], logicalLineCount: 5)
        let theme = EditorFrameBuilder.Theme.draculaColorful
        let builder = EditorFrameBuilder()
        let frame = builder.build(
            text: text,
            viewportSize: CGSize(width: 400, height: 300),
            scrollOffset: .zero, caretCharIndex: 0, selection: nil,
            font: font, metrics: metrics, theme: theme,
            precomputedLines: builder.splitLines(text), foldMap: map)

        let glyphRuns = frame.primitives.compactMap { primitive -> (Float, Float, [EncodedGlyph])? in
            if case .glyphRun(let x, let y, _, let glyphs) = primitive {
                return (x, y, glyphs)
            }
            return nil
        }
        let allGlyphIDs = glyphRuns.flatMap { $0.2.map(\.glyphID) }
        // The placeholder suffix is shaped after the header text in the
        // placeholder colour (glyph ids here are CoreText glyphs, so the
        // run is identified by colour and x position past the header).
        let placeholderColor = theme.foldPlaceholder != 0
            ? theme.foldPlaceholder : theme.lineNumberForeground
        let headerExpandedCount = builder.expandedLine("func a() {").count
        let suffixStart = builder.textLeftInset(
            lineCount: 5, metrics: metrics, theme: theme)
            + CGFloat(headerExpandedCount) * metrics.charAdvance
        let suffixRuns = glyphRuns.filter { run in
            let (x, y, glyphs) = run
            let isPlaceholderColor = frame.primitives.contains { primitive in
                if case .glyphRun(_, _, let rgba, let runGlyphs) = primitive {
                    return rgba == placeholderColor && runGlyphs == glyphs
                }
                return false
            }
            return isPlaceholderColor && CGFloat(x) >= suffixStart - 0.5
                && abs(CGFloat(y) - (builder.contentInsetTop + metrics.ascent)) < 0.5
        }
        XCTAssertFalse(suffixRuns.isEmpty,
                       "placeholder suffix run should be painted after the header")
        // Only two display rows are shaped (header + trailing line),
        // never the three hidden body rows.
        let distinctBaselines = Set(glyphRuns.map { Int(($0.1 * 10).rounded()) })
        XCTAssertEqual(distinctBaselines.count, 2,
                       "hidden rows are never shaped: baselines \(distinctBaselines)")

        // Placeholder suffix colour is the theme placeholder colour.
        let placeholderRuns = frame.primitives.compactMap {
            if case .glyphRun(_, _, let rgba, _) = $0,
               rgba == (theme.foldPlaceholder != 0 ? theme.foldPlaceholder : theme.lineNumberForeground) {
                return rgba
            }
            return nil
        }
        XCTAssertFalse(placeholderRuns.isEmpty, "placeholder suffix uses fold placeholder colour")

        // Closed-fold background rect uses currentLine fallback.
        let foldBg = theme.foldBackground ?? theme.currentLine ?? theme.gutterBackground
        XCTAssertTrue(frame.primitives.contains {
            if case .rect(0, _, let w, _, let rgba) = $0 {
                return rgba == foldBg && w == 400
            }
            return false
        }, "closed header gets a full-width fold background row")

        // Content height collapses to display-row count.
        let size = builder.contentSize(text: text, metrics: metrics, theme: theme, foldMap: map)
        XCTAssertEqual(
            size.height,
            builder.contentInsetTop * 2 + 2 * metrics.lineHeight, accuracy: 0.01)

        // Caret rect for a line after the fold maps to display row 1.
        let caretRect = builder.caretRect(
            text: text, caretCharIndex: (text as NSString).range(of: "let z").location,
            scrollOffset: .zero, metrics: metrics, theme: theme, foldMap: map)
        // Char index in Characters (no multibyte here), line 4 -> display row 1.
        let line4Start = builder.splitLines(text)[4].startCharIndex
        XCTAssertEqual(builder.lineAndCharacterColumn(forCharIndex: line4Start, in: text).line, 4)
        XCTAssertEqual(caretRect.minY,
                       builder.contentInsetTop + metrics.lineHeight, accuracy: 0.01)
        _ = caretRect
    }

    func testBuilderHitTestingResolvesDisplayRowsOnly() {
        let text = "func a() {\n    one()\n    two()\n}\nlet z = 3"
        let map = FoldDisplayMap(logicalLines: [0, 4], logicalLineCount: 5)
        let builder = EditorFrameBuilder()
        let theme = EditorFrameBuilder.Theme.draculaColorful
        let leftInset = builder.textLeftInset(
            lineCount: 5, metrics: metrics, theme: theme)
        // Row 1 is display row for logical line 4 (`let z = 3`).
        let point = CGPoint(
            x: leftInset + CGFloat(metrics.charAdvance) * 4, y: builder.contentInsetTop + metrics.lineHeight)
        let index = TouchSelectionPlanner.charIndex(
            forPoint: point, in: text, builder: builder, metrics: metrics,
            scrollOffset: .zero, theme: theme, foldMap: map)
        let (line, column) = builder.lineAndCharacterColumn(forCharIndex: index, in: text)
        XCTAssertEqual(line, 4, "tapping row 1 must land on the visible line after the fold")
        XCTAssertEqual(column, 4)
        XCTAssertFalse(map.isHidden(line))
    }

    // MARK: - View: Vim fold keys, navigation, search reveal, tap

    private func hostWindow() -> UIWindow? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let windows = scenes.flatMap(\.windows)
        return windows.first { $0.isKeyWindow } ?? windows.first
    }

    private func makeView(
        text: String, filename: String = "Folds.java", vim: Bool = true
    ) -> MetalEditorView {
        let view = MetalEditorView(text: text)
        view.bounds = CGRect(x: 0, y: 0, width: 600, height: 800)
        view.applySettingsTheme(.draculaColorful, explicitly: true)
        view.highlightFilename = filename
        view.vimFilename = "/tmp/\(filename)"
        _ = view.syncFoldsForCurrentText()
        if vim {
            view.vimEnabled = true
            XCTAssertNotNil(view.vimController)
        }
        return view
    }

    private func feed(_ view: MetalEditorView, _ keys: String) {
        for character in keys {
            _ = view.feedVimKey(.char(character))
        }
    }

    private func caretLine(in view: MetalEditorView) -> Int {
        EditorFrameBuilder().lineAndCharacterColumn(
            forCharIndex: view.caretCharIndex, in: view.text).line
    }

    func testViewVimZcCloseNavigateVisibleZoOpenAndPlaceholder() throws {
        let view = makeView(text: javaSource)
        XCTAssertTrue(view.foldMap.isIdentity)
        // Move to line 1 (`alpha` body header) and close with zc.
        feed(view, "jzc")
        XCTAssertTrue(view.foldMap.hasFolds, "zc must apply core fold_action")
        let closedMap = view.foldMap
        let header = try XCTUnwrap(closedMap.closedHeader(covering: 1))
        XCTAssertEqual(header.logicalLine, 1)
        let hidden = header.hiddenLines
        XCTAssertGreaterThan(hidden, 0)
        XCTAssertTrue(closedMap.isHidden(2))
        XCTAssertEqual(caretLine(in: view), 1, "cursor snaps to the fold header")
        XCTAssertFalse(closedMap.isHidden(caretLine(in: view)))
        let value = try XCTUnwrap(view.accessibilityValue)
        XCTAssertTrue(value.contains("Fold, \(hidden) line\(hidden == 1 ? "" : "s") hidden"),
                      "accessibility value reports closed fold state: \(value)")

        // `j` crosses the closed fold to the next visible logical line,
        // never resting on a hidden line.
        let foldEnd = try XCTUnwrap(header.endLine)
        feed(view, "j")
        let lineAfterJ = caretLine(in: view)
        XCTAssertGreaterThan(lineAfterJ, foldEnd,
                             "j from a closed header lands after the fold")
        XCTAssertFalse(view.foldMap.isHidden(lineAfterJ))

        // `k` returns to the fold header (still closed).
        feed(view, "k")
        XCTAssertEqual(caretLine(in: view), 1)
        XCTAssertTrue(view.foldMap.hasFolds)

        // `zo` opens the fold and restores all rows.
        feed(view, "zo")
        XCTAssertFalse(view.foldMap.hasFolds)
        XCTAssertTrue(view.foldMap.isIdentity)
        XCTAssertFalse(view.accessibilityValue?.contains("hidden") ?? false)

        // `za` toggles closed then open.
        feed(view, "za")
        XCTAssertTrue(view.foldMap.hasFolds)
        feed(view, "za")
        XCTAssertFalse(view.foldMap.hasFolds)

        // `zM` closes all, `zR` opens all.
        feed(view, "zM")
        XCTAssertTrue(view.foldMap.hasFolds)
        feed(view, "zR")
        XCTAssertFalse(view.foldMap.hasFolds)
    }

    func testViewSearchIntoClosedFoldRevealsInsteadOfLandingHidden() throws {
        let view = makeView(text: javaSource)
        feed(view, "jzc")
        let map = view.foldMap
        let header = try XCTUnwrap(map.closedHeader(covering: 1))
        let hiddenTargetLine = min(header.logicalLine + 1, header.endLine ?? 2)
        XCTAssertTrue(map.isHidden(hiddenTargetLine))
        // Search for a word inside the hidden fold (`int b`).
        feed(view, "/")
        for character in "int b" { _ = view.feedVimKey(.char(character)) }
        _ = view.feedVimKey(.enter)
        XCTAssertFalse(view.foldMap.hasFolds,
                       "a class-B search landing reveals the covering fold")
        let landing = caretLine(in: view)
        XCTAssertFalse(view.foldMap.isHidden(landing))
        XCTAssertTrue(view.text.split(separator: "\n", omittingEmptySubsequences: false)
            .indices.contains(landing))
        XCTAssertTrue(view.text.split(separator: "\n", omittingEmptySubsequences: false)[landing]
            .contains("int b"),
            "search landing sits on the match line, not the fold header")
    }

    func testViewSearchAndProgrammaticRevealOnClosedFoldHeaderOpenIt() throws {
        // Core `reveal_line` encloses the fold's header line too, so a
        // class-B landing or programmatic jump onto a closed fold's
        // header opens that fold.
        let searchView = makeView(text: javaSource)
        feed(searchView, "jzc")
        XCTAssertTrue(searchView.foldMap.hasFolds)
        feed(searchView, "/")
        for character in "alpha" { _ = searchView.feedVimKey(.char(character)) }
        _ = searchView.feedVimKey(.enter)
        XCTAssertFalse(searchView.foldMap.hasFolds,
                       "search landing on a closed fold header reveals it")
        XCTAssertEqual(caretLine(in: searchView), 1)

        let markView = makeView(text: javaSource)
        feed(markView, "jma")
        feed(markView, "zc")
        XCTAssertTrue(markView.foldMap.hasFolds)
        feed(markView, "gg")
        feed(markView, "'a")
        XCTAssertFalse(markView.foldMap.hasFolds,
                       "mark landing on a closed fold header reveals it")
        XCTAssertEqual(caretLine(in: markView), 1)

        let revealView = makeView(text: javaSource)
        feed(revealView, "jzc")
        XCTAssertTrue(revealView.foldMap.hasFolds)
        revealView.reveal(line: 2, column: 1)
        XCTAssertFalse(revealView.foldMap.hasFolds,
                       "programmatic jump to a closed fold header reveals it")
    }

    func testViewVerticalStepAcrossFoldPreservesGoalColumn() throws {
        let source = """
        class X {
            void a() {
                x
                y
            }
            int after = 1234567890;
        }

        """
        let view = makeView(text: source, filename: "X.java")
        let builder = EditorFrameBuilder()
        let lines = builder.splitLines(source)
        let headerEnd = lines[1].startCharIndex + lines[1].text.count
        view.applyCaretSelection(index: headerEnd, anchor: nil)
        feed(view, "zc")
        XCTAssertTrue(view.foldMap.hasFolds)
        let before = builder.lineAndDisplayColumn(
            forCharIndex: view.caretCharIndex, in: view.text)
        XCTAssertEqual(before.line, 1)
        feed(view, "j")
        let after = builder.lineAndDisplayColumn(
            forCharIndex: view.caretCharIndex, in: view.text)
        XCTAssertEqual(after.line, 5, "j steps over the closed fold")
        XCTAssertEqual(after.column, before.column,
                       "j across a closed fold keeps the goal column, not the hidden line's clamp")
    }

    func testViewHeaderOnlyColumnEditKeepsClosedFold() throws {
        let view = makeView(text: javaSource, vim: false)
        let headerLine = 1
        let headerStart = EditorFrameBuilder().splitLines(javaSource)[headerLine].startCharIndex
        XCTAssertTrue(view.applyFoldActionInView("close", line: headerLine))
        XCTAssertTrue(view.foldMap.hasFolds)
        // A single-line column edit on the visible fold header must not
        // open the fold (no hidden text is touched).
        view.performColumnEdit(ranges: [headerStart..<(headerStart + 1)], insertions: ["X"])
        XCTAssertTrue(view.foldMap.hasFolds,
                      "editing only the visible fold header keeps it closed")
        XCTAssertNotNil(view.foldMap.closedHeader(covering: headerLine))
    }

    func testViewRevealSelectionSpanningClosedFoldRevealsBothEndpoints() throws {
        let view = makeView(text: javaSource, vim: false)
        XCTAssertTrue(view.applyFoldActionInView("close", line: 1))
        XCTAssertTrue(view.foldMap.hasFolds)
        let lines = EditorFrameBuilder().splitLines(javaSource)
        let hiddenEnd = lines[2].startCharIndex + lines[2].text.count
        view.reveal(
            line: 1, column: 1,
            selectionRange: 0..<hiddenEnd)
        XCTAssertFalse(view.foldMap.hasFolds,
                       "a selection ending inside a closed fold reveals it")
        XCTAssertEqual(view.selectedRange, 0..<hiddenEnd)
    }

    func testViewRevealColumnIsCharacterColumnOnTabbedLine() {
        let view = makeView(text: "\tfoo\nbar", filename: "a.txt", vim: false)
        view.reveal(line: 1, column: 2)
        XCTAssertEqual(view.caretCharIndex, 1, "column 2 is after the leading tab")
        view.reveal(line: 1, column: 5)
        XCTAssertEqual(view.caretCharIndex, 4, "column 5 is the end of the line")
    }

    func testViewTapOnFoldIndicatorOpensClosedFold() throws {
        let view = makeView(text: javaSource)
        feed(view, "jzc")
        let map = view.foldMap
        let header = try XCTUnwrap(map.rows.first { $0.isClosedHeader })
        let theme = view.theme
        let leftInset = EditorFrameBuilder().textLeftInset(
            lineCount: EditorFrameBuilder().splitLines(view.text).count,
            metrics: view.currentFontMetrics, theme: theme)
        let gutterW = leftInset - EditorFrameBuilder().contentInsetLeft
        XCTAssertGreaterThan(gutterW, 0, "fixture theme shows line numbers")
        let y = EditorFrameBuilder().contentInsetTop
            + CGFloat(header.displayRow) * view.currentFontMetrics.lineHeight
            + view.currentFontMetrics.lineHeight / 2
            - view.scrollOffset.y
        let point = CGPoint(x: 2, y: y)
        XCTAssertEqual(view.foldToggleTarget(forPoint: point), header.logicalLine)
        XCTAssertTrue(view.toggleFoldAtTap(headerLine: header.logicalLine))
        XCTAssertFalse(view.foldMap.hasFolds, "tapping the + indicator opens the fold")
    }

    func testViewEditAndUndoWithOpenWindowPreserveFoldAndText() throws {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 700, height: 900))
        let view = makeView(text: javaSource)
        view.frame = window.bounds
        window.addSubview(view)
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
        }
        feed(view, "jzc")
        XCTAssertTrue(view.foldMap.hasFolds)
        let headerBefore = try XCTUnwrap(view.foldMap.closedHeader(covering: 1))
        let hiddenBefore = headerBefore.hiddenLines

        // Move to the top and insert a line outside the fold (plain
        // Swift edit path because Vim is off for this insertion).
        view.vimEnabled = false
        view.applyCaretSelection(index: 0, anchor: nil)
        view.insertText("// note\n")
        XCTAssertEqual(view.text.split(separator: "\n", omittingEmptySubsequences: false).count, 13)
        XCTAssertTrue(view.foldMap.hasFolds, "edit outside the fold keeps it closed")
        let headerAfter = try XCTUnwrap(view.foldMap.closedHeader(covering: 2))
        XCTAssertEqual(headerAfter.logicalLine, 2)
        XCTAssertEqual(headerAfter.hiddenLines, hiddenBefore)
        XCTAssertTrue(view.foldMap.isHidden(3))

        // Undo restores the text and maps the closed fold back.
        let undo = try XCTUnwrap(view.undoManager)
        undo.undo()
        XCTAssertEqual(view.text, javaSource)
        XCTAssertTrue(view.foldMap.hasFolds)
        let restored = try XCTUnwrap(view.foldMap.closedHeader(covering: 1))
        XCTAssertEqual(restored.logicalLine, 1)
        XCTAssertEqual(restored.hiddenLines, hiddenBefore)

        // Redo applies again and the fold is still consistent.
        undo.redo()
        XCTAssertEqual(view.text, "// note\n" + javaSource)
        XCTAssertTrue(view.foldMap.hasFolds)
        XCTAssertTrue(view.foldMap.isHidden(3))
    }

    // MARK: - Master bounce regressions (six findings)

    func testViewMarkJumpIntoClosedFoldRevealsForQuoteAndBacktick() throws {
        let view = makeView(text: javaSource)
        // Put mark `a` on line 4 (`int b = a * 2;`) while the fold is open.
        feed(view, "4j")
        XCTAssertEqual(caretLine(in: view), 4)
        feed(view, "ma")
        // Close the fold at the method header; line 4 is now hidden.
        feed(view, "ggjzc")
        XCTAssertTrue(view.foldMap.hasFolds)
        XCTAssertTrue(view.foldMap.isHidden(4))

        // `'a` (prefix then mark char) must reveal, not snap to the header.
        feed(view, "'a")
        XCTAssertFalse(view.foldMap.hasFolds,
                       "'a landing inside a closed fold must reveal via open_at_cursor")
        XCTAssertEqual(caretLine(in: view), 4)

        // Close again and test the exact-position backtick jump.
        feed(view, "ggjzc")
        XCTAssertTrue(view.foldMap.hasFolds)
        XCTAssertTrue(view.foldMap.isHidden(4))
        feed(view, "`a")
        XCTAssertFalse(view.foldMap.hasFolds,
                       "`a landing inside a closed fold must reveal via open_at_cursor")
        XCTAssertEqual(caretLine(in: view), 4)
    }

    func testDisplayLinkPollsDeferredSyntaxFoldAfterEdit() throws {
        let base = "class Grow {\n    void a() {\n    }\n}\n"
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 700, height: 900))
        let view = makeView(text: base, filename: "Grow.java", vim: false)
        view.frame = window.bounds
        window.addSubview(view)
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
        }
        // Insert a brand-new multi-line method body through the normal
        // edit path: its syntax fold range is committed by a deferred
        // incremental parse that only display-link polling refreshes.
        let closeIndex = try XCTUnwrap(
            base.distance(from: base.startIndex, to: base.lastIndex(of: "}")!))
        view.applyCaretSelection(index: closeIndex, anchor: nil)
        view.insertText("\n    void b() {\n        int x = 1;\n    }\n")
        // Less than the ~0.53s caret-blink render interval: the old
        // needsFrame-gated tick never ran again in this window.
        RunLoop.main.run(until: Date().addingTimeInterval(0.35))

        view.applyCaretSelection(index: 0, anchor: nil)
        view.vimEnabled = true
        XCTAssertNotNil(view.vimController)
        let lines = EditorFrameBuilder().splitLines(view.text)
        let headerLine = try XCTUnwrap(lines.firstIndex { $0.text.contains("void b") })
        for _ in 0..<headerLine { _ = view.feedVimKey(.char("j")) }
        XCTAssertEqual(caretLine(in: view), headerLine)
        feed(view, "zc")
        XCTAssertTrue(view.foldMap.hasFolds,
                      "deferred parse folds should be installed before zc")
        let header = try XCTUnwrap(view.foldMap.closedHeader(covering: headerLine))
        XCTAssertGreaterThan(header.hiddenLines, 0)
    }

    func testControllerFoldedLargeDocumentTypingDoesNotWalkAllRows() throws {
        let header = "class Big {\n    static void foldMe() {\n        int a = 1;\n        int b = 2;\n        return;\n    }\n"
        let body = String(repeating: "    int x = 1;\n", count: 12_000)
        let source = header + body + "}\n"
        XCTAssertLessThanOrEqual(source.utf8.count, EditorFoldController.maximumBytes)
        let controller = EditorFoldController()
        _ = controller.synchronize(text: source, filename: "Big.java")
        XCTAssertTrue(controller.applyFoldAction("close", line: 1))
        XCTAssertTrue(controller.hasClosedFolds)
        XCTAssertGreaterThan(controller.map.displayRowCount, 11_000)
        let hidden = try XCTUnwrap(controller.map.closedHeader(covering: 1)).hiddenLines
        let rebuildsAfterFold = controller.fullMapRebuildCount

        let markerRange = try XCTUnwrap(source.range(of: "    int x = 1;\n"))
        let start = Date()
        for index in 0..<20 {
            let edited = source.replacingCharacters(
                in: markerRange, with: "    int x = 1; // typing \(index)\n")
            _ = controller.synchronize(text: edited, filename: "Big.java")
        }
        let elapsed = Date().timeIntervalSince(start)
        print("folded large-doc 20 edits: \(elapsed)s")
        XCTAssertEqual(
            controller.fullMapRebuildCount, rebuildsAfterFold,
            "typing on a visible line must not re-walk every display row")
        XCTAssertLessThan(elapsed, 5.0,
                          "20 folded large-document edits took \(elapsed)s")
        XCTAssertTrue(controller.hasClosedFolds)
        XCTAssertEqual(controller.map.displayRowCount,
                       controller.map.logicalLineCount - hidden)

        // An edit that changes the visible row count still rebuilds the
        // map from core (cache is invalidated, not stale).
        _ = controller.synchronize(text: source + "\n", filename: "Big.java")
        XCTAssertGreaterThan(controller.fullMapRebuildCount, rebuildsAfterFold)
    }

    func testContentSizeIncludesClosedFoldPlaceholderWidth() throws {
        let header = "a very long header line that fills the right edge of the viewport {"
        let text = header + "\n    one\n    two\n}\n"
        let map = FoldDisplayMap(logicalLines: [0, 4], logicalLineCount: 5)
        let builder = EditorFrameBuilder()
        let theme = EditorFrameBuilder.Theme.draculaColorful
        let row = try XCTUnwrap(map.row(at: 0))
        XCTAssertTrue(row.isClosedHeader)
        let size = builder.contentSize(text: text, metrics: metrics, theme: theme, foldMap: map)
        let leftInset = builder.textLeftInset(lineCount: 5, metrics: metrics, theme: theme)
        let expectedColumns = header.count + row.placeholderText.count
        let expectedWidth = leftInset + CGFloat(expectedColumns) * metrics.charAdvance
            + builder.contentInsetLeft
        XCTAssertEqual(size.width, expectedWidth, accuracy: 0.01)
        let headerOnlyWidth = leftInset + CGFloat(header.count) * metrics.charAdvance
            + builder.contentInsetLeft
        XCTAssertGreaterThan(size.width, headerOnlyWidth,
                             "placeholder suffix width must be scrollable")
        XCTAssertEqual(size.height,
                       builder.contentInsetTop * 2 + 2 * metrics.lineHeight,
                       accuracy: 0.01)
    }

    func testCancelledTouchClearsFoldTogglePressFlag() {
        let view = makeView(text: javaSource, vim: false)
        view.foldTogglePressActive = true
        view.cancelActiveTouchPress()
        XCTAssertFalse(view.foldTogglePressActive,
                       "a cancelled fold tap must not swallow the next touch")
    }

    func testAccessibilityReadingUsesDisplayRowsWithClosedFold() throws {
        let view = makeView(text: javaSource)
        let window = try XCTUnwrap(hostWindow(), "test host app must have a window")
        window.addSubview(view)
        window.layoutIfNeeded()
        defer { view.removeFromSuperview() }
        feed(view, "jzc")
        let map = view.foldMap
        XCTAssertTrue(map.hasFolds)
        let betaRowIndex = try XCTUnwrap(
            map.rows.firstIndex { $0.logicalLine == 8 })
        let betaRow = map.rows[betaRowIndex]
        let metrics = view.currentFontMetrics
        let point = CGPoint(
            x: 80,
            y: view.builder.contentInsetTop
                + CGFloat(betaRow.displayRow) * metrics.lineHeight
                + metrics.lineHeight / 2 - view.scrollOffset.y)
        XCTAssertEqual(view.accessibilityLineNumber(for: point), betaRow.displayRow)
        let content = try XCTUnwrap(
            view.accessibilityContent(forLineNumber: betaRow.displayRow))
        XCTAssertTrue(content.contains("static int beta"),
                      "display row \(betaRow.displayRow) maps to its visible logical line")
        // Display row 1 is the closed fold header (logical line 1), not
        // hidden line 2; content and frame use the same display-row space.
        let headerContent = try XCTUnwrap(view.accessibilityContent(forLineNumber: 1))
        XCTAssertTrue(headerContent.contains("static int alpha"))
        let frame = view.accessibilityFrame(forLineNumber: betaRow.displayRow)
        let nextRow = try XCTUnwrap(map.row(at: betaRow.displayRow + 1))
        let nextFrame = view.accessibilityFrame(forLineNumber: nextRow.displayRow)
        XCTAssertEqual(nextFrame.minY - frame.minY, metrics.lineHeight, accuracy: 0.01)
        let page = try XCTUnwrap(view.accessibilityPageContent())
        XCTAssertTrue(page.contains("static int beta"))
        XCTAssertFalse(page.contains("int a = x + 1"),
                       "hidden lines are not read by VoiceOver paging")
    }

    // MARK: - Re-master bounce regressions (fix slice 2)

    private let twoEqualFoldSource = """
    func a() {
        let a1 = 1
        let a2 = 2
        let a3 = 3
    }

    func b() {
        let b1 = 1
        let b2 = 2
        let b3 = 3
    }
    """

    func testFoldActionEqualRowCountSwapRebuildsMap() throws {
        let controller = EditorFoldController()
        _ = controller.synchronize(text: twoEqualFoldSource, filename: "Two.swift")
        // zM closes both equal-size top-level sibling folds.
        XCTAssertTrue(controller.applyFoldAction("close_all", line: 0))
        XCTAssertEqual(controller.map.rows.map(\.logicalLine), [0, 5, 6])
        // zo on `a`'s header opens only `a`.
        XCTAssertTrue(controller.applyFoldAction("open", line: 0))
        let beforeSwap = controller.map
        XCTAssertEqual(beforeSwap.rows.map(\.logicalLine),
                       [0, 1, 2, 3, 4, 5, 6])
        XCTAssertFalse(beforeSwap.isHidden(1))
        // zx (`update`) on `b`'s header clears manual overrides (closing
        // `a`) and reveals `b`. Core swaps the hidden ranges while the
        // visible row count stays 7; the shell map must still rebuild.
        XCTAssertTrue(controller.applyFoldAction("update", line: 6),
                      "equal-display-row-count fold swap must report changed")
        let afterSwap = controller.map
        XCTAssertEqual(afterSwap.displayRowCount, beforeSwap.displayRowCount,
                       "regression premise: display row count is equal across the swap")
        XCTAssertEqual(afterSwap.rows.map(\.logicalLine),
                       [0, 5, 6, 7, 8, 9, 10])
        XCTAssertTrue(afterSwap.isHidden(1), "`a` is closed again after zx")
        XCTAssertFalse(afterSwap.isHidden(7), "`b` is revealed open after zx")
        XCTAssertEqual(afterSwap.closedHeader(covering: 0)?.logicalLine, 0)
        XCTAssertNil(afterSwap.closedHeader(covering: 6))
    }

    /// Builds the mark-jump scenario: mark `a` on hidden line 4, fold
    /// closed at line 1, caret on the fold header, `'` prefix armed.
    private func makeArmedMarkScenario() throws -> MetalEditorView {
        let view = makeView(text: javaSource)
        feed(view, "4j")
        XCTAssertEqual(caretLine(in: view), 4)
        feed(view, "ma")
        feed(view, "ggjzc")
        XCTAssertTrue(view.foldMap.hasFolds)
        XCTAssertTrue(view.foldMap.isHidden(4))
        XCTAssertEqual(caretLine(in: view), 1)
        feed(view, "'")
        XCTAssertTrue(view.pendingMarkLanding)
        return view
    }

    private func assertArmedMarkReveals(
        _ view: MetalEditorView, path: String,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        XCTAssertTrue(view.pendingMarkLanding,
                      "\(path): empty-key refresh that preserves core pending_mark must keep shell prefix",
                      file: file, line: line)
        feed(view, "a")
        XCTAssertFalse(view.foldMap.hasFolds,
                       "\(path): mark jump should reveal the covering fold",
                       file: file, line: line)
        XCTAssertEqual(caretLine(in: view), 4,
                       "\(path): mark jump should land on the marked line",
                       file: file, line: line)
    }

    func testPendingMarkLandingSurvivesCaretSyncAndReveals() throws {
        let view = try makeArmedMarkScenario()
        // Tap/caret sync path: setCaret -> syncCursorToVimIfNeeded ->
        // controller.refresh -> applyVimSnapshot with no fed keys (core
        // set_cursor keeps pending_mark). Move caret to line 0 via the
        // shell caret API, not a Vim key.
        view.applyCaretSelection(index: 0, anchor: nil)
        XCTAssertEqual(caretLine(in: view), 0)
        XCTAssertTrue(view.foldMap.hasFolds)
        assertArmedMarkReveals(view, path: "caret sync")
    }

    func testPendingMarkLandingSurvivesMarkSavedModifiedAndVimrcRefresh() throws {
        let savedView = try makeArmedMarkScenario()
        savedView.markVimSaved()
        assertArmedMarkReveals(savedView, path: "markVimSaved")

        let modifiedView = try makeArmedMarkScenario()
        modifiedView.markVimModified()
        assertArmedMarkReveals(modifiedView, path: "markVimModified")

        let vimrcView = try makeArmedMarkScenario()
        let diagnostics = vimrcView.loadVimrc("set number\n")
        XCTAssertTrue(diagnostics.isEmpty)
        assertArmedMarkReveals(vimrcView, path: "loadVimrc(user)")

        // The shipped-config reload no longer raw-feeds
        // `:set highlightedyank<CR>`; core's shipped load preserves
        // pending_mark, and the shell mirror resyncs from status
        // `pending_mark` so the armed mark landing still reveals.
        let shippedView = try makeArmedMarkScenario()
        let shippedDiagnostics = shippedView.loadVimrc(nil)
        XCTAssertTrue(shippedDiagnostics.isEmpty)
        assertArmedMarkReveals(shippedView, path: "loadVimrc(shipped)")
    }

    func testShippedVimrcResetResyncsShellMarkMirrorFromCoreStatus() throws {
        // Normal: pressing `'` arms core pending_mark; shipped reset
        // preserves it (no raw setup feed) and the shell mirror
        // resyncs from status `pending_mark`.
        let normalView = makeView(text: javaSource)
        feed(normalView, "'")
        XCTAssertTrue(normalView.pendingMarkLanding)
        _ = normalView.loadVimrc(nil)
        XCTAssertTrue(normalView.pendingMarkLanding,
                      "core pending_mark survives shipped reset")
        XCTAssertFalse(normalView.revealNextLanding)

        // Insert with no core pending_mark: a stale shell mirror is
        // cleared by the status resync.
        let insertView = makeView(text: javaSource)
        feed(insertView, "i")
        XCTAssertEqual(insertView.vimController?.lastSnapshot?.mode, .insert)
        insertView.pendingMarkLanding = true
        insertView.revealNextLanding = true
        _ = insertView.loadVimrc(nil)
        XCTAssertFalse(insertView.pendingMarkLanding,
                       "resync clears stale shell mirror when core pending_mark is nil")
        XCTAssertFalse(insertView.revealNextLanding)

        // Insert `<C-o>'` resumes Insert with core pending_mark still
        // set; shipped reset preserves it and the mirror resyncs to
        // armed from status `pending_mark`.
        let ctrlOView = makeView(text: javaSource)
        _ = ctrlOView.feedVimKey(.char("i"))
        _ = ctrlOView.feedVimKey(.ctrl("o"))
        _ = ctrlOView.feedVimKey(.char("'"))
        XCTAssertEqual(ctrlOView.vimController?.lastSnapshot?.mode, .insert)
        XCTAssertEqual(ctrlOView.vimController?.lastSnapshot?.pendingMark, "'")
        _ = ctrlOView.loadVimrc(nil)
        XCTAssertTrue(ctrlOView.pendingMarkLanding,
                      "Insert <C-o>' pending mark survives shipped reset via status resync")
    }

    func testShippedVimrcResetClearsMappingTimeoutStaleMarkPrefixInInsert() throws {
        // Exact mapping-timeout repro: shorten timeout + `'` mapping to
        // Insert, with a longer `'x` mapping so `'` buffers; timeout poll
        // maps `'` -> `i` (Insert) while shell pendingMarkLanding stays
        // armed (core pending_mark is None there).
        let view = makeView(text: javaSource)
        let diagnostics = view.loadVimrc(
            "set timeoutlen=20\nnnoremap ' i\nnnoremap 'x <Nop>\n")
        XCTAssertTrue(diagnostics.isEmpty, "test vimrc should parse: \(diagnostics)")
        XCTAssertEqual(view.vimController?.lastSnapshot?.mode, .normal)
        feed(view, "'")
        XCTAssertTrue(view.pendingMarkLanding)
        XCTAssertEqual(view.vimController?.lastSnapshot?.mode, .normal,
                       "exact prefix is buffered for longer mapping")
        RunLoop.main.run(until: Date().addingTimeInterval(0.25))
        XCTAssertEqual(view.vimController?.lastSnapshot?.mode, .insert,
                       "timeout flushes exact `'` mapping -> Insert")
        XCTAssertTrue(view.pendingMarkLanding,
                      "shell mirror was armed before mapping resolved")

        _ = view.loadVimrc(nil)

        XCTAssertFalse(view.pendingMarkLanding,
                       "reset clears stale shell mirror in Insert (core pending_mark is None)")
        XCTAssertFalse(view.revealNextLanding)
        // Next Insert character is ordinary insertion, not consumed as a
        // mark-landing key that arms a fold reveal.
        let before = view.text
        _ = view.feedVimKey(.char("x"))
        XCTAssertEqual(view.vimController?.lastSnapshot?.mode, .insert)
        XCTAssertEqual(view.text.count, before.count + 1)
        XCTAssertFalse(view.pendingMarkLanding)
        XCTAssertFalse(view.revealNextLanding)
    }

    func testShippedVimrcResetNormalPreservesLastVisualForGv() throws {
        let view = makeView(text: javaSource)
        feed(view, "vll")
        XCTAssertEqual(view.vimController?.lastSnapshot?.mode, .visual)
        _ = view.feedVimKey(.esc)
        XCTAssertEqual(view.vimController?.lastSnapshot?.mode, .normal)

        _ = view.loadVimrc(nil)

        // Main parity: Normal reset raw `:set` ex leaves text intact and
        // keeps last_visual, so `gv` reselects.
        XCTAssertEqual(view.text, javaSource)
        feed(view, "gv")
        XCTAssertEqual(view.vimController?.lastSnapshot?.mode, .visual,
                       "gv must reselect last visual selection after Normal reset")
        XCTAssertFalse(view.selectedRange.isEmpty,
                       "gv reselects the previous visual range")
    }

    func testShippedVimrcResetVisualLinePreservesGvAndVisualMarks() throws {
        let view = makeView(text: javaSource)
        feed(view, "2jVj")
        XCTAssertEqual(view.vimController?.lastSnapshot?.mode, .visualLine)

        _ = view.loadVimrc(nil)

        // Reset loads in place: text unchanged, the live VisualLine
        // session and its last-visual/marks survive (no raw ex feed).
        XCTAssertEqual(view.text, javaSource)
        XCTAssertEqual(view.vimController?.lastSnapshot?.mode, .visualLine)
        XCTAssertFalse(view.selectedRange.isEmpty)
        _ = view.feedVimKey(.esc)
        XCTAssertEqual(view.vimController?.lastSnapshot?.mode, .normal)
        feed(view, "gv")
        XCTAssertEqual(view.vimController?.lastSnapshot?.mode, .visualLine,
                       "gv must reselect the visual-line selection after reset")
        XCTAssertFalse(view.selectedRange.isEmpty)
        _ = view.feedVimKey(.esc)
        feed(view, "gg")
        feed(view, "'<")
        XCTAssertEqual(caretLine(in: view), 2,
                       "'< mark must point to the visual selection start after reset")
    }

    func testShippedVimrcResetInInsertModePreservesMainSessionUndoAndModified() throws {
        let view = makeView(text: javaSource)
        XCTAssertEqual(view.vimController?.lastSnapshot?.modified, false)
        feed(view, "i")
        XCTAssertEqual(view.vimController?.lastSnapshot?.mode, .insert)
        XCTAssertFalse(view.pendingMarkLanding)
        XCTAssertFalse(view.revealNextLanding)

        _ = view.loadVimrc(nil)

        // Shipped reset loads in place: no raw setup feed is inserted,
        // and the live Insert session stays open.
        XCTAssertEqual(view.text, javaSource)
        XCTAssertEqual(view.vimController?.lastSnapshot?.mode, .insert)
        XCTAssertEqual(view.vimController?.lastSnapshot?.modified, false)
        XCTAssertFalse(view.pendingMarkLanding)
        XCTAssertFalse(view.revealNextLanding)

        // Typing continues in the same Insert session; Esc commits one
        // undo step and Vim `u` restores the pre-reset clean text.
        _ = view.feedVimKey(.char("X"))
        XCTAssertEqual(view.text, "X" + javaSource)
        _ = view.feedVimKey(.esc)
        XCTAssertEqual(view.vimController?.lastSnapshot?.mode, .normal)
        XCTAssertEqual(view.vimController?.lastSnapshot?.modified, true,
                       "Esc must commit the main-mode Insert session")
        feed(view, "u")
        XCTAssertEqual(view.text, javaSource,
                       "undo must restore the pre-reset clean text")
        // Shipped config itself enables `highlightedyank` (no raw ex
        // setup feed needed).
        var yankEffects: [VimEffect] = []
        view.onVimEffects = { effects, _ in yankEffects.append(contentsOf: effects) }
        feed(view, "yiw")
        XCTAssertTrue(yankEffects.contains { effect in
            if case .yankHighlight = effect { return true }
            return false
        }, "shipped config enables highlightedyank natively")
    }

    func testShippedVimrcResetInReplaceModePreservesMainSessionUndoAndModified() throws {
        let view = makeView(text: javaSource)
        feed(view, "R")
        XCTAssertEqual(view.vimController?.lastSnapshot?.mode, .replace)
        XCTAssertFalse(view.pendingMarkLanding)
        XCTAssertFalse(view.revealNextLanding)

        _ = view.loadVimrc(nil)

        XCTAssertEqual(view.text, javaSource,
                       "shipped reset leaves the Replace buffer untouched")
        XCTAssertEqual(view.vimController?.lastSnapshot?.mode, .replace)
        XCTAssertFalse(view.pendingMarkLanding)
        XCTAssertFalse(view.revealNextLanding)

        // Typing continues in Replace; Esc commits and undo restores.
        _ = view.feedVimKey(.char("X"))
        XCTAssertEqual(view.text, "X" + String(javaSource.dropFirst()))
        _ = view.feedVimKey(.esc)
        XCTAssertEqual(view.vimController?.lastSnapshot?.mode, .normal)
        XCTAssertEqual(view.vimController?.lastSnapshot?.modified, true)
        feed(view, "u")
        XCTAssertEqual(view.text, javaSource,
                       "undo restores the pre-reset text after Replace session commit")
    }

    func testShippedVimrcResetInInsertModeOnDirtyBufferUndoRestoresDirtyText() throws {
        let view = makeView(text: javaSource)
        view.vimEnabled = false
        view.applyCaretSelection(index: 0, anchor: nil)
        view.insertText("// dirty\n")
        let dirtyText = view.text
        XCTAssertEqual(dirtyText, "// dirty\n" + javaSource)
        view.vimEnabled = true
        XCTAssertNotNil(view.vimController)
        XCTAssertEqual(view.vimController?.lastSnapshot?.modified, true)
        feed(view, "ggi")
        XCTAssertEqual(view.vimController?.lastSnapshot?.mode, .insert)

        _ = view.loadVimrc(nil)

        XCTAssertEqual(view.text, dirtyText)
        XCTAssertEqual(view.vimController?.lastSnapshot?.mode, .insert)
        _ = view.feedVimKey(.char("X"))
        XCTAssertEqual(view.text, "X" + dirtyText)
        _ = view.feedVimKey(.esc)
        XCTAssertEqual(view.vimController?.lastSnapshot?.mode, .normal)
        XCTAssertEqual(view.vimController?.lastSnapshot?.modified, true)
        feed(view, "u")
        XCTAssertEqual(view.text, dirtyText,
                       "undo must restore the dirty pre-reset text, not skip past it")
    }

    func testShippedVimrcResetDirtyBufferPreservesTextUndoMarksAndFolds() throws {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 700, height: 900))
        let view = makeView(text: javaSource)
        view.frame = window.bounds
        window.addSubview(view)
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        // Dirty the buffer through the plain shell edit path, then
        // re-enable Vim on the edited text.
        view.vimEnabled = false
        view.applyCaretSelection(index: 0, anchor: nil)
        view.insertText("// dirty\n")
        let dirtyText = view.text
        XCTAssertEqual(dirtyText, "// dirty\n" + javaSource)
        view.vimEnabled = true
        XCTAssertNotNil(view.vimController)
        // Mark line 5 (original line 4) before closing the alpha fold
        // shifted to line 2 (original line 1). The insert left the
        // caret on line 1, so go to line 0 first.
        feed(view, "gg5jma")
        feed(view, "gg2jzc")
        XCTAssertTrue(view.foldMap.hasFolds)
        XCTAssertTrue(view.foldMap.isHidden(5))
        XCTAssertEqual(view.vimController?.lastSnapshot?.modified, true,
                       "dirty buffer should be modified before reset")

        _ = view.loadVimrc(nil)

        // Dirty-buffer shipped reset loads in place: text unchanged,
        // still modified, Normal mode, undo history preserved, dirty
        // state not lost.
        XCTAssertEqual(view.text, dirtyText)
        XCTAssertEqual(view.vimController?.lastSnapshot?.modified, true)
        XCTAssertEqual(view.vimController?.lastSnapshot?.mode, .normal)
        XCTAssertEqual(view.undoManager?.canUndo, true,
                       "dirty buffer undo history preserved across reset")
        // Mark and closed fold survive the shipped reset: `'a` jumps
        // to the marked hidden line and reveals the fold.
        XCTAssertTrue(view.foldMap.hasFolds)
        feed(view, "'a")
        XCTAssertFalse(view.foldMap.hasFolds,
                       "mark on hidden line survives reset and reveals fold")
        XCTAssertEqual(caretLine(in: view), 5)
        // Shipped reset added no undo step: one undo restores pre-edit text.
        view.undoManager?.undo()
        XCTAssertEqual(view.text, javaSource)
        // Shipped config enables highlightedyank natively.
        var yankEffects: [VimEffect] = []
        view.onVimEffects = { effects, _ in yankEffects.append(contentsOf: effects) }
        feed(view, "yiw")
        XCTAssertTrue(yankEffects.contains { effect in
            if case .yankHighlight = effect { return true }
            return false
        }, "shipped config enables highlightedyank natively")
    }

    func testPendingMarkLandingSurvivesMappingTimeoutPollFlush() throws {
        let view = makeView(text: javaSource)
        let diagnostics = view.loadVimrc("set timeoutlen=20\nnnoremap 'x <Nop>\n")
        XCTAssertTrue(diagnostics.isEmpty, "test vimrc should parse cleanly: \(diagnostics)")
        feed(view, "4j")
        XCTAssertEqual(caretLine(in: view), 4)
        feed(view, "ma")
        feed(view, "ggjzc")
        XCTAssertTrue(view.foldMap.hasFolds)
        XCTAssertTrue(view.foldMap.isHidden(4))
        feed(view, "'")
        XCTAssertTrue(view.pendingMarkLanding)
        // Let the mapping-timeout poll flush the `'`-prefixed mapping to
        // a literal pending mark prefix; the poll snapshot has no fed
        // keys and must not clear the shell prefix.
        RunLoop.main.run(until: Date().addingTimeInterval(0.25))
        assertArmedMarkReveals(view, path: "mapping timeout poll")
    }

    func testPendingMarkLandingClearedByExternalSync() throws {
        let view = makeView(text: javaSource)
        feed(view, "jzc")
        XCTAssertTrue(view.foldMap.hasFolds)
        XCTAssertTrue(view.foldMap.isHidden(2))
        XCTAssertEqual(caretLine(in: view), 1)
        // Arm the two-key mark prefix, then let an external text sync
        // (like undo/touch edit) apply a snapshot with no fed key; core
        // drops its pending mark prefix there.
        feed(view, "'")
        XCTAssertTrue(view.pendingMarkLanding)
        view.text = javaSource + "\n// external edit\n"
        XCTAssertFalse(view.pendingMarkLanding,
                       "external snapshot must clear pending mark prefix")
        XCTAssertTrue(view.foldMap.hasFolds)
        XCTAssertEqual(caretLine(in: view), 1)
        // A plain `j` must step over the closed fold to the next visible
        // line, NOT be consumed as a mark character that reveals the fold.
        feed(view, "j")
        XCTAssertTrue(view.foldMap.hasFolds,
                      "j must step over the closed fold, not reveal it")
        XCTAssertEqual(caretLine(in: view), 7)
        XCTAssertFalse(view.foldMap.isHidden(caretLine(in: view)))
    }

    func testDecodeFoldEffectFixtureCarriesActionLineCount() {
        let json = """
        [{"kind":"fold","action":"close","line":3,"count":2},
         {"kind":"fold","action":"open","line":0,"count":null}]
        """
        let effects = VimBridge.decodeEffects(json)
        XCTAssertEqual(effects, [
            .fold(action: "close", line: 3, count: 2),
            .fold(action: "open", line: 0, count: nil),
        ])
    }

}
