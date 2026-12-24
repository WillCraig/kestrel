import KestrelTestSupport
import XCTest

@testable import KestrelEditor

private let movementFamily = "👨\u{200D}👩\u{200D}👧\u{200D}👦"

private func movementLineStartByte(_ text: String, _ byteIn: Int) -> Int {
    let bytes = Array(text.utf8)
    let byte = min(max(byteIn, 0), bytes.count)
    var i = byte
    while i > 0 {
        i -= 1
        if bytes[i] == 0x0A { return i + 1 }
        if bytes[i] == 0x0D {
            if i + 1 == byte && byte < bytes.count && bytes[byte] == 0x0A { continue }
            return i + 1
        }
    }
    return 0
}

private func movementLineIndexAtLineStart(_ text: String, _ lsIn: Int) -> Int {
    let bytes = Array(text.utf8)
    let end = min(max(lsIn, 0), bytes.count)
    var lines = 0
    var i = 0
    while i < end {
        if bytes[i] == 0x0D {
            lines += 1
            if i + 1 < end && bytes[i + 1] == 0x0A { i += 2 } else { i += 1 }
        } else if bytes[i] == 0x0A {
            lines += 1
            i += 1
        } else {
            i += 1
        }
    }
    return lines
}

private func movementCharToByte(_ text: String, _ charIndex: Int) -> Int {
    var offset = 0
    var idx = 0
    for sc in text.unicodeScalars {
        if idx == charIndex { return offset }
        offset += sc.utf8.count
        idx += 1
    }
    return offset
}

/// Ports the remaining movement.rs tests (core/crates/editor/src/movement.rs).
final class MovementParityTests: XCTestCase {
    // core/crates/editor/src/movement.rs::grapheme_zwj_family_is_one_step
    func testGraphemeZwjFamilyIsOneStep() {
        let t = "a\(movementFamily)b"
        XCTAssertEqual(t.unicodeScalars.count, 9)
        XCTAssertEqual(nextGrapheme(t, 1), 8)
        XCTAssertEqual(prevGrapheme(t, 8), 1)
        XCTAssertEqual(nextGrapheme(t, 4), 8)
        XCTAssertEqual(prevGrapheme(t, 4), 1)
        XCTAssertTrue(isGraphemeBoundary(t, 1))
        XCTAssertTrue(isGraphemeBoundary(t, 8))
        XCTAssertFalse(isGraphemeBoundary(t, 4))
    }

    // core/crates/editor/src/movement.rs::grapheme_walk_reconstructs_text
    func testGraphemeWalkReconstructsText() {
        let t = "hi \(movementFamily)\r\ne\u{301} 🇺🇸\nend"
        let chars = Array(t.unicodeScalars)
        var pos = 0
        var rebuilt = ""
        while pos < chars.count {
            let next = nextGrapheme(t, pos)
            XCTAssertGreaterThan(next, pos)
            XCTAssertLessThanOrEqual(next, chars.count)
            rebuilt.append(String(String.UnicodeScalarView(chars[pos..<next])))
            pos = next
        }
        XCTAssertEqual(rebuilt, t)
        var backwards = ""
        while pos > 0 {
            let prev = prevGrapheme(t, pos)
            XCTAssertLessThan(prev, pos)
            backwards = String(String.UnicodeScalarView(chars[prev..<pos])) + backwards
            pos = prev
        }
        XCTAssertEqual(backwards, t)
    }

    // core/crates/editor/src/movement.rs::subword_unicode_case
    func testSubwordUnicodeCase() {
        XCTAssertEqual(nextWordStart("überClose", 0, .subword), 4)
        XCTAssertEqual(nextWordStart("ÄpfelKuchen", 0, .subword), 5)
        XCTAssertEqual(nextWordStart("你好世界test", 0, .subword), 8)
    }

    // core/crates/editor/src/movement.rs::word_walk_visits_every_start_in_order
    func testWordWalkVisitsEveryStartInOrder() {
        let t = "parseHTTPResponse2xx_done"
        var starts = [0]
        var pos = 0
        while true {
            pos = nextWordStart(t, pos, .subword)
            starts.append(pos)
            if pos >= t.unicodeScalars.count { break }
        }
        XCTAssertEqual(starts, [0, 5, 9, 17, 18, 21, 25])
        var backPos = 25
        for want in [21, 18, 17, 9, 5, 0] {
            backPos = prevWordStart(t, backPos, .subword)
            XCTAssertEqual(backPos, want)
        }
    }

    // core/crates/editor/src/movement.rs::line_start_and_end_trailing_break_and_empty
    func testLineStartAndEndTrailingBreakAndEmpty() {
        let t = "ab\n"
        XCTAssertEqual(lineStart(t, 3), 3)
        XCTAssertEqual(lineEnd(t, 3), 3)
        XCTAssertEqual(lineStart(t, 2), 0)
        XCTAssertEqual(lineEnd(t, 2), 2)
        XCTAssertEqual(lineStart("", 0), 0)
        XCTAssertEqual(lineEnd("", 0), 0)
        XCTAssertEqual(smartLineStart("", 0), 0)
        XCTAssertEqual(nextParagraphStart("", 0), 0)
        XCTAssertEqual(prevParagraphStart("", 0), 0)
    }

    // core/crates/editor/src/movement.rs::document_start_and_end
    func testDocumentStartAndEnd() {
        XCTAssertEqual(documentStart("abc", 2), 0)
        XCTAssertEqual(documentEnd("abc", 0), 3)
        XCTAssertEqual(documentEnd("", 0), 0)
    }

    // core/crates/editor/src/movement.rs::vertical_moves_count_grapheme_columns
    func testVerticalMovesCountGraphemeColumns() {
        let t = "ab\(movementFamily)cd\nxyz"
        XCTAssertEqual(graphemeColumn(t, 9), 3)
        var (pos, goal) = moveDown(t, 9, goalColumn: nil)
        XCTAssertEqual(pos, 15)
        XCTAssertEqual(goal, 3)
        (pos, goal) = moveDown(t, 2, goalColumn: 3)
        XCTAssertEqual(pos, 15)
        (pos, _) = moveUp(t, pos, goalColumn: goal)
        XCTAssertEqual(pos, 9)

        let t2 = "abcd\r\nxy\r\nwxyz"
        var (p2, g2) = moveDown(t2, 3, goalColumn: nil)
        XCTAssertEqual(p2, 8)
        XCTAssertEqual(g2, 3)
        (p2, _) = moveDown(t2, p2, goalColumn: g2)
        XCTAssertEqual(p2, 13)
    }

    // core/crates/editor/src/movement.rs::vertical_walk_covers_document
    func testVerticalWalkCoversDocument() {
        let t = "a\nbb\nccc\ndddd"
        var pos = 0
        var goal: Int? = nil
        var visited = [pos]
        while true {
            let (next, g) = moveDown(t, pos, goalColumn: goal)
            goal = g
            if next == pos { break }
            visited.append(next)
            pos = next
        }
        XCTAssertEqual(pos, 13)
        XCTAssertEqual(visited, [0, 2, 5, 9, 13])
    }

    // core/crates/editor/src/movement.rs::apply_motion_dispatches_and_resets_goal
    func testApplyMotionDispatchesAndResetsGoal() {
        let t = "one two\nthree four"
        let sel = Selection.cursor(0)
        var (pos, goal) = applyMotion(t, sel.head, .wordForward(.word), goalColumn: 9)
        XCTAssertEqual(pos, 4)
        XCTAssertNil(goal)
        (pos, goal) = applyMotion(t, pos, .down, goalColumn: nil)
        XCTAssertEqual(pos, 12)
        (pos, goal) = applyMotion(t, pos, .up, goalColumn: 4)
        XCTAssertEqual(pos, 4)
        XCTAssertEqual(goal, 4)
        (pos, goal) = applyMotion(t, pos, .documentEnd, goalColumn: goal)
        XCTAssertEqual(pos, 18)
        XCTAssertNil(goal)
        let motions: [Motion] = [
            .graphemeLeft, .graphemeRight, .wordForward(.subword), .wordBackward(.subword),
            .wordEnd(.word), .lineStart, .smartLineStart, .lineEnd, .paragraphForward,
            .paragraphBackward, .documentStart, .documentEnd, .up, .down,
        ]
        for motion in motions {
            let (p, _) = applyMotion(t, 5, motion, goalColumn: nil)
            XCTAssertLessThanOrEqual(p, t.unicodeScalars.count, "\(motion) out of range")
        }
    }

    // core/crates/editor/src/movement.rs::apply_motion_folded_steps_visible_lines_with_goal_column
    func testApplyMotionFoldedStepsVisibleLinesWithGoalColumn() {
        let t = "long line here\nhidden1\nhidden2\nhidden3\nx\nanother line"
        let hidden = [1..<4]
        var (pos, goal) = applyMotionFolded(t, 4, .down, goalColumn: nil, hidden: hidden)
        XCTAssertEqual(pos, 40)
        XCTAssertEqual(goal, 4)
        (pos, goal) = applyMotionFolded(t, pos, .down, goalColumn: goal, hidden: hidden)
        XCTAssertEqual(pos, 45)
        XCTAssertEqual(goal, 4)
        (pos, goal) = applyMotionFolded(t, pos, .up, goalColumn: goal, hidden: hidden)
        XCTAssertEqual(pos, 40)
        XCTAssertEqual(goal, 4)
        (pos, goal) = applyMotionFolded(t, pos, .up, goalColumn: goal, hidden: hidden)
        XCTAssertEqual(pos, 4)
        XCTAssertEqual(goal, 4)
        let first = applyMotionFolded(t, pos, .up, goalColumn: goal, hidden: hidden)
        XCTAssertEqual(first.0, 0)
        XCTAssertEqual(first.1, 4)
        let explicit = applyMotionFolded(t, 0, .down, goalColumn: 3, hidden: hidden)
        XCTAssertEqual(explicit.0, 40)
        XCTAssertEqual(explicit.1, 3)
        let noFoldHere = [5..<6]
        let immediate = applyMotionFolded(t, 0, .down, goalColumn: nil, hidden: noFoldHere)
        XCTAssertEqual(immediate.0, 15)
        XCTAssertEqual(immediate.1, 0)
    }

    // core/crates/editor/src/movement.rs::apply_motion_folded_edges_and_range_jumps
    func testApplyMotionFoldedEdgesAndRangeJumps() {
        let t = "a\nb\nc\nd"
        let hidden = [1..<3]
        var r = applyMotionFolded(t, 0, .down, goalColumn: nil, hidden: hidden)
        XCTAssertEqual(r.0, 6)
        XCTAssertEqual(r.1, 0)
        r = applyMotionFolded(t, 6, .up, goalColumn: nil, hidden: hidden)
        XCTAssertEqual(r.0, 0)
        XCTAssertEqual(r.1, 0)
        let tEnd = "header\nh1\nh2"
        let hiddenEnd = [1..<3]
        r = applyMotionFolded(tEnd, 3, .down, goalColumn: nil, hidden: hiddenEnd)
        XCTAssertEqual(r.0, 6)
        XCTAssertEqual(r.1, 3)
        r = applyMotionFolded(t, 2, .down, goalColumn: nil, hidden: hidden)
        XCTAssertEqual(r.0, 6)
        XCTAssertEqual(r.1, 0)
        r = applyMotionFolded(t, 2, .up, goalColumn: nil, hidden: hidden)
        XCTAssertEqual(r.0, 0)
        XCTAssertEqual(r.1, 0)
        let crlf = "ab\r\ncd\r\nef\r\ngh"
        let hiddenCrlf = [1..<3]
        r = applyMotionFolded(crlf, 1, .down, goalColumn: nil, hidden: hiddenCrlf)
        XCTAssertEqual(r.0, 13)
        XCTAssertEqual(r.1, 1)
        r = applyMotionFolded(crlf, 13, .up, goalColumn: 1, hidden: hiddenCrlf)
        XCTAssertEqual(r.0, 1)
        XCTAssertEqual(r.1, 1)
        let classC = "header\nab\ncd\ntail"
        let hiddenClassC = [1..<3]
        r = applyMotionFolded(classC, 9, .lineEnd, goalColumn: nil, hidden: hiddenClassC)
        XCTAssertEqual(r.0, 6)
        XCTAssertNil(r.1)
    }

    // core/crates/editor/src/movement.rs::apply_motion_folded_class_c_snaps_hidden_landings
    func testApplyMotionFoldedClassCSnapsHiddenLandings() {
        let t = "a\nb\nc\nd"
        let hidden = [2..<4]
        var r = applyMotionFolded(t, 0, .documentEnd, goalColumn: nil, hidden: hidden)
        XCTAssertEqual(r.0, 2)
        XCTAssertNil(r.1)
        let w = "ab\ncd\nef"
        let hiddenMid = [1..<2]
        r = applyMotionFolded(w, 0, .wordForward(.word), goalColumn: nil, hidden: hiddenMid)
        XCTAssertEqual(r.0, 0)
        XCTAssertNil(r.1)
        r = applyMotionFolded(w, 6, .lineEnd, goalColumn: nil, hidden: hiddenMid)
        XCTAssertEqual(r.0, 8)
        XCTAssertNil(r.1)
        let indented = "  head\nhidden"
        let hiddenIndent = [1..<2]
        r = applyMotionFolded(indented, 0, .documentEnd, goalColumn: nil, hidden: hiddenIndent)
        XCTAssertEqual(r.0, 0)
        XCTAssertNil(r.1)
    }

    // MARK: - Property sweeps (bounded deterministic SplitMix64)

    private let pieces: [String] = [
        "a", "B", "_", "1", " ", "  ", "\t", "\n", "\r\n", "\r", "é", "e\u{301}",
        "👨\u{200D}👩\u{200D}👧\u{200D}👦", "🇺🇸", "👍🏽", "XML", "case", "ß", "α", "Ω",
        "++", ".", "", "\u{2028}",
    ]

    private func genTextAndPos(_ rng: inout SplitMix64) -> (String, Int) {
        let count = Int(rng.next() % 41)
        var s = ""
        for _ in 0..<count { s += pieces[Int(rng.next() % UInt64(pieces.count))] }
        return (s, Int(rng.next() % 64))
    }

    private func genMotion(_ rng: inout SplitMix64) -> Motion {
        let kind: WordKind = rng.next() % 2 == 0 ? .word : .subword
        switch Int(rng.next() % 14) {
        case 0: return .graphemeLeft
        case 1: return .graphemeRight
        case 2: return .wordForward(kind)
        case 3: return .wordBackward(kind)
        case 4: return .wordEnd(kind)
        case 5: return .lineStart
        case 6: return .smartLineStart
        case 7: return .lineEnd
        case 8: return .paragraphForward
        case 9: return .paragraphBackward
        case 10: return .documentStart
        case 11: return .documentEnd
        case 12: return .up
        default: return .down
        }
    }

    private func clampPos(_ text: String, _ pos: Int) -> Int {
        min(max(pos, 0), text.unicodeScalars.count)
    }

    private func snapUp(_ text: String, _ pos: Int) -> Int {
        let p = clampPos(text, pos)
        if isGraphemeBoundary(text, p) { return p }
        return nextGrapheme(text, p)
    }

    // core/crates/editor/src/movement.rs::apply_motion_folded_no_hidden_equals_apply_motion
    func testApplyMotionFoldedNoHiddenEqualsApplyMotion() {
        var rng = SplitMix64(seed: 0x0A11_0F1D_0011)
        for _ in 0..<64 {
            let (text, pos) = genTextAndPos(&rng)
            let motion = genMotion(&rng)
            let goal: Int? = rng.next() % 3 == 0 ? nil : Int(rng.next() % 32)
            let expected = applyMotion(text, pos, motion, goalColumn: goal)
            let actual = applyMotionFolded(text, pos, motion, goalColumn: goal, hidden: [])
            XCTAssertEqual(actual.0, expected.0)
            XCTAssertEqual(actual.1, expected.1)
        }
    }

    // core/crates/editor/src/movement.rs::apply_motion_folded_never_lands_on_hidden_lines
    func testApplyMotionFoldedNeverLandsOnHiddenLines() {
        var rng = SplitMix64(seed: 0x0A11_0F1D_0022)
        for _ in 0..<64 {
            let (text, pos) = genTextAndPos(&rng)
            let motion = genMotion(&rng)
            let goal: Int? = rng.next() % 3 == 0 ? nil : Int(rng.next() % 32)
            let rawRangeCount = Int(rng.next() % 5)
            var rawRanges: [(Int, Int)] = []
            for _ in 0..<rawRangeCount {
                rawRanges.append((Int(rng.next() % 64), 1 + Int(rng.next() % 15)))
            }
            let lineCount = movementLineIndexAtLineStart(text, text.utf8.count) + 1
            if lineCount <= 1 { continue }
            var hidden: [Range<Int>] = []
            for (rawStart, len) in rawRanges {
                let start = 1 + rawStart % (lineCount - 1)
                let end = min(start + len, lineCount)
                if end > start { hidden.append(start..<end) }
            }
            hidden.sort { a, b in
                a.lowerBound != b.lowerBound
                    ? a.lowerBound < b.lowerBound
                    : a.upperBound < b.upperBound
            }
            var merged: [Range<Int>] = []
            for r in hidden {
                if let last = merged.last, r.lowerBound <= last.upperBound {
                    merged[merged.count - 1] = last.lowerBound..<max(last.upperBound, r.upperBound)
                } else {
                    merged.append(r)
                }
            }
            let landed = min(
                applyMotionFolded(
                    text, pos, motion, goalColumn: goal, hidden: merged
                ).0,
                text.unicodeScalars.count)
            let byte = movementCharToByte(text, landed)
            let line = movementLineIndexAtLineStart(text, movementLineStartByte(text, byte))
            XCTAssertFalse(
                merged.contains { $0.lowerBound <= line && line < $0.upperBound },
                "landed on hidden line \(line): \(landed) in \(text.debugDescription) hidden \(merged) motion \(motion)"
            )
        }
    }

    // core/crates/editor/src/movement.rs::grapheme_moves_are_bounded_boundaries_and_roundtrip
    func testGraphemeMovesAreBoundedBoundariesAndRoundtrip() {
        var rng = SplitMix64(seed: 0x0A11_0F1D_0033)
        for _ in 0..<64 {
            let (text, raw) = genTextAndPos(&rng)
            let len = text.unicodeScalars.count
            let pos = clampPos(text, raw)
            let next = nextGrapheme(text, pos)
            let prev = prevGrapheme(text, pos)
            XCTAssertGreaterThanOrEqual(next, pos)
            XCTAssertLessThanOrEqual(next, len)
            XCTAssertLessThanOrEqual(prev, pos)
            XCTAssertTrue(isGraphemeBoundary(text, next))
            XCTAssertTrue(isGraphemeBoundary(text, prev))
            if pos < len { XCTAssertGreaterThan(next, pos) }
            if pos > 0 { XCTAssertLessThan(prev, pos) }
            if isGraphemeBoundary(text, pos) && pos < len {
                XCTAssertEqual(prevGrapheme(text, next), pos)
            }
            if isGraphemeBoundary(text, pos) && pos > 0 {
                XCTAssertEqual(nextGrapheme(text, prev), pos)
            }
        }
    }

    // core/crates/editor/src/movement.rs::line_moves_bracket_the_position
    func testLineMovesBracketThePosition() {
        var rng = SplitMix64(seed: 0x0A11_0F1D_0044)
        for _ in 0..<64 {
            let (text, raw) = genTextAndPos(&rng)
            let pos = snapUp(text, raw)
            let ls = lineStart(text, pos)
            let le = lineEnd(text, pos)
            XCTAssertLessThanOrEqual(ls, pos)
            XCTAssertLessThanOrEqual(pos, le)
            XCTAssertEqual(lineStart(text, ls), ls)
            XCTAssertEqual(lineEnd(text, le), le)
            let home = smartLineStart(text, pos)
            XCTAssertGreaterThanOrEqual(home, ls)
            XCTAssertLessThanOrEqual(home, le)
            let triple = smartLineStart(text, smartLineStart(text, smartLineStart(text, pos)))
            XCTAssertEqual(triple, home)
        }
    }

    // core/crates/editor/src/movement.rs::word_forward_always_advances_and_terminates
    func testWordForwardAlwaysAdvancesAndTerminates() {
        var rng = SplitMix64(seed: 0x0A11_0F1D_0055)
        for _ in 0..<64 {
            let (text, raw) = genTextAndPos(&rng)
            let len = text.unicodeScalars.count
            for kind in [WordKind.word, .subword] {
                var pos = clampPos(text, raw)
                var steps = 0
                while pos < len {
                    let next = nextWordStart(text, pos, kind)
                    XCTAssertGreaterThan(next, pos, "kind \(kind) pos \(pos) next \(next)")
                    XCTAssertLessThanOrEqual(next, len)
                    XCTAssertTrue(isGraphemeBoundary(text, next))
                    pos = next
                    steps += 1
                    XCTAssertLessThanOrEqual(steps, len + 1)
                }
                pos = 0
                while pos < len {
                    let next = nextWordEnd(text, pos, kind)
                    XCTAssertGreaterThan(next, pos)
                    XCTAssertLessThanOrEqual(next, len)
                    pos = next
                    steps += 1
                    XCTAssertLessThanOrEqual(steps, 2 * (len + 1))
                }
            }
        }
    }

    // core/crates/editor/src/movement.rs::word_backward_inverts_word_forward_on_starts
    func testWordBackwardInvertsWordForwardOnStarts() {
        var rng = SplitMix64(seed: 0x0A11_0F1D_0066)
        for _ in 0..<64 {
            let (text, raw) = genTextAndPos(&rng)
            let len = text.unicodeScalars.count
            for kind in [WordKind.word, .subword] {
                let pos = clampPos(text, raw)
                let start = nextWordStart(text, pos, kind)
                if start < len {
                    let back = prevWordStart(text, start, kind)
                    XCTAssertTrue(back < start || start == 0)
                    XCTAssertTrue(back <= pos || back == 0)
                }
                var p = len
                var guardCount = 0
                while p > 0 {
                    let prev = prevWordStart(text, p, kind)
                    XCTAssertLessThan(prev, p)
                    p = prev
                    guardCount += 1
                    XCTAssertLessThanOrEqual(guardCount, len + 1)
                }
            }
        }
    }

    // core/crates/editor/src/movement.rs::vertical_moves_keep_goal_and_stay_bounded
    func testVerticalMovesKeepGoalAndStayBounded() {
        var rng = SplitMix64(seed: 0x0A11_0F1D_0077)
        for _ in 0..<64 {
            let (text, raw) = genTextAndPos(&rng)
            let goalIn = Int(rng.next() % 8)
            let len = text.unicodeScalars.count
            let pos = snapUp(text, raw)
            let (down, goal) = moveDown(text, pos, goalColumn: goalIn)
            XCTAssertEqual(goal, goalIn)
            XCTAssertLessThanOrEqual(down, len)
            XCTAssertTrue(isGraphemeBoundary(text, down))
            let (up, goal2) = moveUp(text, down, goalColumn: goal)
            XCTAssertEqual(goal2, goalIn)
            XCTAssertLessThanOrEqual(up, len)
            XCTAssertTrue(isGraphemeBoundary(text, up))
            if lineStart(text, down) > lineStart(text, pos) {
                XCTAssertEqual(lineStart(text, up), lineStart(text, pos))
            }
            let (_, fresh) = moveDown(text, pos, goalColumn: nil)
            XCTAssertEqual(fresh, graphemeColumn(text, pos))
        }
    }

    // core/crates/editor/src/movement.rs::paragraph_moves_are_bounded_and_monotone
    func testParagraphMovesAreBoundedAndMonotone() {
        var rng = SplitMix64(seed: 0x0A11_0F1D_0088)
        for _ in 0..<64 {
            let (text, raw) = genTextAndPos(&rng)
            let len = text.unicodeScalars.count
            let pos = clampPos(text, raw)
            let fwd = nextParagraphStart(text, pos)
            let back = prevParagraphStart(text, pos)
            XCTAssertLessThanOrEqual(fwd, len)
            XCTAssertLessThanOrEqual(back, len)
            XCTAssertTrue(fwd >= pos || fwd == len)
            XCTAssertLessThanOrEqual(back, pos)
            XCTAssertEqual(documentStart(text, pos), 0)
            XCTAssertEqual(documentEnd(text, pos), len)
        }
    }

    // core/crates/editor/src/movement.rs::movement_never_panics_on_arbitrary_positions
    func testMovementNeverPanicsOnArbitraryPositions() {
        var rng = SplitMix64(seed: 0x0A11_0F1D_0099)
        for _ in 0..<64 {
            let (text, raw) = genTextAndPos(&rng)
            for p in [raw, Int.max, 0] {
                _ = nextGrapheme(text, p)
                _ = prevGrapheme(text, p)
                _ = nextWordStart(text, p, .word)
                _ = prevWordStart(text, p, .subword)
                _ = nextWordEnd(text, p, .subword)
                _ = lineStart(text, p)
                _ = lineEnd(text, p)
                _ = smartLineStart(text, p)
                _ = nextParagraphStart(text, p)
                _ = prevParagraphStart(text, p)
                _ = moveUp(text, p, goalColumn: nil)
                _ = moveDown(text, p, goalColumn: 3)
                _ = graphemeColumn(text, p)
                _ = isGraphemeBoundary(text, p)
            }
        }
    }
}
