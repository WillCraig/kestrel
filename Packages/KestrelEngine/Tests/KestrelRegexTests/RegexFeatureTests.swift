import XCTest
@testable import KestrelRegex

// Type aliases avoid ambiguity with Swift's stdlib `Regex` type.
private typealias Rx = KestrelRegex.Regex
private typealias Match = KestrelRegex.RegexMatch

private func spans(_ regex: Rx, _ text: String) -> [Range<Int>] {
    regex.findAll(in: text).map(\.range)
}

private func spans(_ matches: [Match]) -> [Range<Int>] {
    matches.map(\.range)
}

final class RegexFeatureTests: XCTestCase {

    // MARK: - Literals, escapes, offsets

    func testLiteralsAndEscapedMetacharacters() throws {
        let re = try Rx("abc")
        XCTAssertEqual(re.find(in: "xxabcxx")?.range, 2..<5)
        XCTAssertEqual(re.find(in: "ab")?.range, nil)
        XCTAssertTrue(re.isMatch(in: "zzzabc"))
        XCTAssertFalse(re.isMatch(in: "abab"))

        // Every regex meta character must be matchable via `\`.
        let literal = "a.b+c?d(e)[f]{g}^h$i|j\\k#l&m-n~o"
        let escaped = "a\\.b\\+c\\?d\\(e\\)\\[f\\]\\{g\\}\\^h\\$i\\|j\\\\k\\#l\\&m\\-n\\~o"
        let metaRe = try Rx(escaped)
        let text = "--" + literal + "--"
        let match = try XCTUnwrap(metaRe.find(in: text))
        XCTAssertEqual(match.range, 2..<2 + literal.unicodeScalars.count)
        XCTAssertEqual(match.text, literal)

        // Special escapes.
        XCTAssertEqual(try Rx("a\\tb").find(in: "x\ta\tb")?.range, 2..<5)
        XCTAssertEqual(try Rx("a\\nb").find(in: "a\nb")?.range, 0..<3)
        XCTAssertEqual(try Rx("a\\rb").find(in: "a\rb")?.range, 0..<3)
        XCTAssertEqual(try Rx("\\x41\\x{3B1}").find(in: "Aα")?.range, 0..<2)
        XCTAssertEqual(try Rx("\\u03B1\\U0001F600").find(in: "α😀")?.range, 0..<2)
    }

    func testScalarOffsetsAreUnicodeScalars() throws {
        // "héllo hello": é is one scalar; second word starts at scalar 6.
        let re = try Rx("hello")
        XCTAssertEqual(spans(re, "héllo hello"), [6..<11])
        let é = try XCTUnwrap(try Rx("hé").find(in: "héllo"))
        XCTAssertEqual(é.range, 0..<2)
        XCTAssertEqual(é.text, "hé")

        // Emoji / astral scalars count as one each.
        let emoji = try Rx("a")
        XCTAssertEqual(emoji.find(in: "😀a")?.range, 1..<2)
        XCTAssertEqual(try Rx("😀b").find(in: "x😀b")?.range, 1..<3)
    }

    func testFindFromAndClamping() throws {
        let re = try Rx("a")
        let text = "a b a"
        XCTAssertEqual(re.find(in: text)?.range, 0..<1)
        XCTAssertEqual(re.find(in: text, from: 1)?.range, 4..<5)
        XCTAssertEqual(re.find(in: text, from: 4)?.range, 4..<5)
        XCTAssertNil(re.find(in: text, from: 5))
        XCTAssertNil(re.find(in: text, from: 99))
        XCTAssertEqual(re.find(in: text, from: -10)?.range, 0..<1)
        XCTAssertEqual(spans(Array(re.findIter(in: text, from: 2))), [4..<5])

        // Clamping at the end can still find a zero-length match.
        let empty = try Rx("x*")
        XCTAssertEqual(empty.find(in: "ab", from: 99)?.range, 2..<2)
        XCTAssertEqual(empty.find(in: "ab", from: -3)?.range, 0..<0)

        // Context before `from` remains visible to boundary anchors.
        let word = try Rx("\\bfoo")
        XCTAssertNil(word.find(in: "foo", from: 1))
        XCTAssertEqual(word.find(in: "xfoo foo", from: 1)?.range, 5..<8)
    }

    // MARK: - Anchors, dot, word boundaries

    func testDotAndDotMatchesNewline() throws {
        let dot = try Rx(".")
        XCTAssertEqual(spans(dot, "a\nb"), [0..<1, 2..<3])
        XCTAssertEqual(spans(try Rx("(?s)."), "a\nb"), [0..<1, 1..<2, 2..<3])
        XCTAssertEqual(
            spans(try Rx(".", options: [.multiLine, .dotMatchesNewline]), "a\nb"),
            [0..<1, 1..<2, 2..<3]
        )
        // Scoped disable restores dot semantics.
        let scoped = try Rx("(?s:.)(?-s:.)")
        XCTAssertEqual(scoped.find(in: "\na")?.range, 0..<2)
        XCTAssertNil(scoped.find(in: "\n\n"))
    }

    func testMultiLineAnchorsDefaultAndExplicit() throws {
        let text = "a1\n22 b333\n4"
        // Ported from core/crates/editor/src/find.rs regex_basic_and_line_anchors.
        XCTAssertEqual(spans(try Rx("[0-9]+"), text), [1..<2, 3..<5, 7..<10, 11..<12])
        XCTAssertEqual(spans(try Rx("^[0-9]+"), text), [3..<5, 11..<12])
        XCTAssertEqual(spans(try Rx("[0-9]+$"), text), [1..<2, 7..<10, 11..<12])
        XCTAssertEqual(spans(try Rx("foo\\nbar"), "foo\nbar"), [0..<7])

        // Explicit `(?m)` enables line anchors when options suppress them.
        let singleLine = RegexOptions()
        XCTAssertNil(try Rx("^b", options: singleLine).find(in: "a\nb"))
        XCTAssertEqual(try Rx("(?m)^b", options: singleLine).find(in: "a\nb")?.range, 2..<3)
        XCTAssertNil(try Rx("^b$", options: singleLine).find(in: "a\nb\nc"))
        XCTAssertEqual(
            try Rx("^b$", options: [.multiLine]).find(in: "a\nb\nc")?.range,
            2..<3
        )
        // Inline `(?-m)` disables line anchors inside a multi-line default.
        XCTAssertNil(try Rx("(?-m)^b").find(in: "a\nb"))

        // Text anchors ignore multi-line mode.
        XCTAssertNil(try Rx("\\Ab").find(in: "a\nb"))
        XCTAssertEqual(try Rx("b\\z").find(in: "a\nb")?.range, 2..<3)
        XCTAssertEqual(try Rx("\\A").find(in: "abc")?.range, 0..<0)

        // Empty trailing line anchors.
        XCTAssertEqual(spans(try Rx("(?m)^"), "a\n"), [0..<0, 2..<2])
        XCTAssertEqual(spans(try Rx("(?m)$"), "a\n"), [1..<1, 2..<2])
    }

    func testWordBoundaries() throws {
        // Ported whole-word examples from editor/find.rs.
        let boundary = try Rx("\\bcat\\b")
        XCTAssertEqual(
            spans(boundary, "cat scatter cat _cat cat_"),
            [0..<3, 12..<15]
        )
        XCTAssertEqual(spans(try Rx("\\Bcat\\B"), "scatter cat"), [1..<4])
        XCTAssertEqual(spans(try Rx("\\<cat\\>"), "cat scatter cat"), [0..<3, 12..<15])
        XCTAssertEqual(spans(try Rx("cat\\>"), "cat scatter cat"), [0..<3, 12..<15])
        XCTAssertEqual(spans(try Rx("\\<cat"), "cat scatter cat"), [0..<3, 12..<15])

        // Unicode letters are word scalars; punctuation and edges bound.
        XCTAssertEqual(spans(try Rx("\\bé\\b"), "aé é"), [3..<4])
        XCTAssertEqual(spans(try Rx("\\bcat\\b"), "(cat),cat."), [1..<4, 6..<9])

        // Special word boundary spellings.
        XCTAssertEqual(spans(try Rx("\\b{start}cat"), "cat scatter"), [0..<3])
        XCTAssertEqual(spans(try Rx("cat\\b{end}"), "cat scatter"), [0..<3])
        XCTAssertEqual(try Rx("\\b{start-half}cat").find(in: "cat")?.range, 0..<3)
        XCTAssertEqual(try Rx("cat\\b{end-half}").find(in: "cat")?.range, 0..<3)
    }

    // MARK: - Character classes and Unicode

    func testCharacterClasses() throws {
        XCTAssertEqual(spans(try Rx("[a-z]+"), "ab12cd"), [0..<2, 4..<6])
        XCTAssertEqual(spans(try Rx("[^0-9]+"), "ab12cd34"), [0..<2, 4..<6])
        XCTAssertEqual(spans(try Rx("[0-9A-Fa-f]+"), "xAf09g"), [1..<5])
        XCTAssertEqual(try Rx("[a-]").find(in: "-")?.range, 0..<1)
        XCTAssertEqual(try Rx("[-a]").find(in: "-")?.range, 0..<1)
        XCTAssertEqual(try Rx("[]]").find(in: "]")?.range, 0..<1)
        XCTAssertEqual(spans(try Rx("[^]]+"), "ab]cd"), [0..<2, 3..<5])
        XCTAssertEqual(try Rx("[\\]\\[]+").find(in: "a][b")?.range, 1..<3)
        XCTAssertEqual(try Rx("[\\dA-F]+").find(in: "x12AFz")?.range, 1..<5)
        XCTAssertEqual(try Rx("[\\p{Greek}]+").find(in: "abαβγz")?.range, 2..<5)
    }

    func testPerlClasses() throws {
        // Rust regex `\d` is Unicode Nd (Arabic-Indic ٣ is a decimal digit).
        XCTAssertEqual(spans(try Rx("\\d+"), "a12b٣4c"), [1..<3, 4..<6])
        XCTAssertEqual(spans(try Rx("\\D+"), "12ab34"), [2..<4])
        XCTAssertEqual(try Rx("\\w+").find(in: "héllo_42!")?.range, 0..<8)
        XCTAssertEqual(spans(try Rx("\\W+"), "a! b"), [1..<3])
        XCTAssertEqual(try Rx("\\s+").find(in: "a \t\nb")?.range, 1..<4)
        XCTAssertEqual(try Rx("\\S+").find(in: " \t\nab")?.range, 3..<5)
    }

    func testUnicodeProperties() throws {
        XCTAssertEqual(spans(try Rx("\\p{L}+"), "abc123αβγ"), [0..<3, 6..<9])
        XCTAssertEqual(spans(try Rx("\\p{Nd}+"), "a12٣x"), [1..<4])
        XCTAssertEqual(spans(try Rx("\\p{Greek}+"), "abc αβγ ς"), [4..<7, 8..<9])
        XCTAssertEqual(spans(try Rx("\\p{Lu}"), "aBcD"), [1..<2, 3..<4])
        XCTAssertEqual(spans(try Rx("\\p{Ll}+"), "aBcD"), [0..<1, 2..<3])
        XCTAssertEqual(spans(try Rx("\\p{Letter}+"), "ab12γ"), [0..<2, 4..<5])
        XCTAssertEqual(spans(try Rx("\\p{gc=Lu}"), "aB"), [1..<2])
        XCTAssertEqual(spans(try Rx("\\p{sc=Greek}+"), "aαβ"), [1..<3])
        XCTAssertEqual(spans(try Rx("\\p{Latin}+"), "abα"), [0..<2])
        XCTAssertEqual(spans(try Rx("\\p{Cyrillic}+"), "abЖЯ"), [2..<4])
        XCTAssertEqual(spans(try Rx("\\P{Greek}+"), "aαb"), [0..<1, 2..<3])
        XCTAssertEqual(spans(try Rx("\\p{^Greek}+"), "aαb"), [0..<1, 2..<3])
        XCTAssertEqual(try Rx("\\p{Any}+").find(in: "a\n😀")?.range, 0..<3)
        XCTAssertEqual(try Rx("\\p{ASCII}+").find(in: "éabc")?.range, 1..<4)
        XCTAssertEqual(try Rx("\\p{Alphabetic}+").find(in: "12abc")?.range, 2..<5)
        XCTAssertEqual(try Rx("\\p{White_Space}+").find(in: "a \tb")?.range, 1..<3)
        XCTAssertEqual(try Rx("\\P{L}+").find(in: "abc123def")?.range, 3..<6)
        // Case folding happens before negation (`(?i)\P{Lu}` excludes both
        // cases of letters).
        XCTAssertNil(try Rx("(?i)\\P{Lu}").find(in: "a"))
        XCTAssertEqual(try Rx("(?i)\\P{Lu}").find(in: "1")?.range, 0..<1)
    }

    // MARK: - Groups and captures

    func testGroupsAndCaptures() throws {
        let re = try Rx("(\\w+)-(\\d+)")
        XCTAssertEqual(re.captureCount, 2)
        let text = "ab-12 cd-3"
        let matches = re.findAll(in: text)
        XCTAssertEqual(spans(matches), [0..<5, 6..<10])
        let first = matches[0]
        XCTAssertEqual(first.text, "ab-12")
        XCTAssertEqual(first.captures.count, 3)
        XCTAssertEqual(first[0]?.text, "ab-12")
        XCTAssertEqual(first[1]?.text, "ab")
        XCTAssertEqual(first[1]?.range, 0..<2)
        XCTAssertEqual(first[2]?.text, "12")
        XCTAssertEqual(first[2]?.range, 3..<5)
        XCTAssertNil(first[3])
        XCTAssertNil(first[-1])
        XCTAssertEqual(matches[1][1]?.text, "cd")
        XCTAssertEqual(matches[1][2]?.text, "3")

        // Non-participating optional group is nil.
        let optional = try XCTUnwrap(try Rx("(a)(b)?").find(in: "a"))
        XCTAssertEqual(optional[0]?.text, "a")
        XCTAssertEqual(optional[1]?.text, "a")
        XCTAssertNil(optional[2])

        // Captures overwrite across repetitions (last iteration wins).
        let repeated = try XCTUnwrap(try Rx("(?:(\\w)(\\d))+").find(in: "a1b2"))
        XCTAssertEqual(repeated[0]?.text, "a1b2")
        XCTAssertEqual(repeated[1]?.text, "b")
        XCTAssertEqual(repeated[2]?.text, "2")
    }

    func testNamedCaptures() throws {
        let re = try Rx("(?P<word>[a-z]+)-(?<num>[0-9]+)")
        XCTAssertEqual(re.captureCount, 2)
        XCTAssertEqual(re.captureNames["word"], 1)
        XCTAssertEqual(re.captureNames["num"], 2)
        XCTAssertEqual(re.captureIndex(named: "num"), 2)
        XCTAssertNil(re.captureIndex(named: "missing"))
        let match = try XCTUnwrap(re.find(in: "abc-123"))
        XCTAssertEqual(match["word"]?.text, "abc")
        XCTAssertEqual(match["word"]?.range, 0..<3)
        XCTAssertEqual(match["num"]?.text, "123")
        XCTAssertNil(match["missing"])
        XCTAssertEqual(match.named["word"]?.text, "abc")

        // Unmatched named group is absent from `named` but nil by index.
        let optional = try XCTUnwrap(try Rx("(?<a>a)(?<b>b)?").find(in: "a"))
        XCTAssertEqual(optional["a"]?.text, "a")
        XCTAssertNil(optional["b"])
        XCTAssertNil(optional[2])
    }

    func testNonCapturingGroups() throws {
        let re = try Rx("(?:ab)+")
        XCTAssertEqual(re.captureCount, 0)
        let match = try XCTUnwrap(re.find(in: "ababab"))
        XCTAssertEqual(match.range, 0..<6)
        XCTAssertEqual(match.captures.count, 1)
        XCTAssertEqual(spans(try Rx("(?:a|bc)+"), "abcbc"), [0..<5])
    }

    func testAlternationPriority() throws {
        XCTAssertEqual(try Rx("a|ab").find(in: "ab")?.range, 0..<1)
        XCTAssertEqual(try Rx("ab|a").find(in: "ab")?.range, 0..<2)
        XCTAssertEqual(try Rx("(?:foo|foobar)baz").find(in: "foobarbaz")?.range, 0..<9)
        XCTAssertEqual(try Rx("(a|ab)c").find(in: "abc")?.range, 0..<3)
        // Empty branch is allowed and participates in priority/leftmost rules.
        XCTAssertEqual(try Rx("a|").find(in: "ba")?.range, 0..<0)
        XCTAssertEqual(try Rx("a|").find(in: "ab")?.range, 0..<1)
        XCTAssertEqual(try Rx("b|a").find(in: "ba")?.range, 0..<1)
        XCTAssertEqual(try Rx("|a").find(in: "ba")?.range, 0..<0)
        XCTAssertEqual(spans(try Rx("a|b"), "ab"), [0..<1, 1..<2])
    }

    // MARK: - Quantifiers

    func testQuantifiersGreedyLazyBounded() throws {
        XCTAssertEqual(try Rx("a+").find(in: "baaa")?.range, 1..<4)
        XCTAssertEqual(try Rx("a+?").find(in: "baaa")?.range, 1..<2)
        XCTAssertEqual(try Rx("a*").find(in: "baa")?.range, 0..<0)
        XCTAssertEqual(try Rx("a*?").find(in: "baa")?.range, 0..<0)
        XCTAssertEqual(try Rx("a{2,3}").find(in: "aaaa")?.range, 0..<3)
        XCTAssertEqual(try Rx("a{2,3}?").find(in: "aaaa")?.range, 0..<2)
        XCTAssertEqual(try Rx("a{2}").find(in: "aaaa")?.range, 0..<2)
        XCTAssertEqual(try Rx("a{2}?").find(in: "aaaa")?.range, 0..<2)
        XCTAssertEqual(try Rx("a{2,}").find(in: "aaaa")?.range, 0..<4)
        XCTAssertEqual(try Rx("a{2,}?").find(in: "aaaa")?.range, 0..<2)
        XCTAssertEqual(try Rx("a{0}").find(in: "a")?.range, 0..<0)
        XCTAssertEqual(try Rx("a{0,2}").find(in: "aaa")?.range, 0..<2)
        XCTAssertEqual(try Rx("(?:ab){2}").find(in: "xababy")?.range, 1..<5)
        XCTAssertEqual(try Rx("(?:ab){1,2}").find(in: "ababab")?.range, 0..<4)
        // Quantifier applies to the preceding atom, not the whole run.
        XCTAssertEqual(try Rx("ab+").find(in: "abbb")?.range, 0..<4)
        XCTAssertEqual(try Rx("(a+)+b").find(in: "aaab")?.range, 0..<4)

        // Greedy consumes as much as possible; lazy stops at the first b.
        XCTAssertEqual(try Rx("a.*b").find(in: "a1b2b")?.range, 0..<5)
        XCTAssertEqual(try Rx("a.*?b").find(in: "a1b2b")?.range, 0..<3)
    }

    func testQuantifiersOverEmptyAndOptional() throws {
        XCTAssertEqual(try Rx("(?:ab)?").find(in: "")?.range, 0..<0)
        XCTAssertEqual(try Rx("(?:ab)?").find(in: "ab")?.range, 0..<2)
        XCTAssertEqual(try Rx("(?:a?){3}").find(in: "aa")?.range, 0..<2)
        XCTAssertEqual(try Rx("(?:a?){2,4}").find(in: "aaa")?.range, 0..<3)
        // Empty-body repetition must terminate (visited-state guard).
        let emptyLoop = try Rx("(?:)*")
        XCTAssertEqual(emptyLoop.find(in: "ab")?.range, 0..<0)
        XCTAssertLessThanOrEqual(emptyLoop.findAll(in: "ab").count, 4)
        let nested = try Rx("(?:(?:a*)*)b")
        XCTAssertEqual(nested.find(in: "aaab")?.range, 0..<4)
    }

    func testSwapGreedFlag() throws {
        XCTAssertEqual(try Rx("(?U)a+").find(in: "aaa")?.range, 0..<1)
        XCTAssertEqual(try Rx("(?U)a+?").find(in: "aaa")?.range, 0..<3)
        XCTAssertEqual(try Rx("(?U:a+?)b").find(in: "aaab")?.range, 0..<4)
    }

    // MARK: - Inline flags and options

    func testInlineFlagModes() throws {
        XCTAssertEqual(try Rx("(?i)abc").find(in: "xAbC")?.range, 1..<4)
        XCTAssertEqual(try Rx("(?i:abc)d").find(in: "ABCd")?.range, 0..<4)
        XCTAssertNil(try Rx("(?i:ab)c").find(in: "ABC"))
        XCTAssertEqual(try Rx("a(?i)b").find(in: "aB")?.range, 0..<2)
        XCTAssertNil(try Rx("(?i:a)b").find(in: "AB"))
        XCTAssertEqual(try Rx("(?i)a(?-i)b").find(in: "Ab")?.range, 0..<2)
        XCTAssertNil(try Rx("(?i)a(?-i)b").find(in: "AB"))
        // Flags restore at group close.
        XCTAssertEqual(try Rx("(?:(?i)a)b").find(in: "Ab")?.range, 0..<2)
        XCTAssertNil(try Rx("(?:(?i)a)b").find(in: "AB"))
        // Option-provided case insensitivity.
        let ci = try Rx("abc", options: [.caseInsensitive])
        XCTAssertEqual(spans(ci, "ABC abc AbC"), [0..<3, 4..<7, 8..<11])
    }

    func testIgnoreWhitespaceMode() throws {
        let verbose = try Rx("(?x)a b  # the first two literals\nc")
        XCTAssertEqual(verbose.find(in: "xxabcxx")?.range, 2..<5)
        XCTAssertEqual(try Rx("(?x)a\\ b").find(in: "a b")?.range, 0..<3)
        XCTAssertEqual(try Rx("(?x)[a b]+").find(in: "ab")?.range, 0..<2)
        XCTAssertEqual(try Rx("(?x)a\\#b").find(in: "a#b")?.range, 0..<3)
        // Disabling x inside a scoped group restores literal spaces.
        XCTAssertEqual(try Rx("(?x:a (?-x: )b)").find(in: "a b")?.range, 0..<3)
        let optionX = try Rx(" a b ", options: [.ignoreWhitespace, .multiLine])
        XCTAssertEqual(optionX.find(in: "ab")?.range, 0..<2)
    }

    func testCaseInsensitiveUnicodeFolding() throws {
        // Ported from editor/find.rs case_insensitive_literal (scalar offsets).
        let ci = try Rx("école", options: [.caseInsensitive])
        XCTAssertEqual(spans(ci, "ÉCOLE école"), [0..<5, 6..<11])
        XCTAssertEqual(try Rx("(?i)é").find(in: "É")?.range, 0..<1)

        // Greek sigma simple folding: σ, Σ, ς all match each other.
        for pattern in ["σ", "Σ", "ς"] {
            let re = try Rx("(?i)" + pattern)
            XCTAssertEqual(re.find(in: "σ")?.range, 0..<1)
            XCTAssertEqual(re.find(in: "Σ")?.range, 0..<1)
            XCTAssertEqual(re.find(in: "ς")?.range, 0..<1)
        }

        // Kelvin sign folds to k.
        XCTAssertEqual(try Rx("(?i)k").find(in: "\u{212A}")?.range, 0..<1)

        // Simple one-to-one folding: ß does not expand to SS.
        XCTAssertEqual(try Rx("(?i)ß").find(in: "ß")?.range, 0..<1)
        XCTAssertNil(try Rx("(?i)ß").find(in: "SS"))

        // Classes and ranges respect case folding.
        XCTAssertEqual(try Rx("(?i)[a-z]+").find(in: "AbZ")?.range, 0..<3)
        XCTAssertNil(try Rx("(?i)[^a]").find(in: "A"))
        XCTAssertEqual(try Rx("(?i)[^a]").find(in: "b")?.range, 0..<1)
        XCTAssertEqual(try Rx("(?i)\\p{Lu}+").find(in: "abc")?.range, 0..<3)
        XCTAssertNil(try Rx("(?i)\\p{Greek}").find(in: "z"))
        XCTAssertEqual(try Rx("(?i)\\p{Greek}").find(in: "Ω")?.range, 0..<1)
    }

    // MARK: - Replacement expansion

    func testReplacementCaptureExpansion() throws {
        // Ported from editor/find.rs replace_all_regex_expands_captures.
        let re = try Rx("([a-z])([0-9]+)")
        XCTAssertEqual(
            re.replaceAll(in: "k1 = v22; k3 = v4;", with: "$2$1"),
            "1k = 22v; 3k = 4v;"
        )

        let named = try Rx("(?P<word>[a-z]+)(?P<num>[0-9]+)")
        XCTAssertEqual(
            named.replaceAll(in: "abc123 def45", with: "${num}-${word}"),
            "123-abc 45-def"
        )

        let a = try Rx("a")
        XCTAssertEqual(a.replaceAll(in: "a a", with: "$$1"), "$1 $1")
        XCTAssertEqual(try Rx("[0-9]").replaceAll(in: "a1 b2", with: "[$0]"), "a[1] b[2]")
        XCTAssertEqual(a.replaceAll(in: "a a", with: "x"), "x x")
        XCTAssertEqual(try Rx("z").replaceAll(in: "abc", with: "x"), "abc")
        XCTAssertEqual(a.replaceAll(in: "a", with: ""), "")

        // Zero-length matches splice the template at each accepted position.
        // Mirrors Regex::find_iter semantics: "baa" with a* is (0,0),(1,3).
        XCTAssertEqual(try Rx("a*").replaceAll(in: "baa", with: "<$0>"), "<>b<aa>")
        XCTAssertEqual(try Rx("x*").replaceAll(in: "ab", with: "-"), "-a-b-")
    }

    func testReplacementTemplateEdgesAndLiteralFallback() throws {
        let re = try Rx("(\\w+)@example\\.com")
        let match = try XCTUnwrap(re.find(in: "user@example.com"))
        XCTAssertEqual(re.expandReplacement(template: "$1@kestrel.dev", match: match), "user@kestrel.dev")
        XCTAssertEqual(re.expandReplacement(template: "${1}@kestrel.dev", match: match), "user@kestrel.dev")
        XCTAssertEqual(re.expandReplacement(template: "$0", match: match), "user@example.com")
        XCTAssertEqual(re.expandReplacement(template: "$$", match: match), "$")
        XCTAssertEqual(re.expandReplacement(template: "$$1", match: match), "$1")
        XCTAssertEqual(re.expandReplacement(template: "$nope|X", match: match), "|X")
        XCTAssertEqual(re.expandReplacement(template: "${nope}|X", match: match), "|X")
        XCTAssertEqual(re.expandReplacement(template: "$2|X", match: match), "|X")
        XCTAssertEqual(re.expandReplacement(template: "${1}x", match: match), "userx")
        // `$1x` is the longest name "1x", which is unknown -> empty.
        XCTAssertEqual(re.expandReplacement(template: "$1x", match: match), "")
        XCTAssertEqual(re.expandReplacement(template: "", match: match), "")
        XCTAssertEqual(re.expandReplacement(template: "a$b", match: match), "a")
        XCTAssertEqual(re.expandReplacement(template: "$", match: match), "$")
        XCTAssertEqual(re.expandReplacement(template: "$ ", match: match), "$ ")
        XCTAssertEqual(re.expandReplacement(template: "$-", match: match), "$-")
        XCTAssertEqual(re.expandReplacement(template: "${1", match: match), "${1")
        XCTAssertEqual(re.expandReplacement(template: "$$$0", match: match), "$user@example.com")

        let named = try Rx("(?P<user>\\w+)@example\\.com")
        let namedMatch = try XCTUnwrap(named.find(in: "user@example.com"))
        XCTAssertEqual(named.expandReplacement(template: "$user@x", match: namedMatch), "user@x")
        XCTAssertEqual(named.expandReplacement(template: "${user}@x", match: namedMatch), "user@x")
        // Braced names can contain characters unbraced names cannot.
        let odd = try Rx("(?P<a.b>x)")
        let oddMatch = try XCTUnwrap(odd.find(in: "x"))
        XCTAssertEqual(odd.expandReplacement(template: "${a.b}!", match: oddMatch), "x!")
    }

    func testEscapeHelper() throws {
        let literal = "a.b+c?d(e)[f]{g}^h$i|j\\k#l&m-n~o"
        let escaped = Rx.escape(literal)
        XCTAssertEqual(try Rx(escaped).find(in: "xx" + literal)?.range, 2..<2 + literal.unicodeScalars.count)
        XCTAssertEqual(Rx.escape("abc é"), "abc é")
        XCTAssertEqual(Rx.escape(""), "")
        XCTAssertEqual(try Rx(Rx.escape("$1 (test)")).find(in: "$1 (test)")?.range, 0..<9)
    }

    func testProbePrefiltersAndFallback() throws {
        // Fixed-offset class probe with prefix-mask verification.
        let probe = try Rx("[a-z][0-9]+")
        XCTAssertEqual(probe.find(in: "x 42 abc123")?.range, 7..<11)
        XCTAssertEqual(probe.find(in: "compute_0 e9")?.range, 10..<12)
        XCTAssertNil(probe.find(in: "compute_0 e_9"))
        // Non-ASCII literal, Unicode case folding and probe high bytes.
        XCTAssertEqual(try Rx("é").find(in: "ascii é")?.range, 6..<7)
        XCTAssertEqual(try Rx("(?i)é").find(in: "xxÉyy")?.range, 2..<3)
        XCTAssertEqual(try Rx("(?i)k").find(in: "xx\u{212A}yy")?.range, 2..<3)
        XCTAssertEqual(try Rx("(?i)needle").find(in: "some NEEDLE here")?.range, 5..<11)
        XCTAssertEqual(try Rx("é").find(in: "😀é")?.range, 1..<2)
        XCTAssertEqual(try Rx("\\p{Greek}+").find(in: "abc αβγ")?.range, 4..<7)
        // Alternation, nullable and anchored probe paths.
        XCTAssertEqual(try Rx("foo|bar").find(in: "xxbar")?.range, 2..<5)
        XCTAssertEqual(try Rx("a?b").find(in: "xxab")?.range, 2..<4)
        XCTAssertEqual(try Rx("a?b").find(in: "xxb")?.range, 2..<3)
        XCTAssertEqual(try Rx("(?:ab)+").find(in: "xababY")?.range, 1..<5)
        XCTAssertEqual(try Rx("(?m)^[a-z][0-9]+").find(in: "x\nb12")?.range, 2..<5)
        XCTAssertNil(try Rx("(?m)^[a-z][0-9]+").find(in: "a\n b12"))
        // Long partial match past the anchored-scan cap falls back to the
        // unanchored NFA without losing the match.
        let run = String(repeating: "a", count: 400)
        XCTAssertEqual(try Rx("a+b").find(in: run + "b")?.range, 0..<401)
        XCTAssertNil(try Rx("a+b").find(in: run + "c"))
        XCTAssertNil(try Rx("(a+)+b").find(in: run + "c"))
    }
}
