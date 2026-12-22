import XCTest
@testable import KestrelCommands

final class DiscoverabilityTests: XCTestCase {
    // core/crates/commands/src/discoverability.rs::display_formats_mac_conventions
    func testDisplayFormatsMacConventions() throws {
        let cases: [(String, String)] = [
            ("cmd-shift-p", "⌘⇧P"),
            ("cmd-k cmd-s", "⌘K ⌘S"),
            ("ctrl-g", "⌃G"),
            ("alt-z", "⌥Z"),
            ("cmd-,", "⌘,"),
            ("cmd-/", "⌘/"),
            ("cmd-`", "⌘`"),
            ("cmd-alt-arrowdown", "⌘⌥↓"),
            ("escape", "⎋"),
            ("ctrl-[", "⌃["),
            ("cmd-shift-z", "⌘⇧Z"),
            ("shift-f5", "⇧F5"),
            ("space", "Space"),
            ("enter", "↩"),
            ("p", "P"),
        ]
        for (input, expected) in cases {
            let seq = try KeySequence.parse(input)
            XCTAssertEqual(displaySequence(seq), expected, input)
        }
    }

    // core/crates/commands/src/discoverability.rs::default_entries_cover_bound_commands_sorted
    func testDefaultEntriesCoverBoundCommandsSorted() {
        let registry = CommandRegistry.withDefaults()
        let keymap = Keymap.withDefaultsAndVim()
        let entries = discoverabilityEntries(keymap, registry)
        // Every registered command is discoverable under its effective
        // binding(s); vim.toNormalMode has two vim-layer bindings.
        for command in registry {
            XCTAssertTrue(
                entries.contains(where: { $0.command == command.id }),
                "no discoverability entry for \(command.id)"
            )
        }
        let normal = entries.filter { $0.command.asString == "vim.toNormalMode" }
        XCTAssertEqual(normal.count, 2, "escape and ctrl-[ both listed")
        XCTAssertTrue(normal.allSatisfy { e in
            e.when.map { $0.contains("vim-insert") } ?? false
        })
        // Sorted by category, then title, then keys.
        var sorted = entries
        sorted.sort { a, b in
            if a.category != b.category { return a.category < b.category }
            if a.title != b.title { return a.title < b.title }
            if a.keys != b.keys { return a.keys < b.keys }
            if a.command != b.command { return a.command < b.command }
            if a.when != b.when {
                switch (a.when, b.when) {
                case (nil, nil): return false
                case (nil, _): return true
                case (_, nil): return false
                case let (x?, y?): return x < y
                }
            }
            return false
        }
        XCTAssertEqual(entries, sorted)
        // Unconditional bindings export no `when`; editor ones do.
        let paletteEntry = entries.first { $0.command.asString == "workbench.showCommands" }
        XCTAssertNotNil(paletteEntry)
        XCTAssertNil(paletteEntry?.when)
        XCTAssertEqual(paletteEntry?.layer, .default)
        let find = entries.first { $0.command.asString == "editor.find" }
        XCTAssertEqual(find?.when, "editor")
    }

    // core/crates/commands/src/discoverability.rs::user_duplicate_collapses_and_unregistered_skipped
    func testUserDuplicateCollapsesAndUnregisteredSkipped() throws {
        var registry = CommandRegistry()
        try registry.register(Command(id: "editor.undo", title: "Undo", category: "editor"))
        var keymap = Keymap()
        keymap.bind(
            try Binding(KeySequence.parse("cmd-z"), "editor.undo")
                .when("editor")
        )
        keymap.bind(
            try Binding(KeySequence.parse("cmd-z"), "editor.undo")
                .when("editor")
                .inLayer(.user)
        )
        keymap.bind(Binding(try KeySequence.parse("cmd-q"), "not.registered"))
        let entries = discoverabilityEntries(keymap, registry)
        XCTAssertEqual(entries.count, 1, "duplicate collapses, unknown skipped")
        XCTAssertEqual(entries[0].layer, .user, "user layer wins the dedupe")
        XCTAssertEqual(entries[0].keys, "⌘Z")
    }

    // core/crates/commands/src/discoverability.rs::different_contexts_stay_distinct_rows
    func testDifferentContextsStayDistinctRows() throws {
        var registry = CommandRegistry()
        try registry.register(Command(id: "editor.undo", title: "Undo", category: "editor"))
        var keymap = Keymap()
        keymap.bind(
            try Binding(KeySequence.parse("cmd-z"), "editor.undo")
                .when("editor && vim-normal")
        )
        keymap.bind(
            try Binding(KeySequence.parse("cmd-z"), "editor.undo")
                .when("editor")
        )
        let entries = discoverabilityEntries(keymap, registry)
        XCTAssertEqual(entries.count, 2)
        let whens = entries.map { $0.when }
        XCTAssertTrue(whens.contains("editor && vim-normal"))
        XCTAssertTrue(whens.contains("editor"))
        // And the predicate strings round-trip to the same predicates.
        for entry in entries {
            guard let when = entry.when else {
                XCTFail("both rows are conditional")
                continue
            }
            XCTAssertEqual(try Predicate.parse(when).description, when)
        }
    }

    // core/crates/commands/src/discoverability.rs::display_formats_remaining_named_keys
    func testDisplayFormatsRemainingNamedKeys() throws {
        let cases: [(String, String)] = [
            ("arrowup", "↑"),
            ("arrowleft", "←"),
            ("arrowright", "→"),
            ("tab", "⇥"),
            ("backspace", "⌫"),
            ("delete", "⌦"),
            ("home", "Home"),
            ("end", "End"),
            ("pageup", "PgUp"),
            ("pagedown", "PgDn"),
            ("f12", "F12"),
            ("hyper", "Hyper"),
        ]
        for (input, expected) in cases {
            let seq = try KeySequence.parse(input)
            XCTAssertEqual(displaySequence(seq), expected, input)
        }
        // Modifier order is cmd, ctrl, alt, shift with every glyph present.
        let seq = try KeySequence.parse("cmd-ctrl-alt-shift-p")
        XCTAssertEqual(displaySequence(seq), "⌘⌃⌥⇧P")
        // A directly built "-" keystroke displays as the bare glyph.
        let dash = KeySequence.single(Keystroke(modifiers: .NONE, key: "-"))
        XCTAssertEqual(displaySequence(dash), "-")
    }

    // core/crates/commands/src/discoverability.rs::discoverability_entries_empty_keymap_is_empty
    func testDiscoverabilityEntriesEmptyKeymapIsEmpty() {
        let registry = CommandRegistry.withDefaults()
        let keymap = Keymap()
        XCTAssertTrue(discoverabilityEntries(keymap, registry).isEmpty)
    }
}
