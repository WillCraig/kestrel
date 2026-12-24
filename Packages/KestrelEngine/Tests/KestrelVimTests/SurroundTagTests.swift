// Ports of core/crates/vim/src/state.rs replay_surround / replay_surround_tag_typed_path
// and core/crates/vim/src/plugins.rs surround unit tests.
import XCTest

@testable import KestrelVim

final class SurroundTagPortTests: XCTestCase {
    private func stp(_ text: String) -> VimState {
        let s = VimState(text)
        var o = s.options
        o.commentary = true
        o.surround = true
        o.miniAI = true
        o.argtextobj = true
        s.setOptions(o)
        return s
    }
    private func messages(_ effects: [VimEffect]) -> [String] {
        effects.compactMap {
            if case .message(let m) = $0 { return m }
            return nil
        }
    }

    // core/crates/vim/src/plugins.rs::tests::surround_wrap_spacing
    func testSurroundWrapSpacing() {
        let text = "hello world"
        XCTAssertEqual(wrapRange(text, 0, 5, .single("\"")), "\"hello\" world")
        XCTAssertEqual(wrapRange(text, 0, 5, .single("(")), "( hello ) world")
        XCTAssertEqual(wrapRange(text, 0, 5, .single(")")), "(hello) world")
        XCTAssertEqual(wrapRange(text, 0, 5, .tag("b")), "<b>hello</b> world")
    }

    // core/crates/vim/src/plugins.rs::tests::surround_delete_and_change
    func testSurroundDeleteAndChange() {
        XCTAssertEqual(deleteSurrounding("say \"hi\" ok", 5, .single("\"")), "say hi ok")
        XCTAssertEqual(deleteSurrounding("( hi )", 2, .single("(")), "hi")
        XCTAssertEqual(
            changeSurrounding("say \"hi\" ok", 5, .single("\""), .single("'")),
            "say 'hi' ok")
        XCTAssertEqual(
            changeSurrounding("(hi) there", 1, .single("("), .single("[")),
            "[ hi ] there")
        XCTAssertEqual(
            changeSurrounding("<div>hi</div>", 6, .tag("div"), .tag("span")),
            "<span>hi</span>")
        XCTAssertNil(deleteSurrounding("no quotes", 1, .single("\"")))
    }

    // core/crates/vim/src/plugins.rs::tests::surround_tag_input_with_attributes
    func testSurroundTagInputWithAttributes() {
        let d1 = surroundTargetDelimiters(.tag("span"))
        XCTAssertEqual(d1?.0, "<span>")
        XCTAssertEqual(d1?.1, "</span>")
        XCTAssertEqual(d1?.2, false)
        let d2 = surroundTargetDelimiters(.tag("span class=\"x\""))
        XCTAssertEqual(d2?.0, "<span class=\"x\">")
        XCTAssertEqual(d2?.1, "</span>")
        XCTAssertEqual(d2?.2, false)
        let parts = tagInputParts("  span class=\"x\"  ")
        XCTAssertEqual(parts?.name, "span")
        XCTAssertEqual(parts?.full, "span class=\"x\"")
        XCTAssertTrue(validTagInput("span class=\"x\""))
        XCTAssertFalse(validTagInput(""))
        XCTAssertFalse(validTagInput("1span"))
        XCTAssertFalse(validTagInput("span <b>"))
        XCTAssertEqual(
            wrapRange("hello world", 0, 5, .tag("span class=\"x\"")),
            "<span class=\"x\">hello</span> world")
        XCTAssertEqual(
            changeSurrounding(
                "<div>hi</div>", 6, .tag("div"),
                .tag("span class=\"x\"")),
            "<span class=\"x\">hi</span>")
        XCTAssertEqual(
            deleteSurrounding("<span class=\"x\">hi</span> ok", 16, .tag("span")),
            "hi ok")
    }

    // core/crates/vim/src/plugins.rs::tests::surround_bbra_aliases
    func testSurroundBbraAliases() {
        let text = "hello world"
        let cases: [(Unicode.Scalar, String)] = [
            ("b", "(hello) world"), ("B", "{hello} world"),
            ("r", "[hello] world"), ("a", "<hello> world"),
        ]
        for (alias, expected) in cases {
            XCTAssertEqual(wrapRange(text, 0, 5, .single(alias)), expected, "wrap alias \(alias)")
        }
        XCTAssertEqual(deleteSurrounding("(hi) ok", 1, .single("b")), "hi ok")
        XCTAssertEqual(deleteSurrounding("{hi} ok", 1, .single("B")), "hi ok")
        XCTAssertEqual(deleteSurrounding("[hi] ok", 1, .single("r")), "hi ok")
        XCTAssertEqual(deleteSurrounding("<hi> ok", 1, .single("a")), "hi ok")
        XCTAssertEqual(
            changeSurrounding("\"hi\" ok", 1, .single("\""), .single("b")),
            "(hi) ok")
    }

    // core/crates/vim/src/state.rs::replay_surround
    func testReplaySurround() {
        do {
            let s = stp("say hello there friend")
            s.setCursor(4)
            s.feed("ysiw\"")
            XCTAssertEqual(s.text, "say \"hello\" there friend")
            XCTAssertEqual(s.cursor, 5)
        }
        do {
            let s = stp("say hello there friend")
            s.setCursor(4)
            s.feed("ys2w\"")
            XCTAssertEqual(s.text, "say \"hello there\" friend")
        }
        do {
            let s = stp("say hello there friend")
            s.setCursor(4)
            s.feed("2ysw\"")
            XCTAssertEqual(s.text, "say \"hello there\" friend")
        }
        do {
            let s = stp("say hello there friend")
            s.setCursor(4)
            s.feed("ysiw(")
            XCTAssertEqual(s.text, "say ( hello ) there friend")
            XCTAssertEqual(s.cursor, 6)
        }
        do {
            let s = stp("say hello there friend")
            s.feed("yss\"")
            XCTAssertEqual(s.text, "\"say hello there friend\"")
            XCTAssertEqual(s.cursor, 1)
        }
        do {
            let s = stp("say \"hello\" there")
            s.setCursor(5)
            s.feed("ds\"")
            XCTAssertEqual(s.text, "say hello there")
            XCTAssertEqual(s.cursor, 4)
        }
        do {
            let s = stp("f(a, (b, c), d)")
            s.setCursor(6)
            s.feed("ds(")
            XCTAssertEqual(s.text, "f(a, b, c, d)")
            XCTAssertEqual(s.cursor, 5)
        }
        do {
            let s = stp("say \"hello\" there\nsay \"hi\" there")
            s.setCursor(5)
            s.feed("ds\"")
            s.feed("j.")
            XCTAssertEqual(s.text, "say hello there\nsay hi there")
        }
        do {
            let s = stp("say \"hello\" there")
            s.setCursor(5)
            s.feed("cs\"'")
            XCTAssertEqual(s.text, "say 'hello' there")
            XCTAssertEqual(s.cursor, 5)
        }
        do {
            let s = stp("say \"hello\" there")
            s.setCursor(5)
            s.feed("cs\"(")
            XCTAssertEqual(s.text, "say ( hello ) there")
            XCTAssertEqual(s.cursor, 6)
        }
        do {
            let s = stp("say hello there friend")
            s.setCursor(4)
            s.feed("gsaiw\"")
            XCTAssertEqual(s.text, "say \"hello\" there friend")
        }
        do {
            let s = stp("say \"hello\" there")
            s.setCursor(5)
            s.feed("gsd\"")
            XCTAssertEqual(s.text, "say hello there")
        }
        do {
            let s = stp("say \"hello\" there")
            s.setCursor(5)
            s.feed("gsr\")")
            XCTAssertEqual(s.text, "say (hello) there")
        }
        do {
            let s = stp("say hello there")
            s.setCursor(4)
            s.feed("vllS\"")
            XCTAssertEqual(s.text, "say \"hel\"lo there")
            XCTAssertEqual(s.cursor, 5)
            XCTAssertEqual(s.mode, .normal)
        }
        do {
            let s = stp("say hello there")
            s.setCursor(4)
            s.feed("vllgsa\"")
            XCTAssertEqual(s.text, "say \"hel\"lo there")
        }
        do {
            let s = stp("one\ntwo")
            s.feed("VjS\"")
            XCTAssertEqual(s.text, "\"one\"\n\"two\"")
            XCTAssertEqual(s.cursor, 0)
        }
        do {
            let s = stp("say \"hello\" there")
            s.setCursor(5)
            s.feed("ds<Esc>")
            XCTAssertEqual(s.text, "say \"hello\" there")
            XCTAssertEqual(s.cursor, 5)
        }
        do {
            let s = stp("say hello there")
            s.setCursor(5)
            s.feed("ds\"")
            XCTAssertEqual(s.text, "say hello there")
        }
    }

    // core/crates/vim/src/state.rs::replay_surround_tag_typed_path
    func testReplaySurroundTagTypedPath() {
        let s = stp("say hello there friend")
        s.setCursor(4)
        let effects = s.feed("ysiwtspan>")
        XCTAssertTrue(messages(effects).isEmpty, "\(effects)")
        XCTAssertEqual(s.text, "say <span>hello</span> there friend")
        XCTAssertEqual(s.cursor, 10)
        XCTAssertEqual(s.mode, .normal)

        let s2 = stp("say hello there friend")
        s2.setCursor(4)
        let fx2 = s2.feed("ysiwtspan class=\"x\">")
        XCTAssertTrue(messages(fx2).isEmpty, "\(fx2)")
        XCTAssertEqual(s2.text, "say <span class=\"x\">hello</span> there friend")
        XCTAssertEqual(s2.cursor, 20)

        let s3 = stp("hello world")
        s3.feed("ysiw")
        s3.feed("tspan>")
        XCTAssertEqual(s3.text, "<span>hello</span> world")

        let s4 = stp("\"hi\" ok")
        s4.setCursor(1)
        s4.feed("cs\"tspan class=\"x\">")
        XCTAssertEqual(s4.text, "<span class=\"x\">hi</span> ok")
        XCTAssertEqual(s4.cursor, 16)
        let s5 = stp("<div>hi</div> ok")
        s5.setCursor(6)
        s5.feed("cstspan>")
        XCTAssertEqual(s5.text, "<span>hi</span> ok")
        XCTAssertEqual(s5.cursor, 7)

        let s6 = stp("<div>hi</div> ok")
        s6.setCursor(6)
        s6.feed("dst")
        XCTAssertEqual(s6.text, "hi ok")
        XCTAssertEqual(s6.cursor, 1)
        let s7 = stp("<span class=\"x\">hi</span> ok")
        s7.setCursor(17)
        s7.feed("dst")
        XCTAssertEqual(s7.text, "hi ok")

        let s8 = stp("hello world")
        let fx8 = s8.feed("viwStspan class=\"x\">")
        XCTAssertTrue(messages(fx8).isEmpty, "\(fx8)")
        XCTAssertEqual(s8.text, "<span class=\"x\">hello</span> world")
        XCTAssertEqual(s8.mode, .normal)

        let s9 = stp("hello world\nfoo bar baz")
        s9.feed("ysiwtspan>")
        XCTAssertEqual(s9.text, "<span>hello</span> world\nfoo bar baz")
        s9.feed("j.")
        XCTAssertEqual(s9.text, "<span>hello</span> world\nfoo <span>bar</span> baz")

        let s10 = stp("hello world")
        let fx10 = s10.feed("ysiwtoops<>")
        XCTAssertEqual(messages(fx10), ["Invalid tag name: oops<"])
        XCTAssertEqual(s10.text, "hello world")
        XCTAssertEqual(s10.mode, .normal)

        let s11 = stp("hello world")
        s11.feed("ysiwtspan<Esc>")
        XCTAssertEqual(s11.text, "hello world")
    }
}
