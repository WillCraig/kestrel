import KestrelBuffer
import KestrelTestSupport
import XCTest

@testable import KestrelEditor

private func parityCursors(_ positions: [Int]) -> SelectionSet {
    var s = SelectionSet()
    for p in positions { s.add(.cursor(p)) }
    return s
}

private func parityRanges(_ ranges: [(Int, Int)]) -> SelectionSet {
    var s = SelectionSet()
    for (a, b) in ranges { s.add(Selection(anchor: a, head: b)) }
    return s
}

private func parityCursorPositions(_ set: SelectionSet) -> [Int] {
    set.asSlice.map { s in
        XCTAssertEqual(s.anchor, s.head)
        return s.head
    }
}

/// Ports the remaining edit.rs tests (core/crates/editor/src/edit.rs).
final class EditParityTests: XCTestCase {
    // core/crates/editor/src/edit.rs::grapheme_deletion_with_cursors_inside_one_cluster_never_overlaps
    func testGraphemeDeletionWithCursorsInsideOneClusterNeverOverlaps() throws {
        let family = "👨\u{200D}👩\u{200D}👧\u{200D}👦"
        var buffer = Buffer.fromText(family)
        let outcome = try EditEngine.backspace(&buffer, selections: parityCursors([2, 5]))
        XCTAssertEqual(buffer.lenChars, 2)
        XCTAssertEqual(parityCursorPositions(outcome.selections), [0])
        outcome.transaction.applyInverse(&buffer)
        XCTAssertEqual(buffer.text, family)

        var buffer2 = Buffer.fromText(family)
        let outcome2 = try EditEngine.deleteForward(&buffer2, selections: parityCursors([1, 4]))
        XCTAssertEqual(buffer2.lenChars, 1)
        XCTAssertEqual(parityCursorPositions(outcome2.selections), [1])
        outcome2.transaction.applyInverse(&buffer2)
        XCTAssertEqual(buffer2.text, family)
    }

    // core/crates/editor/src/edit.rs::delete_forward_merges_cursors_brought_together
    func testDeleteForwardMergesCursorsBroughtTogether() throws {
        var buffer = Buffer.fromText("abcd")
        let outcome = try EditEngine.deleteForward(&buffer, selections: parityCursors([1, 2]))
        XCTAssertEqual(buffer.text, "ad")
        XCTAssertEqual(parityCursorPositions(outcome.selections), [1])
    }

    // core/crates/editor/src/edit.rs::delete_forward_at_end_of_buffer_is_noop
    func testDeleteForwardAtEndOfBufferIsNoop() throws {
        var buffer = Buffer.fromText("ab")
        let outcome = try EditEngine.deleteForward(&buffer, selections: parityCursors([1, 2]))
        XCTAssertEqual(buffer.text, "a")
        XCTAssertEqual(parityCursorPositions(outcome.selections), [1])
    }

    // core/crates/editor/src/edit.rs::paste_distributes_lines_per_cursor
    func testPasteDistributesLinesPerCursor() throws {
        var buffer = Buffer.fromText("x y")
        let outcome = try EditEngine.paste(
            &buffer, selections: parityCursors([0, 2]), clipboard: "aa\nbb\n")
        XCTAssertEqual(buffer.text, "aax bby")
        XCTAssertEqual(parityCursorPositions(outcome.selections), [2, 6])
    }

    // core/crates/editor/src/edit.rs::paste_distributes_crlf_lines
    func testPasteDistributesCrlfLines() throws {
        var buffer = Buffer.fromText("..")
        let outcome = try EditEngine.paste(
            &buffer, selections: parityCursors([0, 1]), clipboard: "a\r\nb\r\n")
        XCTAssertEqual(buffer.text, "a.b.")
        XCTAssertEqual(parityCursorPositions(outcome.selections), [1, 3])
    }

    // core/crates/editor/src/edit.rs::paste_distributes_cr_and_mixed_lines
    func testPasteDistributesCrAndMixedLines() throws {
        var buffer = Buffer.fromText("..")
        let outcome = try EditEngine.paste(
            &buffer, selections: parityCursors([0, 1]), clipboard: "a\rb\r")
        XCTAssertEqual(buffer.text, "a.b.")
        XCTAssertEqual(parityCursorPositions(outcome.selections), [1, 3])

        var buffer2 = Buffer.fromText("...")
        let outcome2 = try EditEngine.paste(
            &buffer2, selections: parityCursors([0, 1, 2]), clipboard: "a\rb\nc\r\n")
        XCTAssertEqual(buffer2.text, "a.b.c.")
        XCTAssertEqual(parityCursorPositions(outcome2.selections), [1, 3, 5])

        var buffer3 = Buffer.fromText("-")
        let outcome3 = try EditEngine.paste(
            &buffer3, selections: parityCursors([0]), clipboard: "aa\r")
        XCTAssertEqual(buffer3.text, "aa\r-")
        XCTAssertEqual(parityCursorPositions(outcome3.selections), [3])
    }

    // core/crates/editor/src/edit.rs::paste_falls_back_to_whole_clipboard_when_line_count_differs
    func testPasteFallsBackToWholeClipboardWhenLineCountDiffers() throws {
        var buffer = Buffer.fromText("xy")
        let outcome = try EditEngine.paste(
            &buffer, selections: parityCursors([0, 1]), clipboard: "aa\nbb\ncc")
        XCTAssertEqual(buffer.text, "aa\nbb\nccxaa\nbb\nccy")
        XCTAssertEqual(parityCursorPositions(outcome.selections), [8, 17])
    }

    // core/crates/editor/src/edit.rs::paste_single_cursor_is_verbatim_and_empty_clipboard_deletes
    func testPasteSingleCursorIsVerbatimAndEmptyClipboardDeletes() throws {
        var buffer = Buffer.fromText("-")
        let outcome = try EditEngine.paste(
            &buffer, selections: parityCursors([0]), clipboard: "aa\n")
        XCTAssertEqual(buffer.text, "aa\n-")
        XCTAssertEqual(parityCursorPositions(outcome.selections), [3])

        var buffer2 = Buffer.fromText("abc")
        let outcome2 = try EditEngine.paste(
            &buffer2, selections: parityRanges([(0, 2)]), clipboard: "")
        XCTAssertEqual(buffer2.text, "c")
        XCTAssertEqual(parityCursorPositions(outcome2.selections), [0])
    }

    // core/crates/editor/src/edit.rs::newline_copies_each_lines_indent
    func testNewlineCopiesEachLinesIndent() throws {
        var buffer = Buffer.fromText("  a\n    b\nc")
        let outcome = try EditEngine.insertNewline(
            &buffer, selections: parityCursors([3, 9, 11]))
        XCTAssertEqual(buffer.text, "  a\n  \n    b\n    \nc\n")
        XCTAssertEqual(parityCursorPositions(outcome.selections), [6, 17, 20])
    }

    // core/crates/editor/src/edit.rs::newline_uses_the_buffers_line_ending
    func testNewlineUsesTheBuffersLineEnding() throws {
        var buffer = Buffer.fromText("ab\r\ncd")
        var outcome = try EditEngine.insertNewline(&buffer, selections: parityCursors([1]))
        XCTAssertEqual(buffer.text, "a\r\nb\r\ncd")
        XCTAssertEqual(parityCursorPositions(outcome.selections), [3])

        buffer = Buffer.fromText("ab\rcd")
        outcome = try EditEngine.insertNewline(&buffer, selections: parityCursors([1]))
        XCTAssertEqual(buffer.text, "a\rb\rcd")
        XCTAssertEqual(parityCursorPositions(outcome.selections), [2])

        buffer = Buffer.fromText("  ab\r\ncd")
        outcome = try EditEngine.insertNewline(&buffer, selections: parityCursors([3]))
        XCTAssertEqual(buffer.text, "  a\r\n  b\r\ncd")
        XCTAssertEqual(parityCursorPositions(outcome.selections), [7])

        buffer = Buffer.fromText("ab\ncd")
        outcome = try EditEngine.insertNewline(&buffer, selections: parityCursors([1]))
        XCTAssertEqual(buffer.text, "a\nb\ncd")
        XCTAssertEqual(parityCursorPositions(outcome.selections), [2])
    }

    // core/crates/editor/src/edit.rs::newline_in_mixed_file_uses_each_lines_own_terminator
    func testNewlineInMixedFileUsesEachLinesOwnTerminator() throws {
        var buffer = Buffer.fromText("a\r\nb\nc\rd")
        var outcome = try EditEngine.insertNewline(&buffer, selections: parityCursors([1]))
        XCTAssertEqual(buffer.text, "a\r\n\r\nb\nc\rd")
        XCTAssertEqual(parityCursorPositions(outcome.selections), [3])

        buffer = Buffer.fromText("a\r\nb\nc\rd")
        outcome = try EditEngine.insertNewline(&buffer, selections: parityCursors([4]))
        XCTAssertEqual(buffer.text, "a\r\nb\n\nc\rd")
        XCTAssertEqual(parityCursorPositions(outcome.selections), [5])

        buffer = Buffer.fromText("a\r\nb\nc\rd")
        outcome = try EditEngine.insertNewline(&buffer, selections: parityCursors([6]))
        XCTAssertEqual(buffer.text, "a\r\nb\nc\r\rd")
        XCTAssertEqual(parityCursorPositions(outcome.selections), [7])

        buffer = Buffer.fromText("a\r\nb\nc\rd")
        outcome = try EditEngine.insertNewline(&buffer, selections: parityCursors([1, 4, 6]))
        XCTAssertEqual(buffer.text, "a\r\n\r\nb\n\nc\r\rd")
        XCTAssertEqual(parityCursorPositions(outcome.selections), [3, 7, 10])

        buffer = Buffer.fromText("ab\r\ncd")
        outcome = try EditEngine.insertNewline(&buffer, selections: parityCursors([6]))
        XCTAssertEqual(buffer.text, "ab\r\ncd\r\n")
        XCTAssertEqual(parityCursorPositions(outcome.selections), [8])
    }

    // core/crates/editor/src/edit.rs::newline_context_line_has_no_terminator_for_cr_either
    func testNewlineContextLineHasNoTerminatorForCrEither() throws {
        for (text, expected) in [
            ("  ab\ncd", "  ab"),
            ("  ab\r\ncd", "  ab"),
            ("  ab\rcd", "  ab"),
            ("  ab", "  ab"),
        ] {
            var buffer = Buffer.fromText(text)
            var seen: [String] = []
            _ = try EditEngine.insertNewline(
                buffer: &buffer, selections: parityCursors([2])
            ) { ctx in
                seen.append("\(ctx.line)|\(ctx.lineIndent)")
                return ""
            }
            XCTAssertEqual(seen, ["\(expected)|  "], "text \(text.debugDescription)")
        }
    }

    // core/crates/editor/src/edit.rs::newline_hook_decides_indent_from_context
    func testNewlineHookDecidesIndentFromContext() throws {
        var buffer = Buffer.fromText("fn a() {\n    x\n}")
        let outcome = try EditEngine.insertNewline(
            buffer: &buffer, selections: parityCursors([8, 14])
        ) { ctx in
            XCTAssertGreaterThanOrEqual(ctx.offset, ctx.column)
            var line = ctx.line
            while let last = line.last, last == " " || last == "\t" { line.removeLast() }
            if line.hasSuffix("{") {
                return ctx.lineIndent + "    "
            }
            return ctx.lineIndent
        }
        XCTAssertEqual(buffer.text, "fn a() {\n    \n    x\n    \n}")
        XCTAssertEqual(parityCursorPositions(outcome.selections), [13, 24])
    }

    // core/crates/editor/src/edit.rs::transaction_undoes_and_redoes_as_one_unit
    func testTransactionUndoesAndRedoesAsOneUnit() throws {
        var buffer = Buffer.fromText("a b c")
        let outcome = try EditEngine.insertText(
            &buffer, selections: parityCursors([0, 2, 4]), text: "xx")
        let transaction = outcome.transaction
        XCTAssertEqual(transaction.edits.count, 3)
        XCTAssertEqual(transaction.inverseEdits.count, 3)
        XCTAssertEqual(parityCursorPositions(transaction.selectionsBefore), [0, 2, 4])
        XCTAssertEqual(
            parityCursorPositions(transaction.selectionsAfter),
            parityCursorPositions(outcome.selections))
        let undo = transaction.inverse
        undo.apply(&buffer)
        XCTAssertEqual(buffer.text, "a b c")
        transaction.apply(&buffer)
        XCTAssertEqual(buffer.text, "xxa xxb xxc")
        transaction.applyInverse(&buffer)
        XCTAssertEqual(buffer.text, "a b c")
    }

    // core/crates/editor/src/edit.rs::out_of_bounds_selection_fails_without_touching_buffer
    func testOutOfBoundsSelectionFailsWithoutTouchingBuffer() {
        var buffer = Buffer.fromText("abc")
        let version = buffer.version
        XCTAssertThrowsError(
            try EditEngine.insertText(
                &buffer, selections: parityCursors([1, 99]), text: "x")
        ) { error in
            XCTAssertEqual(error as? EditError, .selectionOutOfBounds(offset: 99, lenChars: 3))
        }
        XCTAssertEqual(buffer.text, "abc")
        XCTAssertEqual(buffer.version, version)
    }

    func testNegativeReplaceRangeFailsWithoutTrappingOrMutatingBuffer() {
        var buffer = Buffer.fromText("abc")
        let version = buffer.version
        let before = SelectionSet([.cursor(0)])
        let after = SelectionSet([.cursor(1)])
        XCTAssertThrowsError(
            try EditEngine.replaceRange(
                &buffer, range: -1..<1, text: "x", before: before, after: after)
        ) { error in
            XCTAssertEqual(error as? EditError, .selectionOutOfBounds(offset: -1, lenChars: 3))
        }
        XCTAssertEqual(buffer.text, "abc")
        XCTAssertEqual(buffer.version, version)
        let editor = Editor(buffer: Buffer.fromText("abc"))
        XCTAssertThrowsError(
            try editor.applyReplaceRange(
                -1..<1, "x", selectionsAfter: after, groupableTyping: false)
        ) { error in
            XCTAssertEqual(error as? EditError, .selectionOutOfBounds(offset: -1, lenChars: 3))
        }
        XCTAssertEqual(editor.buffer.text, "abc")
    }

    // core/crates/editor/src/edit.rs::empty_selection_set_is_empty_transaction
    func testEmptySelectionSetIsEmptyTransaction() throws {
        var buffer = Buffer.fromText("abc")
        let version = buffer.version
        let outcome = try EditEngine.backspace(&buffer, selections: SelectionSet())
        XCTAssertTrue(outcome.transaction.isEmpty)
        XCTAssertTrue(outcome.selections.isEmpty)
        XCTAssertEqual(buffer.version, version)
    }

    // core/crates/editor/src/edit.rs::unicode_offsets_are_char_offsets
    func testUnicodeOffsetsAreCharOffsets() throws {
        var buffer = Buffer.fromText("héllo")
        let outcome = try EditEngine.insertText(
            &buffer, selections: parityCursors([2]), text: "—")
        XCTAssertEqual(buffer.text, "hé—llo")
        XCTAssertEqual(parityCursorPositions(outcome.selections), [3])
    }

    // core/crates/editor/src/edit.rs::removed_chars_saturates_on_reversed_range
    func testRemovedCharsSaturatesOnReversedRange() {
        // Swift Range enforces lowerBound <= upperBound at construction
        // (reversed 9..<4 cannot be represented); an empty range, an
        // Int.max span and a negative-origin span pin the same
        // saturating/non-negative contract.
        XCTAssertEqual(Edit(range: 9..<9, text: "x").removedChars, 0)
        XCTAssertEqual(Edit(range: 0..<Int.max, text: "").removedChars, Int.max)
        XCTAssertEqual(Edit(range: -10..<Int.max, text: "").removedChars, Int.max)
        XCTAssertEqual(Edit(range: 0..<0, text: "").removedChars, 0)
    }

    // core/crates/editor/src/edit.rs::batch_matches_applying_from_end_and_undo_roundtrips
    func testBatchMatchesApplyingFromEndAndUndoRoundtrips() throws {
        var rng = SplitMix64(seed: 0xBA7C_485E_ED17)
        for caseIndex in 0..<64 {
            let text = generateParityText(&rng, maxLen: 40)
            let op = generateParityOp(&rng)
            let rawCount = Int(rng.next() % 6)
            let lenChars = text.unicodeScalars.count
            var selections = SelectionSet()
            for _ in 0..<rawCount {
                let anchor = Int(rng.next() % 256) % (lenChars + 1)
                let head = Int(rng.next() % 256) % (lenChars + 1)
                selections.add(Selection(anchor: anchor, head: head))
            }
            let normalized = selections.asSlice
            let (expectedText, expectedCursors) = parityNaiveAppliedFromEnd(
                text, normalized, op)
            var buffer = Buffer.fromText(text)
            let outcome = try parityRunOp(&buffer, selections, op)
            XCTAssertEqual(buffer.text, expectedText, "case \(caseIndex)")
            XCTAssertEqual(
                parityCursorPositions(outcome.selections), expectedCursors,
                "case \(caseIndex)")
            XCTAssertEqual(outcome.transaction.selectionsBefore.asSlice, normalized)
            XCTAssertEqual(
                outcome.transaction.selectionsAfter.asSlice,
                outcome.selections.asSlice)
            var undone = Buffer.fromText(buffer.text)
            outcome.transaction.applyInverse(&undone)
            XCTAssertEqual(undone.text, text, "case \(caseIndex) undo")
            var redone = Buffer.fromText(text)
            outcome.transaction.apply(&redone)
            XCTAssertEqual(redone.text, buffer.text, "case \(caseIndex) redo")
        }
    }
}

private enum ParityOp {
    case insert(String)
    case backspace
    case deleteForward
    case paste(String)
    case newline
}

private func generateParityText(_ rng: inout SplitMix64, maxLen: Int) -> String {
    let chars: [Unicode.Scalar] = ["a", "b", "c", " ", "\n", "é"]
    let n = Int(rng.next() % UInt64(maxLen + 1))
    var s = ""
    for _ in 0..<n { s.unicodeScalars.append(chars[Int(rng.next() % UInt64(chars.count))]) }
    return s
}

private func generateParityShortText(_ rng: inout SplitMix64) -> String {
    let chars: [Unicode.Scalar] = ["x", "y", "\n", "\r"]
    let n = Int(rng.next() % 11)
    var s = ""
    for _ in 0..<n { s.unicodeScalars.append(chars[Int(rng.next() % UInt64(chars.count))]) }
    return s
}

private func generateParityOp(_ rng: inout SplitMix64) -> ParityOp {
    switch rng.next() % 5 {
    case 0: return .insert(generateParityShortText(&rng))
    case 1: return .backspace
    case 2: return .deleteForward
    case 3: return .paste(generateParityShortText(&rng))
    default: return .newline
    }
}

private func parityRunOp(
    _ buffer: inout Buffer, _ selections: SelectionSet,
    _ op: ParityOp
) throws -> EditOutcome {
    switch op {
    case .insert(let text):
        return try EditEngine.insertText(&buffer, selections: selections, text: text)
    case .backspace:
        return try EditEngine.backspace(&buffer, selections: selections)
    case .deleteForward:
        return try EditEngine.deleteForward(&buffer, selections: selections)
    case .paste(let text):
        return try EditEngine.paste(&buffer, selections: selections, clipboard: text)
    case .newline:
        return try EditEngine.insertNewline(&buffer, selections: selections)
    }
}

private func parityOraclePasteLines(_ text: String) -> [String] {
    var out: [String] = []
    var cur = ""
    let scalars = Array(text.unicodeScalars)
    var i = 0
    while i < scalars.count {
        let c = scalars[i]
        if c == "\r" {
            if i + 1 < scalars.count && scalars[i + 1] == "\n" { i += 1 }
            out.append(cur)
            cur = ""
        } else if c == "\n" {
            out.append(cur)
            cur = ""
        } else {
            cur.unicodeScalars.append(c)
        }
        i += 1
    }
    if !cur.isEmpty { out.append(cur) }
    return out
}

private func parityNaiveAppliedFromEnd(
    _ original: String, _ normalized: [Selection], _ op: ParityOp
) -> (String, [Int]) {
    let originalChars = Array(original.unicodeScalars)
    let pasteLines: [String]
    if case .paste(let text) = op {
        pasteLines = parityOraclePasteLines(text)
    } else {
        pasteLines = []
    }
    var planned: [(Range<Int>, [Unicode.Scalar], Int)] = []
    for (i, sel) in normalized.enumerated() {
        let range: Range<Int>
        let replacement: [Unicode.Scalar]
        let cursorAfter: Int
        switch op {
        case .insert(let text):
            range = sel.start..<sel.end
            replacement = Array(text.unicodeScalars)
            cursorAfter = replacement.count
        case .paste(let text):
            let piece: String
            if normalized.count > 1 && pasteLines.count == normalized.count {
                piece = pasteLines[i]
            } else {
                piece = text
            }
            range = sel.start..<sel.end
            replacement = Array(piece.unicodeScalars)
            cursorAfter = replacement.count
        case .backspace:
            if sel.start < sel.end {
                range = sel.start..<sel.end
            } else if sel.start > 0 {
                range = (sel.start - 1)..<sel.start
            } else {
                range = sel.start..<sel.start
            }
            replacement = []
            cursorAfter = 0
        case .deleteForward:
            if sel.start < sel.end {
                range = sel.start..<sel.end
            } else if sel.start < originalChars.count {
                range = sel.start..<(sel.start + 1)
            } else {
                range = sel.start..<sel.start
            }
            replacement = []
            cursorAfter = 0
        case .newline:
            var lineStart = 0
            var idx = sel.start
            while idx > 0 {
                idx -= 1
                if originalChars[idx] == "\n" {
                    lineStart = idx + 1
                    break
                }
            }
            var indent: [Unicode.Scalar] = []
            var j = lineStart
            while j < originalChars.count && (originalChars[j] == " " || originalChars[j] == "\t") {
                indent.append(originalChars[j])
                j += 1
            }
            var repl: [Unicode.Scalar] = ["\n"]
            repl.append(contentsOf: indent)
            range = sel.start..<sel.end
            replacement = repl
            cursorAfter = 1 + indent.count
        }
        planned.append((range, replacement, cursorAfter))
    }
    var expectedCursors: [Int] = []
    var shift = 0
    for (range, replacement, cursorAfter) in planned {
        expectedCursors.append(range.lowerBound + shift + cursorAfter)
        shift += replacement.count - (range.upperBound - range.lowerBound)
    }
    // Rust's Vec::dedup removes consecutive duplicates.
    var deduped: [Int] = []
    for cursor in expectedCursors {
        if let last = deduped.last, last == cursor { continue }
        deduped.append(cursor)
    }
    var chars = originalChars
    for (range, replacement, _) in planned.reversed() {
        chars.replaceSubrange(range, with: replacement)
    }
    return (String(String.UnicodeScalarView(chars)), deduped)
}
