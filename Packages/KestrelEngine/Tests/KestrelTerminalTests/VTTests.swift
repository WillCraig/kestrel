import XCTest
import Foundation
@testable import KestrelTerminal

final class VTTests: XCTestCase {
    private func term(_ cols: Int, _ rows: Int) -> Terminal {
        Terminal.withScrollback(cols: cols, rows: rows, scrollbackLimit: 100)
    }

    private func rowText(_ t: Terminal, _ row: Int) -> String {
        t.grid.screenRow(row)?.text ?? ""
    }

    private func assertInvariants(
        _ t: Terminal,
        cap: Int,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let g = t.grid
        XCTAssertNil(g.screenRow(g.rows), file: file, line: line)
        for r in 0..<g.rows {
            guard let row = g.screenRow(r) else {
                XCTFail("missing screen row \(r)", file: file, line: line)
                continue
            }
            XCTAssertEqual(row.cells.count, g.cols, file: file, line: line)
        }
        XCTAssertTrue(g.cursor.col >= 0 && g.cursor.col < g.cols, file: file, line: line)
        XCTAssertTrue(g.cursor.row >= 0 && g.cursor.row < g.rows, file: file, line: line)
        XCTAssertLessThanOrEqual(g.scrollbackLen, cap, file: file, line: line)
        for idx in 0..<g.scrollbackLen {
            guard let row = g.scrollbackRow(idx) else {
                XCTFail("missing scrollback row \(idx)", file: file, line: line)
                continue
            }
            XCTAssertEqual(row.cells.count, g.cols, file: file, line: line)
        }
    }

    private func isUTF8Boundary(_ bytes: [UInt8], _ offset: Int) -> Bool {
        if offset < 0 || offset > bytes.count { return false }
        if offset == bytes.count { return true }
        return bytes[offset] & 0xC0 != 0x80
    }

    // core/crates/terminal/src/vt.rs::sgr_16_256_truecolor_and_attributes
    func testSgr16_256TruecolorAndAttributes() {
        var t = term(40, 3)
        t.feedStr(
            "\u{1B}[31mR\u{1B}[91mB\u{1B}[38;5;196mM\u{1B}[38;2;1;2;3mT\u{1B}[48;5;22mG\u{1B}[48;2;9;8;7mb"
        )
        func fg(_ i: Int) -> Color {
            t.grid.cellAt(col: i, row: 0)!.style.fg
        }
        func bg(_ i: Int) -> Color {
            t.grid.cellAt(col: i, row: 0)!.style.bg
        }
        XCTAssertEqual(fg(0), .indexed(1))
        XCTAssertEqual(fg(1), .indexed(9), "bright red")
        XCTAssertEqual(fg(2), .indexed(196))
        XCTAssertEqual(fg(3), .rgb(1, 2, 3))
        XCTAssertEqual(bg(4), .indexed(22))
        XCTAssertEqual(bg(5), .rgb(9, 8, 7))

        t.feedStr("\u{1B}[1;3;4;9mX\u{1B}[38:2::10:20:30mY\u{1B}[4:3mZ\u{1B}[0mW")
        let sx = t.grid.cellAt(col: 6, row: 0)!.style
        XCTAssertTrue(sx.bold && sx.italic && sx.strikethrough)
        XCTAssertEqual(sx.underline, .single)
        let sy = t.grid.cellAt(col: 7, row: 0)!
        XCTAssertEqual(sy.style.fg, .rgb(10, 20, 30))
        XCTAssertEqual(t.grid.cellAt(col: 8, row: 0)!.style.underline, .curly)
        XCTAssertEqual(t.grid.cellAt(col: 9, row: 0)!.style, Style())

        // 39/49 restore defaults; 58 sets underline colour.
        t.feedStr("\u{1B}[31;42;58;5;99mA\u{1B}[39;49mB")
        let sa = t.grid.cellAt(col: 10, row: 0)!.style
        XCTAssertEqual(sa.fg, .indexed(1))
        XCTAssertEqual(sa.underlineColor, .indexed(99))
        let sb = t.grid.cellAt(col: 11, row: 0)!.style
        XCTAssertEqual(sb.fg, .default)
        XCTAssertEqual(sb.bg, .default)
    }

    // core/crates/terminal/src/vt.rs::cursor_motion_and_clamping
    func testCursorMotionAndClamping() {
        var t = term(10, 4)
        t.feedStr("abcdef")
        t.feedStr("\u{1B}[2D\u{1B}[1A")
        XCTAssertEqual(t.grid.cursor, CursorPos(col: 4, row: 0))
        t.feedStr("\u{1B}[999CX\u{1B}[999B")
        XCTAssertEqual(
            rowText(t, 0),
            "abcdef   X",
            "CUF clamps at the right edge"
        )
        XCTAssertEqual(t.grid.cursor.row, 3, "clamped to bottom")
        t.feedStr("\u{1B}[2;3HY")
        XCTAssertEqual(rowText(t, 1), "  Y")
        t.feedStr("\u{1B}[1GZ")
        XCTAssertEqual(rowText(t, 1), "Z Y", "CHA sets absolute column")
        // Z left the cursor at col 1; VPA to row 3 puts W beside it.
        t.feedStr("\u{1B}[3dW")
        XCTAssertEqual(rowText(t, 2), " W")
        t.feedStr("\u{1B}[5E\u{1B}[99F")
        XCTAssertEqual(t.grid.cursor.col, 0)
    }

    // core/crates/terminal/src/vt.rs::clear_display_and_line_modes
    func testClearDisplayAndLineModes() {
        var t = term(6, 3)
        t.feedStr("aaa\r\nbbb\r\nccc")
        t.feedStr("\u{1B}[2;2H\u{1B}[K")
        XCTAssertEqual(rowText(t, 1), "b")
        t.feedStr("\u{1B}[2;2H\u{1B}[1K")
        XCTAssertEqual(rowText(t, 1), "")
        t.feedStr("\u{1B}[2J")
        XCTAssertEqual(t.grid.plainText, "")
        // ED 3 also clears scrollback.
        t.feedStr("x\r\ny\r\nz\r\nw\r\nv")
        XCTAssertGreaterThan(t.grid.scrollbackLen, 0)
        t.feedStr("\u{1B}[3J")
        XCTAssertEqual(t.grid.scrollbackLen, 0)
        XCTAssertEqual(t.grid.plainText, "")
    }

    // core/crates/terminal/src/vt.rs::carriage_return_overwrites_for_progress_bars
    func testCarriageReturnOverwritesForProgressBars() {
        var t = term(20, 2)
        t.feedStr("downloading 10%\rdownloading 55%\rdownloading 100%\n")
        XCTAssertEqual(rowText(t, 0), "downloading 100%")
        // Shorter overwrite leaves the tail (real terminal semantics).
        t.feedStr("abcdef\rxy")
        XCTAssertEqual(rowText(t, 1), "xycdef")
    }

    // core/crates/terminal/src/vt.rs::newline_mode_and_ind
    func testNewlineModeAndInd() {
        var t = term(10, 4)
        t.feedStr("ab\ncd")
        XCTAssertEqual(rowText(t, 1), "cd", "LF defaults to CRLF for exec output")
        t.feedStr("\u{1B}[20lXY\nZ")
        XCTAssertEqual(rowText(t, 1), "cdXY")
        XCTAssertEqual(
            rowText(t, 2),
            "    Z",
            "mode 20 off: strict LF keeps column"
        )
        var t2 = term(10, 4)
        t2.feedStr("ab\u{1B}Dcd")
        XCTAssertEqual(rowText(t2, 1), "  cd", "IND keeps column")
        t2.feedStr("\u{1B}[20h\r\ne")
        XCTAssertEqual(rowText(t2, 2), "e")
    }

    // core/crates/terminal/src/vt.rs::autowrap_pending_and_disabled_wrap
    func testAutowrapPendingAndDisabledWrap() {
        var t = term(5, 3)
        t.feedStr("12345")
        XCTAssertEqual(t.grid.cursor.col, 4, "deferred wrap stays on last cell")
        t.feedStr("6")
        XCTAssertEqual(rowText(t, 0), "12345")
        XCTAssertEqual(rowText(t, 1), "6")
        XCTAssertTrue(t.grid.screenRow(0)!.isWrapped)
        XCTAssertEqual(t.grid.plainText, "123456")

        var t2 = term(5, 2)
        t2.feedStr("\u{1B}[?7labcdef")
        XCTAssertEqual(
            rowText(t2, 0),
            "abcdf",
            "no autowrap: last cell overwritten"
        )
        XCTAssertEqual(rowText(t2, 1), "")
    }

    // core/crates/terminal/src/vt.rs::scrollback_cap_drops_oldest
    func testScrollbackCapDropsOldest() {
        var t = Terminal.withScrollback(cols: 8, rows: 2, scrollbackLimit: 2)
        t.feedStr("one\r\ntwo\r\nthree\r\nfour\r\nfive")
        XCTAssertEqual(t.grid.scrollbackLen, 2)
        XCTAssertEqual(t.grid.scrollbackRow(0)!.text, "two")
        XCTAssertEqual(t.grid.scrollbackRow(1)!.text, "three")
        XCTAssertEqual(rowText(t, 0), "four")
        XCTAssertEqual(rowText(t, 1), "five")
        XCTAssertEqual(t.grid.plainText, "two\nthree\nfour\nfive")

        var t0 = Terminal.withScrollback(cols: 8, rows: 2, scrollbackLimit: 0)
        t0.feedStr("a\r\nb\r\nc")
        XCTAssertEqual(t0.grid.scrollbackLen, 0)
        XCTAssertEqual(t0.grid.plainText, "b\nc")
    }

    // core/crates/terminal/src/vt.rs::tab_and_backspace
    func testTabAndBackspace() {
        var t = term(20, 2)
        t.feedStr("a\tb\u{08}c")
        XCTAssertEqual(rowText(t, 0), "a       c")
    }

    // core/crates/terminal/src/vt.rs::insert_delete_erase_chars_and_lines
    func testInsertDeleteEraseCharsAndLines() {
        var t = term(8, 4)
        t.feedStr("abcd")
        t.feedStr("\u{1B}[2D\u{1B}[2@")
        XCTAssertEqual(rowText(t, 0), "ab  cd")
        t.feedStr("\u{1B}[P")
        XCTAssertEqual(rowText(t, 0), "ab cd", "DCH deletes one cell at the cursor")
        t.feedStr("\u{1B}[2X")
        XCTAssertEqual(rowText(t, 0), "ab  d", "ECH blanks two cells at the cursor")

        var t2 = term(6, 4)
        t2.feedStr("l1\r\nl2\r\nl3\r\nl4")
        t2.feedStr("\u{1B}[2;1H\u{1B}[L")
        XCTAssertEqual(rowText(t2, 1), "")
        XCTAssertEqual(rowText(t2, 2), "l2")
        t2.feedStr("\u{1B}[M")
        XCTAssertEqual(rowText(t2, 1), "l2")

        // Insert mode shifts printed glyphs right.
        var t3 = term(6, 2)
        t3.feedStr("abcd\u{1B}[3D\u{1B}[4hX")
        XCTAssertEqual(rowText(t3, 0), "aXbcd")
    }

    // core/crates/terminal/src/vt.rs::scroll_region_and_reverse_index
    func testScrollRegionAndReverseIndex() {
        var t = term(6, 5)
        t.feedStr("top\r\nr1\r\nr2\r\nr3\r\nbot")
        t.feedStr("\u{1B}[2;4r\u{1B}[4;1H\n")
        XCTAssertEqual(rowText(t, 0), "top", "outside region untouched")
        XCTAssertEqual(rowText(t, 4), "bot", "outside region untouched")
        XCTAssertEqual(rowText(t, 1), "r2", "region scrolled, r1 discarded")
        t.feedStr("\u{1B}[2;1H\u{1B}M")
        XCTAssertEqual(rowText(t, 1), "", "reverse index at top scrolls region down")
        XCTAssertEqual(rowText(t, 2), "r2")
    }

    // core/crates/terminal/src/vt.rs::save_restore_and_alt_screen
    func testSaveRestoreAndAltScreen() {
        var t = term(10, 3)
        t.feedStr("\u{1B}[31mab\u{1B}7\u{1B}[32mcd\u{1B}8X")
        // After restore cursor is after "ab" with red pen; X lands there.
        XCTAssertEqual(rowText(t, 0), "abXd")
        XCTAssertEqual(t.grid.cellAt(col: 2, row: 0)!.style.fg, .indexed(1))

        var t2 = term(10, 3)
        t2.feedStr("main")
        t2.feedStr("\u{1B}[?1049halt1\r\nhalt2\r\nhalt3\r\nhalt4")
        XCTAssertTrue(t2.grid.inAltScreen)
        XCTAssertEqual(
            t2.grid.scrollbackLen,
            0,
            "alt scrolling stays out of scrollback"
        )
        t2.feedStr("\u{1B}[?1049l")
        XCTAssertFalse(t2.grid.inAltScreen)
        XCTAssertEqual(rowText(t2, 0), "main")
        XCTAssertEqual(t2.grid.cursor.col, 4, "1049 restores cursor on exit")

        t2.feedStr("\u{1B}[?25l")
        XCTAssertFalse(t2.grid.cursorVisible)
        t2.feedStr("\u{1B}[?25h")
        XCTAssertTrue(t2.grid.cursorVisible)
    }

    // core/crates/terminal/src/vt.rs::osc_dcs_and_garbage_are_ignored_not_fatal
    func testOscDcsAndGarbageAreIgnoredNotFatal() {
        var t = term(20, 3)
        t.feed(Array("\u{1B}]0;window title\u{07}after".utf8))
        XCTAssertEqual(rowText(t, 0), "after")
        t.feed(Array("\u{1B}Pz$rg\u{1B}\\real".utf8))
        XCTAssertEqual(rowText(t, 0), "afterreal")
        t.feed([0xFF, 0xFE, 0x00, 0x1B, 0x5B, 0x39, 0x39, 0x39, 0x6D, 0x21])
        XCTAssertTrue(rowText(t, 0).hasPrefix("afterreal"))
    }

    // core/crates/terminal/src/vt.rs::split_feeds_match_whole_feed_including_utf8
    func testSplitFeedsMatchWholeFeedIncludingUTF8() {
        let payload = "\u{1B}[38;2;1;2;3mhéllo あ\u{1B}[0m wörld\r\nnext"
        var whole = term(30, 3)
        whole.feedStr(payload)
        var drip = term(30, 3)
        for byte in payload.utf8 {
            drip.feed([byte])
        }
        XCTAssertEqual(drip.grid.plainText, whole.grid.plainText)
        XCTAssertEqual(drip.grid.cursor, whole.grid.cursor)
        XCTAssertEqual(rowText(whole, 0), "héllo あ wörld")
    }

    // core/crates/terminal/src/vt.rs::wide_glyphs_pad_at_edge_and_occupy_two_cells
    func testWideGlyphsPadAtEdgeAndOccupyTwoCells() {
        var t = term(4, 3)
        t.feedStr("abcあ")
        XCTAssertEqual(rowText(t, 0), "abc")
        XCTAssertEqual(rowText(t, 1), "あ")
        var t2 = term(6, 2)
        t2.feedStr("あx")
        XCTAssertTrue(t2.grid.cellAt(col: 1, row: 0)!.isContinuation)
        XCTAssertEqual(t2.grid.cursor.col, 3)
    }

    // core/crates/terminal/src/vt.rs::resize_reflow_grow_shrink_and_rows
    func testResizeReflowGrowShrinkAndRows() {
        // Grow: wrapped lines unwrap.
        var t = Terminal.withScrollback(cols: 5, rows: 3, scrollbackLimit: 100)
        t.feedStr("abcdefghij")
        t.grid.resize(cols: 10, rows: 3)
        XCTAssertEqual(rowText(t, 0), "abcdefghij")
        XCTAssertFalse(t.grid.screenRow(0)!.isWrapped)

        // Shrink: one line wraps over more rows; scrollback absorbs overflow.
        var t2 = Terminal.withScrollback(cols: 10, rows: 2, scrollbackLimit: 100)
        t2.feedStr("abcdefghij\r\nklm")
        t2.grid.resize(cols: 4, rows: 2)
        // Logical content preserved: plain text joins soft-wrapped rows.
        XCTAssertEqual(t2.grid.plainText, "abcdefghij\nklm")

        // Row shrink spills to scrollback; grow pulls rows back.
        var t3 = Terminal.withScrollback(cols: 10, rows: 4, scrollbackLimit: 100)
        t3.feedStr("1\r\n2\r\n3\r\n4")
        t3.grid.resize(cols: 10, rows: 2)
        XCTAssertEqual(t3.grid.scrollbackLen, 2)
        XCTAssertEqual(rowText(t3, 0), "3")
        t3.grid.resize(cols: 10, rows: 4)
        XCTAssertEqual(rowText(t3, 0), "1")
        XCTAssertEqual(rowText(t3, 3), "4")
    }

    // core/crates/terminal/src/vt.rs::resize_preserves_cursor_logical_offset
    func testResizePreservesCursorLogicalOffset() {
        var t = Terminal.withScrollback(cols: 5, rows: 4, scrollbackLimit: 100)
        t.feedStr("abcdefgh")
        XCTAssertEqual(t.grid.cursor.col, 3)
        t.grid.resize(cols: 3, rows: 6)
        // Cursor was after 'h' (offset 8): row 2 (cells 6..8), col 2.
        XCTAssertEqual(t.grid.cursor, CursorPos(col: 2, row: 2))

        // Wide glyph straddling the new edge: padded, moved whole, and the
        // tracked cursor lands after it on the next row.
        var t2 = Terminal.withScrollback(cols: 4, rows: 4, scrollbackLimit: 100)
        t2.feedStr("aあ")
        t2.grid.resize(cols: 2, rows: 4)
        XCTAssertEqual(t2.grid.screenRow(0)!.text, "あ")
        XCTAssertEqual(t2.grid.cursor, CursorPos(col: 1, row: 0))
        XCTAssertEqual(t2.grid.plainText, "aあ")
    }

    // core/crates/terminal/src/vt.rs::links_detected_in_grid_rows_with_cell_ranges
    func testLinksDetectedInGridRowsWithCellRanges() {
        var t = term(60, 3)
        t.feedStr("error in src/main.rs:42:7: boom\r\nok")
        let links = t.grid.screenRowLinks(0)
        XCTAssertEqual(links.count, 1)
        XCTAssertEqual(links[0].path, "src/main.rs")
        XCTAssertEqual(links[0].line, 42)
        XCTAssertEqual(links[0].col, 7)
        XCTAssertEqual(links[0].cellStart, 9)
        let row = t.grid.screenRow(0)!.text
        let bytes = Array(row.utf8)
        XCTAssertEqual(
            utf8Slice(bytes, links[0].byteStart, links[0].byteEnd),
            "src/main.rs:42:7"
        )
        XCTAssertEqual(t.grid.allLinks().count, 1)
        XCTAssertEqual(detectLinksInText("nothing here").count, 0)
    }

    // core/crates/terminal/src/vt.rs::cargo_build_output_scenario
    func testCargoBuildOutputScenario() {
        var t = Terminal.withScrollback(cols: 100, rows: 6, scrollbackLimit: 1_000)
        t.feedStr(
            "\u{1B}[1m\u{1B}[36m   Compiling\u{1B}[0m demo v0.1.0\r\n"
                + "\u{1B}[1m\u{1B}[31merror[E0308]\u{1B}[0m: mismatched types\r\n"
                + "\u{1B}[0m \u{1B}[1m\u{1B}[94m-->\u{1B}[0m src/main.rs:12:9\r\n"
                + "\u{1B}[1m\u{1B}[31merror\u{1B}[0m: could not compile `demo`\r\n"
        )
        let all = t.grid.allLinks()
        XCTAssertEqual(all.count, 1)
        XCTAssertEqual(all[0].link.path, "src/main.rs")
        XCTAssertEqual(all[0].link.line, 12)
        XCTAssertEqual(all[0].link.col, 9)
        let plain = t.grid.plainText
        XCTAssertTrue(plain.contains("Compiling demo"))
        XCTAssertTrue(plain.contains("error[E0308]"))
        XCTAssertFalse(plain.contains("\u{1B}"))
    }

    // core/crates/terminal/src/vt.rs::ris_resets_everything
    func testRisResetsEverything() {
        var t = term(10, 3)
        t.feedStr("\u{1B}[31mabc\r\ndef\u{1B}c")
        XCTAssertEqual(t.grid.plainText, "")
        XCTAssertEqual(t.grid.pen, Style())
        XCTAssertEqual(t.grid.scrollbackLen, 0)
    }

    // core/crates/terminal/src/vt.rs::fuzz_seed_corpus_replays_without_panic
    func testFuzzSeedCorpusReplaysWithoutPanic() throws {
        let testFile = URL(fileURLWithPath: #filePath)
        let repoRoot = testFile
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let corpus = repoRoot.appendingPathComponent("core/fuzz/corpus/terminal")
        let fm = FileManager.default
        var isDir: ObjCBool = false
        XCTAssertTrue(fm.fileExists(atPath: corpus.path, isDirectory: &isDir), "fuzz seed corpus exists")
        var entries = try fm.contentsOfDirectory(at: corpus, includingPropertiesForKeys: nil)
            .filter { url in
                var directory: ObjCBool = false
                fm.fileExists(atPath: url.path, isDirectory: &directory)
                return !directory.boolValue
            }
        entries.sort { $0.lastPathComponent < $1.lastPathComponent }
        XCTAssertFalse(entries.isEmpty, "seed corpus must not be empty")
        for path in entries {
            let data = Array(try Data(contentsOf: path))
            var t = Terminal.withScrollback(cols: 37, rows: 9, scrollbackLimit: 64)
            t.feed(data)
            let g = t.grid
            XCTAssertLessThan(g.cursor.col, g.cols, "cursor col after \(path)")
            XCTAssertLessThan(g.cursor.row, g.rows, "cursor row after \(path)")
            XCTAssertLessThanOrEqual(g.scrollbackLen, 64, "scrollback cap after \(path)")
            for r in 0..<g.rows {
                XCTAssertEqual(g.screenRow(r)!.cells.count, g.cols)
            }
            _ = g.allLinks()
            _ = g.plainText
        }
    }

    // -- property tests (deterministic adaptations) ---------------------------

    // core/crates/terminal/src/vt.rs::property_tests::arbitrary_bytes_never_panic_and_keep_invariants
    func testArbitraryBytesNeverPanicAndKeepInvariants() {
        var rng = TestRNG(seed: 0x5EED_0001_2233_4455)
        for _ in 0..<128 {
            let length = rng.int(4097)
            let data = rng.bytes(length)
            let cols = rng.range(1...39)
            let rows = rng.range(1...9)
            let cap = rng.range(0...39)
            let newCols = rng.range(1...39)
            let newRows = rng.range(1...9)
            var t = Terminal.withScrollback(cols: cols, rows: rows, scrollbackLimit: cap)
            // Feed in three arbitrary chunks.
            let third = data.count / 3
            t.feed(Array(data[0..<third]))
            assertInvariants(t, cap: cap)
            t.feed(Array(data[third..<(2 * third)]))
            t.feed(Array(data[(2 * third)..<data.count]))
            assertInvariants(t, cap: cap)
            t.grid.resize(cols: newCols, rows: newRows)
            assertInvariants(t, cap: cap)
        }
    }

    // core/crates/terminal/src/vt.rs::property_tests::printable_ascii_round_trip
    func testPrintableAsciiRoundTrip() {
        var rng = TestRNG(seed: 0x5EED_0002_2233_4455)
        let printable: [Unicode.Scalar] = (0x20...0x7E).compactMap { Unicode.Scalar(UInt32($0)) }
        for _ in 0..<128 {
            let length = rng.int(200)
            var s = String()
            for _ in 0..<length {
                s.unicodeScalars.append(printable[rng.int(printable.count)])
            }
            var t = Terminal(cols: 300, rows: 3)
            t.feedStr(s)
            XCTAssertEqual(t.grid.screenRow(0)!.text, trimmedTrailingSpaces(s))
        }
    }

    // core/crates/terminal/src/vt.rs::property_tests::resize_reflow_preserves_logical_text
    func testResizeReflowPreservesLogicalText() {
        var rng = TestRNG(seed: 0x5EED_0003_2233_4455)
        let letters: [Unicode.Scalar] = Array("abcdefghijklmnopqrstuvwxyz".unicodeScalars)
        for _ in 0..<128 {
            let length = rng.int(150)
            let cols1 = rng.range(1...79)
            let cols2 = rng.range(1...79)
            let rows = rng.range(1...5)
            var s = String()
            for _ in 0..<length {
                s.unicodeScalars.append(letters[rng.int(letters.count)])
            }
            var t = Terminal.withScrollback(cols: cols1, rows: rows, scrollbackLimit: 10_000)
            t.feedStr(s)
            XCTAssertEqual(t.grid.plainText, s)
            t.grid.resize(cols: cols2, rows: rows)
            XCTAssertEqual(t.grid.plainText, s)
            // Cursor stays on its logical offset: after the text.
            let cur = t.grid.cursor
            XCTAssertTrue(cur.col < cols2 && cur.row < rows)
        }
    }

    // core/crates/terminal/src/vt.rs::property_tests::feeding_is_associative_under_splitting
    func testFeedingIsAssociativeUnderSplitting() {
        var rng = TestRNG(seed: 0x5EED_0004_2233_4455)
        let table: [UInt8] = [0x61, 0x62, 0x0D, 0x0A, 0x1B, 0x5B, 0x33, 0x31, 0x6D, 0x4B]
        for _ in 0..<128 {
            let length = rng.int(300)
            var data: [UInt8] = []
            data.reserveCapacity(length)
            for _ in 0..<length {
                data.append(table[rng.int(10)])
            }
            let split = rng.int(299)
            var whole = Terminal.withScrollback(cols: 20, rows: 5, scrollbackLimit: 100)
            whole.feed(data)
            var splitT = Terminal.withScrollback(cols: 20, rows: 5, scrollbackLimit: 100)
            let at = min(split, data.count)
            splitT.feed(Array(data[0..<at]))
            splitT.feed(Array(data[at..<data.count]))
            XCTAssertEqual(splitT.grid.plainText, whole.grid.plainText)
            XCTAssertEqual(splitT.grid.cursor, whole.grid.cursor)
        }
    }

    /// Deterministic arbitrary-bytes-never-trap sweep covering the
    /// core/fuzz/fuzz_targets/terminal.rs invariants across resize, reset,
    /// chunk splits, and link scanning.
    func testDeterministicArbitraryBytesNeverTrapSweep() {
        for value in 0...255 {
            var t = Terminal.withScrollback(cols: 13, rows: 5, scrollbackLimit: 8)
            t.feed([UInt8(value)])
            assertInvariants(t, cap: 8)
            _ = t.grid.allLinks()
            _ = t.grid.plainText
        }

        var rng = TestRNG(seed: 0xF022_5EED_0000_0001)
        for _ in 0..<256 {
            let data = rng.bytes(rng.int(1024))
            var cols = 80
            var rows = 24
            if data.count >= 2 {
                cols = Int(data[0]) % 40 + 1
                rows = Int(data[1]) % 12 + 1
            }
            let cap = 64
            var t = Terminal.withScrollback(cols: cols, rows: rows, scrollbackLimit: cap)
            let split = data.count > 2 ? Int(data[2]) % (data.count + 1) : data.count
            t.feed(Array(data[0..<split]))
            assertInvariants(t, cap: cap)
            t.feed(Array(data[split..<data.count]))
            assertInvariants(t, cap: cap)
            if data.count >= 5 {
                let newCols = Int(data[3]) % 50 + 1
                let newRows = Int(data[4]) % 16 + 1
                t.resize(cols: newCols, rows: newRows)
                assertInvariants(t, cap: cap)
                t.grid.reset()
                assertInvariants(t, cap: cap)
                t.feed(data)
                assertInvariants(t, cap: cap)
            }
            let text = String(decoding: data, as: UTF8.self)
            let textBytes = Array(text.utf8)
            for link in detectLinksInText(text) {
                XCTAssertTrue(link.byteStart <= link.byteEnd && link.byteEnd <= textBytes.count)
                XCTAssertTrue(isUTF8Boundary(textBytes, link.byteStart))
                XCTAssertTrue(isUTF8Boundary(textBytes, link.byteEnd))
            }
        }
    }
}
