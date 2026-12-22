import XCTest
@testable import KestrelCommands

final class DefaultKeymapsTests: XCTestCase {
    private func dispatch(_ keymap: Keymap, _ keys: String, _ ctx: Context) -> DispatchOutcome {
        var dispatcher = keymap.dispatcher()
        let t0 = ContinuousClock.now
        var outcome: DispatchOutcome = .unbound
        for (i, part) in keys.split(whereSeparator: { $0.isWhitespace }).enumerated() {
            let stroke = try! Keystroke.parse(String(part))
            outcome = dispatcher.dispatch(
                stroke,
                context: ctx,
                at: t0.advanced(by: .milliseconds(10 * i))
            )
        }
        return outcome
    }

    private func bound(_ id: String) -> DispatchOutcome {
        .bound(CommandId(id))
    }

    // core/crates/commands/tests/default_keymaps.rs::embedded_assets_load_cleanly_with_expected_counts
    func testEmbeddedAssetsLoadCleanlyWithExpectedCounts() throws {
        var keymap = Keymap()
        let report = try keymap.loadJson(DEFAULT_KEYMAP_JSON, layer: .default)
        XCTAssertTrue(
            report.isClean,
            "default keymap conflicts: \(report.conflicts)"
        )
        XCTAssertEqual(report.added, 27)
        XCTAssertEqual(keymap.bindingCount, 27)

        let vimReport = try keymap.loadJson(VIM_KEYMAP_JSON, layer: .default)
        XCTAssertTrue(
            vimReport.isClean,
            "Vim layer conflicts with defaults: \(vimReport.conflicts)"
        )
        XCTAssertEqual(vimReport.added, 2)
        XCTAssertEqual(keymap.bindingCount, 29)
    }

    // core/crates/commands/tests/default_keymaps.rs::default_keymap_covers_every_builtin_command
    func testDefaultKeymapCoversEveryBuiltinCommand() {
        let registry = CommandRegistry.withDefaults()
        let keymap = Keymap.withDefaults()
        XCTAssertTrue(
            keymap.unregisteredCommands(in: registry).isEmpty,
            "default keymap binds unregistered commands"
        )
        let bound = Set(keymap.bindings().map { $0.command.asString })
        for command in registry {
            if command.id.asString == "vim.toNormalMode" {
                continue // bound by the Vim layer, tested below
            }
            XCTAssertTrue(
                bound.contains(command.id.asString),
                "unbound built-in: \(command.id)"
            )
        }
        // And the Vim command is bound exactly by the Vim layer.
        XCTAssertFalse(bound.contains("vim.toNormalMode"))
        let vimKeymap = Keymap.withDefaultsAndVim()
        XCTAssertTrue(vimKeymap
            .bindings()
            .contains(where: { $0.command.asString == "vim.toNormalMode" }))
        XCTAssertTrue(vimKeymap.unregisteredCommands(in: registry).isEmpty)
    }

    // core/crates/commands/tests/default_keymaps.rs::no_conflicting_bindings_in_either_layer
    func testNoConflictingBindingsInEitherLayer() throws {
        // LoadReport.isClean is the same-layer clash check; also verify
        // pairwise that no two default-layer bindings share a sequence and
        // overlapping predicates for different commands.
        var keymap = Keymap()
        for (json, name) in [(DEFAULT_KEYMAP_JSON, "default"), (VIM_KEYMAP_JSON, "vim")] {
            let report = try keymap.loadJson(json, layer: .default)
            XCTAssertTrue(
                report.isClean,
                "\(name) layer conflicts: \(report.conflicts)"
            )
        }
        let bindings = keymap.bindings()
        for (i, a) in bindings.enumerated() {
            for b in bindings[(i + 1)...] {
                if a.sequence == b.sequence && a.command != b.command {
                    XCTAssertFalse(
                        a.predicate.overlaps(b.predicate),
                        "conflicting bindings for \(a.sequence): \(a.command) vs \(b.command)"
                    )
                }
            }
        }
    }

    // core/crates/commands/tests/default_keymaps.rs::mac_conventions_dispatch_in_editor
    func testMacConventionsDispatchInEditor() {
        let keymap = Keymap.withDefaults()
        let editor = Context.with("editor")
        let cases: [(String, String)] = [
            ("cmd-shift-p", "workbench.showCommands"),
            ("cmd-p", "finder.show"),
            ("cmd-f", "editor.find"),
            ("cmd-g", "editor.findNext"),
            ("cmd-shift-g", "editor.findPrevious"),
            ("cmd-alt-f", "editor.replace"),
            ("ctrl-g", "editor.goToLine"),
            ("cmd-z", "editor.undo"),
            ("cmd-shift-z", "editor.redo"),
            ("cmd-s", "editor.save"),
            ("cmd-alt-s", "editor.saveAll"),
            ("cmd-n", "file.new"),
            ("cmd-a", "editor.selectAll"),
            ("cmd-alt-arrowdown", "editor.addCursorBelow"),
            ("cmd-alt-arrowup", "editor.addCursorAbove"),
            ("cmd-shift-l", "editor.selectAllOccurrences"),
            ("alt-shift-f", "editor.formatDocument"),
            ("cmd-/", "editor.toggleLineComment"),
            ("cmd-r", "tasks.run"),
            ("cmd-w", "workbench.closeTab"),
            ("cmd-alt-]", "workbench.nextTab"),
            ("cmd-alt-[", "workbench.previousTab"),
            ("alt-z", "workbench.toggleWordWrap"),
            ("cmd-k cmd-s", "editor.openKeybindings"),
            ("cmd-k cmd-v", "vim.toggleMode"),
        ]
        for (keys, command) in cases {
            XCTAssertEqual(
                dispatch(keymap, keys, editor),
                bound(command),
                keys
            )
        }
        // Unconditional bindings fire outside the editor too.
        let nowhere = Context()
        XCTAssertEqual(
            dispatch(keymap, "cmd-shift-p", nowhere),
            bound("workbench.showCommands")
        )
        XCTAssertEqual(dispatch(keymap, "cmd-p", nowhere), bound("finder.show"))
        XCTAssertEqual(
            dispatch(keymap, "cmd-,", nowhere),
            bound("workbench.showSettings")
        )
        XCTAssertEqual(
            dispatch(keymap, "cmd-`", nowhere),
            bound("workbench.toggleTerminal")
        )
        // Editor-gated bindings do not fire without the editor context.
        XCTAssertEqual(
            dispatch(keymap, "cmd-f", nowhere),
            DispatchOutcome.unbound
        )
        XCTAssertEqual(
            dispatch(keymap, "cmd-r", nowhere),
            DispatchOutcome.unbound
        )
    }

    // core/crates/commands/tests/default_keymaps.rs::vim_layer_exits_non_normal_modes_only
    func testVimLayerExitsNonNormalModesOnly() {
        let keymap = Keymap.withDefaultsAndVim()
        for mode in [
            "vim-insert",
            "vim-visual",
            "vim-visual-line",
            "vim-visual-block",
            "vim-replace",
        ] {
            let ctx = Context.fromNames(["editor", mode])
            XCTAssertEqual(
                dispatch(keymap, "escape", ctx),
                bound("vim.toNormalMode"),
                mode
            )
            XCTAssertEqual(
                dispatch(keymap, "ctrl-[", ctx),
                bound("vim.toNormalMode"),
                mode
            )
        }
        // Already normal (or no Vim at all): Escape is not a keymap command.
        let normal = Context.fromNames(["editor", "vim-normal"])
        XCTAssertEqual(
            dispatch(keymap, "escape", normal),
            DispatchOutcome.unbound
        )
        XCTAssertEqual(
            dispatch(keymap, "escape", Context.with("editor")),
            DispatchOutcome.unbound
        )
        // Without the layer loaded, non-normal modes have no exit binding.
        let bare = Keymap.withDefaults()
        let insert = Context.fromNames(["editor", "vim-insert"])
        XCTAssertEqual(dispatch(bare, "escape", insert), DispatchOutcome.unbound)
    }

    // core/crates/commands/tests/default_keymaps.rs::vim_layer_keeps_command_chords_and_leaves_plain_keys_to_vim
    func testVimLayerKeepsCommandChordsAndLeavesPlainKeysToVim() {
        let keymap = Keymap.withDefaultsAndVim()
        // The shell reports `editor` alongside the vim context, so command
        // chords stay live in every Vim mode.
        for mode in ["vim-normal", "vim-insert", "vim-visual"] {
            let ctx = Context.fromNames(["editor", mode])
            XCTAssertEqual(
                dispatch(keymap, "cmd-p", ctx),
                bound("finder.show"),
                mode
            )
            XCTAssertEqual(
                dispatch(keymap, "cmd-z", ctx),
                bound("editor.undo"),
                mode
            )
            XCTAssertEqual(
                dispatch(keymap, "cmd-r", ctx),
                bound("tasks.run"),
                mode
            )
            XCTAssertEqual(
                dispatch(keymap, "cmd-k cmd-v", ctx),
                bound("vim.toggleMode"),
                mode
            )
            // Plain keys are text/motions owned by kestrel-vim: the keymap
            // must not swallow them.
            for key in ["i", "a", "d", "w", "j", "x"] {
                XCTAssertEqual(
                    dispatch(keymap, key, ctx),
                    DispatchOutcome.unbound,
                    "plain key \(key) in \(mode) must reach the Vim engine"
                )
            }
        }
    }

    // core/crates/commands/tests/default_keymaps.rs::cmd_k_is_a_menu_prefix_not_a_command
    func testCmdKIsAMenuPrefixNotACommand() throws {
        // cmd-k prefixes both chords; it must stay pending, never fire.
        let keymap = Keymap.withDefaults()
        var dispatcher = keymap.dispatcher()
        let t0 = ContinuousClock.now
        let editor = Context.with("editor")
        XCTAssertEqual(
            dispatcher.dispatch(try Keystroke.parse("cmd-k"), context: editor, at: t0),
            DispatchOutcome.pending
        )
        XCTAssertEqual(
            dispatcher.dispatch(try Keystroke.parse("cmd-s"), context: editor, at: t0),
            bound("editor.openKeybindings")
        )
    }

    // core/crates/commands/tests/default_keymaps.rs::sequences_in_assets_are_canonical
    func testSequencesInAssetsAreCanonical() throws {
        // Every shipped sequence display-round-trips.
        for binding in Keymap.withDefaultsAndVim().bindings() {
            let reparsed = try KeySequence.parse(binding.sequence.description)
            XCTAssertEqual(reparsed, binding.sequence)
        }
    }
}
