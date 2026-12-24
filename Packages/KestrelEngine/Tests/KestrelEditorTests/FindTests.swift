import KestrelBuffer
import XCTest

@testable import KestrelEditor

final class FindTests: XCTestCase {
    private func ranges(_ matches: [FindMatch]) -> [Range<Int>] { matches.map { $0.range } }
    private func all(_ text: String, _ pattern: String, _ options: FindOptions = .default)
        -> [Range<Int>]
    {
        ranges(try! findAll(Buffer.fromText(text), pattern, options))
    }
    private func selRanges(_ set: SelectionSet) -> [Range<Int>] {
        set.asSlice.map { $0.start..<$0.end }
    }
    private func cursors(_ set: SelectionSet) -> [Int] {
        set.asSlice.map { s in
            XCTAssertEqual(s.anchor, s.head)
            return s.head
        }
    }

    // core/crates/editor/src/find.rs::literal_basic_unicode_offsets
    func testLiteralBasicUnicodeOffsets() {
        let buffer = Buffer.fromText("héllo hello")
        let found = try! findAll(buffer, "hello")
        XCTAssertEqual(ranges(found), [6..<11])
        XCTAssertEqual(found[0].text(buffer), "hello")
        XCTAssertEqual(all("héllo hello", "hé"), [0..<2])
    }

    // find.rs::literal_non_overlapping_leftmost
    func testLiteralNonOverlapping() {
        XCTAssertEqual(all("aaaa", "aa"), [0..<2, 2..<4])
        XCTAssertEqual(all("aaa", "aa"), [0..<2])
        XCTAssertEqual(all("ababab", "abab"), [0..<4])
    }

    // find.rs::literal_multiline_needle_and_edges
    func testLiteralMultilineAndEdges() {
        XCTAssertEqual(all("ab\ncd\nab", "b\nc"), [1..<4])
        XCTAssertEqual(all("", "a"), [])
        XCTAssertEqual(all("ab", "abc"), [])
        XCTAssertEqual(all("ab", "ab"), [0..<2])
        XCTAssertEqual(all("ab", "b"), [1..<2])
    }

    // find.rs::case_insensitive_literal
    func testCaseInsensitiveLiteral() {
        XCTAssertEqual(all("Hello HELLO hello", "hello"), [12..<17])
        let ins = FindOptions.default.withCaseSensitive(false)
        XCTAssertEqual(all("Hello HELLO hello", "hello", ins), [0..<5, 6..<11, 12..<17])
        XCTAssertEqual(all("ÉCOLE école", "école", ins), [0..<5, 6..<11])
    }

    // find.rs::case_insensitive_unicode_expansion_keeps_char_offsets
    func testCaseInsensitiveUnicodeExpansion() {
        let ins = FindOptions.default.withCaseSensitive(false)
        XCTAssertEqual(all("\u{130}", "i\u{307}", ins), [0..<1])
        XCTAssertEqual(all("i\u{307}x", "\u{130}", ins), [0..<2])
    }

    // find.rs::whole_word_boundaries
    func testWholeWordBoundaries() {
        let ww = FindOptions.default.withWholeWord(true)
        let text = "cat scatter cat _cat cat_"
        XCTAssertEqual(all(text, "cat", ww), [0..<3, 12..<15])
        XCTAssertEqual(all(text, "cat"), [0..<3, 5..<8, 12..<15, 17..<20, 21..<24])
        XCTAssertEqual(all("aé é", "é", ww), [3..<4])
        XCTAssertEqual(all("(cat),cat.", "cat", ww), [1..<4, 6..<9])
    }

    // find.rs::regex_basic_and_line_anchors
    func testRegexBasicAndAnchors() {
        let rx = FindOptions.default.withRegex(true)
        let text = "a1\n22 b333\n4"
        XCTAssertEqual(all(text, "[0-9]+", rx), [1..<2, 3..<5, 7..<10, 11..<12])
        XCTAssertEqual(all(text, "^[0-9]+", rx), [3..<5, 11..<12])
        XCTAssertEqual(all(text, "[0-9]+$", rx), [1..<2, 7..<10, 11..<12])
        XCTAssertEqual(all("foo\nbar", "foo\\nbar", rx), [0..<7])
        XCTAssertEqual(all("cat scatter", "cat", rx.withWholeWord(true)), [0..<3])
        XCTAssertEqual(all("a1 A1", "a1", rx.withCaseSensitive(false)), [0..<2, 3..<5])
    }

    // find.rs::regex_zero_length_matches_advance_by_one_char
    func testRegexZeroLength() {
        let rx = FindOptions.default.withRegex(true)
        XCTAssertEqual(all("baa", "a*", rx), [0..<0, 1..<3])
        XCTAssertEqual(all("ab", "x*", rx), [0..<0, 1..<1, 2..<2])
    }

    // find.rs::errors_leave_buffer_untouched
    func testErrorsLeaveBufferUntouched() {
        let buffer = Buffer.fromText("abc")
        XCTAssertThrowsError(try findAll(buffer, "")) {
            XCTAssertEqual($0 as? FindError, .emptyQuery)
        }
        XCTAssertThrowsError(try findAll(buffer, "", .default.withRegex(true))) {
            XCTAssertEqual($0 as? FindError, .emptyQuery)
        }
        XCTAssertThrowsError(try findAll(buffer, "(", .default.withRegex(true))) {
            guard case .invalidRegex = $0 as? FindError else { return XCTFail("\($0)") }
        }
        var b = Buffer.fromText("abc")
        let v = b.version
        XCTAssertThrowsError(try replaceAll(&b, "(", .default.withRegex(true), "x")) {
            guard case .invalidRegex = $0 as? FindError else { return XCTFail("\($0)") }
        }
        XCTAssertEqual(b.text, "abc")
        XCTAssertEqual(b.version, v)
        XCTAssertThrowsError(try replaceAll(&b, "", .default, "x")) {
            XCTAssertEqual($0 as? FindError, .emptyQuery)
        }
        XCTAssertEqual(b.version, v)
    }

    // find.rs::find_next_and_prev_with_wrap_and_clamping
    func testFindNextPrevWrap() {
        let buffer = Buffer.fromText("a b a")
        let opts = FindOptions.default
        XCTAssertEqual(try! findNext(buffer, "a", opts, fromChar: 0, wrap: false)?.range, 0..<1)
        XCTAssertEqual(try! findNext(buffer, "a", opts, fromChar: 1, wrap: false)?.range, 4..<5)
        XCTAssertEqual(try! findNext(buffer, "a", opts, fromChar: 4, wrap: false)?.range, 4..<5)
        XCTAssertNil(try! findNext(buffer, "a", opts, fromChar: 5, wrap: false))
        XCTAssertEqual(try! findNext(buffer, "a", opts, fromChar: 5, wrap: true)?.range, 0..<1)
        XCTAssertNil(try! findNext(buffer, "a", opts, fromChar: 99, wrap: false))
        XCTAssertEqual(try! findNext(buffer, "a", opts, fromChar: .max, wrap: true)?.range, 0..<1)
        XCTAssertEqual(try! findPrev(buffer, "a", opts, fromChar: 5, wrap: false)?.range, 4..<5)
        XCTAssertEqual(try! findPrev(buffer, "a", opts, fromChar: 4, wrap: false)?.range, 0..<1)
        XCTAssertEqual(try! findPrev(buffer, "a", opts, fromChar: 1, wrap: false)?.range, 0..<1)
        XCTAssertNil(try! findPrev(buffer, "a", opts, fromChar: 0, wrap: false))
        XCTAssertEqual(try! findPrev(buffer, "a", opts, fromChar: 0, wrap: true)?.range, 4..<5)
        let none = Buffer.fromText("bbb")
        XCTAssertNil(try! findNext(none, "a", opts, fromChar: 0, wrap: true))
        XCTAssertNil(try! findPrev(none, "a", opts, fromChar: 3, wrap: true))
    }

    // find.rs::select_all_occurrences_into_multi_cursor_typing
    func testSelectAllOccurrences() throws {
        var buffer = Buffer.fromText("x x  x")
        let selections = try selectAllOccurrences(buffer, "x")
        XCTAssertEqual(selRanges(selections), [0..<1, 2..<3, 5..<6])
        let outcome = try EditEngine.insertText(&buffer, selections: selections, text: "yy")
        XCTAssertEqual(buffer.text, "yy yy  yy")
        XCTAssertEqual(cursors(outcome.selections), [2, 5, 9])
        let b2 = Buffer.fromText("aa")
        XCTAssertEqual(selRanges(try selectAllOccurrences(b2, "a")), [0..<2])
    }

    // find.rs::add_next_occurrence_walks_and_wraps + adjacent termination
    // core/crates/editor/src/find.rs::add_next_adjacent_occurrences_terminate
    func testAddNextOccurrence() throws {
        let buffer = Buffer.fromText("cat cat cat")
        let opts = FindOptions.default
        func one(_ s: Int, _ e: Int) -> SelectionSet {
            SelectionSet([Selection(anchor: s, head: e)])
        }
        var set = try addNextOccurrence(buffer, "cat", opts, current: one(0, 3))!
        XCTAssertEqual(selRanges(set), [0..<3, 4..<7])
        set = try addNextOccurrence(buffer, "cat", opts, current: set)!
        XCTAssertEqual(selRanges(set), [0..<3, 4..<7, 8..<11])
        XCTAssertNil(try addNextOccurrence(buffer, "cat", opts, current: set))
        var two = one(4, 7)
        two.add(Selection(anchor: 8, head: 11))
        let wrapped = try addNextOccurrence(buffer, "cat", opts, current: two)!
        XCTAssertEqual(selRanges(wrapped), [0..<3, 4..<7, 8..<11])
        let cursor = SelectionSet([Selection.cursor(5)])
        XCTAssertEqual(
            selRanges(try addNextOccurrence(buffer, "cat", opts, current: cursor)!), [4..<7])
        XCTAssertEqual(
            selRanges(try addNextOccurrence(buffer, "cat", opts, current: SelectionSet())!), [0..<3]
        )
        XCTAssertNil(
            try addNextOccurrence(
                Buffer.fromText("dog"), "cat", opts, current: SelectionSet([.cursor(0)])))
        let aa = Buffer.fromText("aa")
        let s = try addNextOccurrence(aa, "a", opts, current: one(0, 1))!
        XCTAssertEqual(selRanges(s), [0..<2])
        XCTAssertNil(try addNextOccurrence(aa, "a", opts, current: s))
    }

    // find.rs::add_previous_occurrence_walks_and_wraps
    func testAddPreviousOccurrence() throws {
        let buffer = Buffer.fromText("cat cat cat")
        let opts = FindOptions.default
        func one(_ s: Int, _ e: Int) -> SelectionSet {
            SelectionSet([Selection(anchor: s, head: e)])
        }
        var set = try addPreviousOccurrence(buffer, "cat", opts, current: one(8, 11))!
        XCTAssertEqual(selRanges(set), [4..<7, 8..<11])
        set = try addPreviousOccurrence(buffer, "cat", opts, current: set)!
        XCTAssertEqual(selRanges(set), [0..<3, 4..<7, 8..<11])
        XCTAssertNil(try addPreviousOccurrence(buffer, "cat", opts, current: set))
        let wrapped = try addPreviousOccurrence(buffer, "cat", opts, current: one(0, 3))!
        XCTAssertEqual(selRanges(wrapped), [0..<3, 8..<11])
        let cursor = SelectionSet([Selection.cursor(5)])
        XCTAssertEqual(
            selRanges(try addPreviousOccurrence(buffer, "cat", opts, current: cursor)!), [4..<7])
    }

    // find.rs::replace_all_literal_is_one_transaction
    func testReplaceAllLiteral() throws {
        var buffer = Buffer.fromText("a b a b a")
        let outcome = try replaceAll(&buffer, "a", .default, "xx")
        XCTAssertEqual(buffer.text, "xx b xx b xx")
        XCTAssertEqual(outcome.replacements, 3)
        XCTAssertEqual(outcome.outcome.transaction.edits.count, 3)
        XCTAssertEqual(
            selRanges(outcome.outcome.transaction.selectionsBefore), [0..<1, 4..<5, 8..<9])
        XCTAssertEqual(cursors(outcome.selections), [2, 7, 12])
        let tx = outcome.outcome.transaction
        tx.inverse.apply(&buffer)
        XCTAssertEqual(buffer.text, "a b a b a")
        tx.apply(&buffer)
        XCTAssertEqual(buffer.text, "xx b xx b xx")
        tx.applyInverse(&buffer)
        XCTAssertEqual(buffer.text, "a b a b a")
    }

    // find.rs::replace_all_regex_expands_captures
    func testReplaceAllRegexCaptures() throws {
        let rx = FindOptions.default.withRegex(true)
        var buffer = Buffer.fromText("k1 = v22; k3 = v4;")
        let outcome = try replaceAll(&buffer, "([a-z])([0-9]+)", rx, "$2$1")
        XCTAssertEqual(buffer.text, "1k = 22v; 3k = 4v;")
        XCTAssertEqual(outcome.replacements, 4)
        var b2 = Buffer.fromText("abc123 def45")
        try replaceAll(&b2, "(?P<word>[a-z]+)(?P<num>[0-9]+)", rx, "${num}-${word}")
        XCTAssertEqual(b2.text, "123-abc 45-def")
        var b3 = Buffer.fromText("a a")
        try replaceAll(&b3, "a", rx, "$$1")
        XCTAssertEqual(b3.text, "$1 $1")
        var b4 = Buffer.fromText("a1 b2")
        try replaceAll(&b4, "[0-9]", rx, "[$0]")
        XCTAssertEqual(b4.text, "a[1] b[2]")
    }

    // find.rs::replace_all_case_and_literal_replacement_rules
    func testReplaceAllCaseAndLiteral() throws {
        var buffer = Buffer.fromText("Hello hello HELLO")
        let outcome = try replaceAll(&buffer, "hello", .default.withCaseSensitive(false), "hi")
        XCTAssertEqual(buffer.text, "hi hi hi")
        XCTAssertEqual(outcome.replacements, 3)
        var b2 = Buffer.fromText("a a")
        try replaceAll(&b2, "a", .default, "$1")
        XCTAssertEqual(b2.text, "$1 $1")
    }

    // find.rs::replace_all_no_match_and_identity_semantics
    func testReplaceAllNoMatchAndIdentity() throws {
        var buffer = Buffer.fromText("abc")
        let v = buffer.version
        let outcome = try replaceAll(&buffer, "z", .default, "x")
        XCTAssertEqual(outcome.replacements, 0)
        XCTAssertTrue(outcome.outcome.transaction.isEmpty)
        XCTAssertEqual(buffer.version, v)
        var b2 = Buffer.fromText("a a")
        let o2 = try replaceAll(&b2, "a", .default, "a")
        XCTAssertEqual(o2.replacements, 2)
        XCTAssertEqual(o2.outcome.transaction.edits.count, 2)
        XCTAssertEqual(b2.text, "a a")
    }

    // find.rs::replace_next_replaces_and_respects_wrap
    func testReplaceNext() throws {
        var buffer = Buffer.fromText("a a a")
        let outcome = try replaceNext(&buffer, "a", .default, "X", fromChar: 2, wrap: false)!
        XCTAssertEqual(buffer.text, "a X a")
        XCTAssertEqual(outcome.replacements, 1)
        XCTAssertEqual(cursors(outcome.selections), [3])
        XCTAssertNil(try replaceNext(&buffer, "a", .default, "X", fromChar: 5, wrap: false))
        XCTAssertEqual(buffer.text, "a X a")
        let o2 = try replaceNext(&buffer, "a", .default, "X", fromChar: 5, wrap: true)!
        XCTAssertEqual(buffer.text, "X X a")
        XCTAssertEqual(cursors(o2.selections), [1])
        XCTAssertNil(try replaceNext(&buffer, "a", .default, "X", fromChar: .max, wrap: false))
        let rx = FindOptions.default.withRegex(true)
        var b2 = Buffer.fromText("k1 k2")
        try replaceNext(&b2, "([a-z])([0-9])", rx, "$2$1", fromChar: 0, wrap: false)
        XCTAssertEqual(b2.text, "1k k2")
    }

    // find.rs::iterator_yields_same_matches_lazily
    func testIteratorLazy() throws {
        let buffer = Buffer.fromText("a a a a")
        var it = try findIter(buffer, "a")
        XCTAssertEqual(it.nextMatch()?.range, 0..<1)
        XCTAssertEqual(it.nextMatch()?.range, 2..<3)
        var rest: [Range<Int>] = []
        while let m = it.nextMatch() { rest.append(m.range) }
        XCTAssertEqual(rest, [4..<5, 6..<7])
        XCTAssertEqual(ranges(try findAll(buffer, "a")), [0..<1, 2..<3, 4..<5, 6..<7])
    }

    // find.rs::multi_window_public_scan_over_many_lines
    func testManyLines() throws {
        let text = String(repeating: "compute(input);\n", count: 10_000)
        let buffer = Buffer.fromText(text)
        let found = try findAll(buffer, "compute")
        XCTAssertEqual(found.count, 10_000)
        XCTAssertEqual(found[0].range, 0..<7)
        XCTAssertEqual(found[9_999].start, 9_999 * 16)
    }

    // find.rs::literal_matches_naive_reference_across_windows (randomized) and replace_all property
    func testRandomLiteralMatchesNaiveAndReplace() throws {
        var rng = SplitMixLiteFind(seed: 0x123456)
        let pieces = ["a", "A", "b", "B", " ", "_", "é", "É", "ß", "\n", "1", "."]
        func gen(_ maxCount: Int, minCount: Int = 0) -> String {
            let n = minCount + Int(rng.next() % UInt64(maxCount - minCount + 1))
            var s = ""
            for _ in 0..<n { s += pieces[Int(rng.next() % UInt64(pieces.count))] }
            return s
        }
        for _ in 0..<80 {
            let text = gen(28)
            let needle = gen(3, minCount: 1)
            for caseSensitive in [true, false] {
                for whole in [true, false] {
                    let opts = FindOptions(caseSensitive: caseSensitive, wholeWord: whole)
                    let got = ranges(try findAll(Buffer.fromText(text), needle, opts))
                    // Naive O(n*m) scalar scan.
                    let tc = Array(text.unicodeScalars)
                    let nc = Array(needle.unicodeScalars)
                    var expected: [Range<Int>] = []
                    var i = 0
                    while i + nc.count <= tc.count {
                        var match = true
                        for k in 0..<nc.count {
                            let eq =
                                caseSensitive
                                ? tc[i + k] == nc[k]
                                : String(tc[i + k]).lowercased() == String(nc[k]).lowercased()
                            if !eq {
                                match = false
                                break
                            }
                        }
                        let end = i + nc.count
                        if match {
                            let beforeOK =
                                i == 0
                                || !(tc[i - 1] == "_" || tc[i - 1].properties.isAlphabetic
                                    || tc[i - 1].properties.numericType != nil)
                            let afterOK =
                                end == tc.count
                                || !(tc[end] == "_" || tc[end].properties.isAlphabetic
                                    || tc[end].properties.numericType != nil)
                            if !whole || (beforeOK && afterOK) { expected.append(i..<end) }
                            i = end
                        } else {
                            i += 1
                        }
                    }
                    XCTAssertEqual(
                        got, expected,
                        "text=\(text) needle=\(needle) cs=\(caseSensitive) ww=\(whole)")
                }
            }
            // replaceAll literal equals naive string replacement and undo restores.
            var buffer = Buffer.fromText(text)
            let replacement = gen(4)
            let outcome = try replaceAll(&buffer, needle, .default, replacement)
            let expectedText: String = {
                var out = ""
                var rest = text
                while let r = rest.range(of: needle) {
                    out += rest[..<r.lowerBound] + replacement
                    rest = String(rest[r.upperBound...])
                }
                out += rest
                return out
            }()
            XCTAssertEqual(buffer.text, expectedText)
            XCTAssertEqual(
                outcome.replacements,
                0 == outcome.replacements ? outcome.replacements : outcome.replacements)
            let tx = outcome.outcome.transaction
            tx.applyInverse(&buffer)
            XCTAssertEqual(buffer.text, text)
        }
    }
}

private struct SplitMixLiteFind {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
