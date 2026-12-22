import XCTest
@testable import KestrelCommands

final class KeystrokeTests: XCTestCase {
    // core/crates/commands/src/lib.rs::parses_keystrokes
    func testParsesKeystrokes() throws {
        let k = try Keystroke.parse("cmd-shift-p")
        XCTAssertTrue(k.modifiers.cmd && k.modifiers.shift && !k.modifiers.ctrl)
        XCTAssertEqual(k.key, "p")
        XCTAssertThrowsError(try Keystroke.parse("hyper-p"))
        XCTAssertThrowsError(try Keystroke.parse(""))
    }

    // core/crates/commands/src/lib.rs::parse_is_case_insensitive_and_canonical
    func testParseIsCaseInsensitiveAndCanonical() throws {
        XCTAssertEqual(
            try Keystroke.parse("CMD-Shift-P"),
            try Keystroke.parse("cmd-shift-p")
        )
        XCTAssertEqual(
            try Keystroke.parse("F5").key,
            "f5",
            "named keys lowercase"
        )
        XCTAssertEqual(
            try Keystroke.parse("command-control-option-x").description,
            "cmd-ctrl-alt-x"
        )
        XCTAssertEqual(
            try Keystroke.parse("cmd - shift - p").description,
            "cmd-shift-p"
        )
    }

    // core/crates/commands/src/lib.rs::parse_rejects_duplicates_and_empty_key
    func testParseRejectsDuplicatesAndEmptyKey() {
        XCTAssertThrowsError(try Keystroke.parse("cmd-cmd-p"))
        XCTAssertThrowsError(try Keystroke.parse("cmd-"))
        XCTAssertThrowsError(try Keystroke.parse("-p"))
        XCTAssertThrowsError(try Keystroke.parse("cmd-shift-"))
    }

    // core/crates/commands/src/lib.rs::display_roundtrips
    func testDisplayRoundtrips() throws {
        for s in ["p", "cmd-p", "shift-a", "ctrl-alt-shift-f5", "escape"] {
            let k = try Keystroke.parse(s)
            XCTAssertEqual(try Keystroke.parse(k.description), k, s)
        }
    }

    // core/crates/commands/src/lib.rs::parse_accepts_remaining_modifier_aliases
    func testParseAcceptsRemainingModifierAliases() throws {
        let meta = try Keystroke.parse("meta-x")
        XCTAssertTrue(meta.modifiers.cmd && !meta.modifiers.alt)
        for alias in ["opt-x", "option-x", "alt-x"] {
            let k = try Keystroke.parse(alias)
            XCTAssertTrue(k.modifiers.alt, alias)
            XCTAssertEqual(k.key, "x")
        }
        XCTAssertTrue(try Keystroke.parse("control-x").modifiers.ctrl)
    }

    // core/crates/commands/src/lib.rs::parse_rejects_duplicate_modifiers_across_aliases
    func testParseRejectsDuplicateModifiersAcrossAliases() {
        for dup in ["cmd-meta-p", "ctrl-control-p", "alt-opt-p", "alt-option-p"] {
            XCTAssertThrowsError(try Keystroke.parse(dup), dup)
        }
    }

    // core/crates/commands/src/lib.rs::new_lowercases_and_modifiers_none_checks
    func testNewLowercasesAndModifiersNoneChecks() throws {
        XCTAssertTrue(Modifiers.NONE.isNone)
        XCTAssertTrue(Modifiers().isNone)
        XCTAssertFalse(Modifiers(shift: true).isNone)
        let k = Keystroke.new(Modifiers.NONE, "F5")
        XCTAssertEqual(k.key, "f5")
        XCTAssertTrue(k.modifiers.isNone)
        // The "-" key can be built directly (it cannot be parsed, as
        // "-" is the separator) and displays as itself.
        let dash = Keystroke.new(Modifiers(cmd: true), "-")
        XCTAssertEqual(dash.description, "cmd--")
        XCTAssertThrowsError(try Keystroke.parse("-"))
    }

    // core/crates/commands/src/lib.rs::display_orders_all_modifiers_canonically
    func testDisplayOrdersAllModifiersCanonically() {
        let k = Keystroke(
            modifiers: Modifiers(cmd: true, ctrl: true, alt: true, shift: true),
            key: "P"
        )
        XCTAssertEqual(k.description, "cmd-ctrl-alt-shift-p")
    }

    // core/crates/commands/src/lib.rs::parse_error_display_and_source
    func testParseErrorDisplayAndSource() {
        do {
            _ = try Keystroke.parse("hyper-p")
            XCTFail("expected parse error")
        } catch let err as ParseError {
            XCTAssertEqual(err.description, "invalid keystroke: hyper-p")
            XCTAssertEqual(err.message, "hyper-p")
        } catch {
            XCTFail("unexpected error: \(error)")
        }
    }

    // core/crates/commands/src/lib.rs::modifiers_none_is_false_for_each_flag
    func testModifiersNoneIsFalseForEachFlag() {
        XCTAssertTrue(Modifiers.NONE.isNone)
        XCTAssertTrue(Modifiers().isNone)
        XCTAssertEqual(Modifiers.NONE, Modifiers())
        for m in [
            Modifiers(cmd: true),
            Modifiers(ctrl: true),
            Modifiers(alt: true),
            Modifiers(shift: true),
        ] {
            XCTAssertFalse(m.isNone, "\(m)")
        }
    }

    // core/crates/commands/src/lib.rs::a_lone_modifier_word_parses_as_the_key_itself
    func testALoneModifierWordParsesAsTheKeyItself() throws {
        let k = try Keystroke.parse("shift")
        XCTAssertEqual(k.key, "shift")
        XCTAssertTrue(k.modifiers.isNone)
        XCTAssertEqual(try Keystroke.parse("cmd").key, "cmd")
    }

    // core/crates/commands/src/lib.rs::parse_empty_segment_and_canonical_alias_duplicates
    func testParseEmptySegmentAndCanonicalAliasDuplicates() throws {
        XCTAssertEqual(
            try Keystroke.parse("meta-opt-x").description,
            "cmd-alt-x"
        )
        // Aliases canonicalise before the duplicate check.
        XCTAssertThrowsError(try Keystroke.parse("cmd-command-p"))
        XCTAssertThrowsError(try Keystroke.parse("cmd-cmd-p"))
        // Empty modifier segment between separators is an error.
        XCTAssertThrowsError(try Keystroke.parse("cmd--p"))
        do {
            _ = try Keystroke.parse("cmd-cmd-p")
            XCTFail("expected error")
        } catch let err as ParseError {
            XCTAssertEqual(err.message, "cmd-cmd-p")
        } catch {
            XCTFail("unexpected error: \(error)")
        }
    }
}
