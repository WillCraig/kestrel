import XCTest
import KestrelTestSupport
@testable import KestrelCommands

private func stroke(_ s: String) -> Keystroke {
    try! Keystroke.parse(s)
}

private func seq(_ s: String) -> KeySequence {
    try! KeySequence.parse(s)
}

private func editorCtx() -> Context {
    Context.with(CTX_EDITOR)
}

private func at(_ t0: Instant, _ ms: Int) -> Instant {
    t0.advanced(by: .milliseconds(ms))
}

private func randomString(
    _ rng: inout SplitMix64,
    from chars: [Character],
    maxLen: Int
) -> String {
    let len = rng.nextInt(upperBound: maxLen + 1)
    var out = ""
    out.reserveCapacity(len)
    for _ in 0..<len {
        out.append(chars[rng.nextInt(upperBound: chars.count)])
    }
    return out
}

private let printableAscii: [Character] = (32...126).map { Character(UnicodeScalar($0)!) }

final class KeymapTests: XCTestCase {
    private func expectLoadError(
        _ km: inout Keymap,
        _ json: String,
        layer: Layer = .user,
        file: StaticString = #filePath,
        line: UInt = #line
    ) -> LoadError? {
        do {
            _ = try km.loadJson(json, layer: layer)
            XCTFail("expected LoadError", file: file, line: line)
            return nil
        } catch let e as LoadError {
            return e
        } catch {
            XCTFail("unexpected error: \(error)", file: file, line: line)
            return nil
        }
    }

    // --- sequences -------------------------------------------------------

    // core/crates/commands/src/keymap.rs::sequence_parse_single_and_chord
    func testSequenceParseSingleAndChord() throws {
        XCTAssertEqual(seq("cmd-shift-p").len, 1)
        let chord = seq("cmd-k cmd-s")
        XCTAssertEqual(chord.len, 2)
        XCTAssertEqual(chord.first, stroke("cmd-k"))
        XCTAssertEqual(chord.last, stroke("cmd-s"))
        XCTAssertEqual(chord.description, "cmd-k cmd-s")
        XCTAssertEqual(seq("  cmd-k\t  cmd-s  "), chord)
    }

    // core/crates/commands/src/keymap.rs::sequence_parse_rejects_invalid
    func testSequenceParseRejectsInvalid() {
        XCTAssertThrowsError(try KeySequence.parse(""))
        XCTAssertThrowsError(try KeySequence.parse("   "))
        XCTAssertThrowsError(try KeySequence.parse("cmd-k hyper-s"))
        let tooLong = Array(repeating: stroke("a"), count: MAX_SEQUENCE_LEN + 1)
        XCTAssertThrowsError(try KeySequence(tooLong))
        XCTAssertTrue(seq("cmd-k").isPrefix(of: seq("cmd-k cmd-s")))
        XCTAssertTrue(seq("cmd-k").isProperPrefix(of: seq("cmd-k cmd-s")))
        XCTAssertFalse(seq("cmd-k cmd-s").isProperPrefix(of: seq("cmd-k cmd-s")))
    }

    // --- predicates ------------------------------------------------------

    // core/crates/commands/src/keymap.rs::predicate_precedence_not_and_or
    func testPredicatePrecedenceNotAndOr() throws {
        // && binds tighter than ||: a || (b && c)
        let p = try Predicate.parse("a || b && c")
        XCTAssertTrue(p.evaluate(Context.with("a")))
        XCTAssertFalse(p.evaluate(Context.with("b")))
        XCTAssertTrue(p.evaluate(Context.fromNames(["b", "c"])))
        // ! binds tightest: (!a) && b
        let p2 = try Predicate.parse("!a && b")
        XCTAssertTrue(p2.evaluate(Context.with("b")))
        XCTAssertFalse(p2.evaluate(Context.fromNames(["a", "b"])))
        // parentheses override
        let p3 = try Predicate.parse("(a || b) && c")
        XCTAssertFalse(p3.evaluate(Context.with("a")))
        XCTAssertTrue(p3.evaluate(Context.fromNames(["a", "c"])))
        XCTAssertTrue(
            try Predicate.parse("editor && !terminal")
                .evaluate(Context.with("editor"))
        )
    }

    // core/crates/commands/src/keymap.rs::predicate_parse_errors_and_display_roundtrip
    func testPredicateParseErrorsAndDisplayRoundtrip() throws {
        for bad in ["", "a &&", "(a", "a b", "a & b", "a | b", "&& a", "()", "!"] {
            XCTAssertThrowsError(try Predicate.parse(bad), "\(bad) should not parse")
        }
        for good in [
            "true",
            "false",
            "editor",
            "editor && vim-normal",
            "a || (b && c)",
            "!(a || b)",
            "!editor",
        ] {
            let p = try Predicate.parse(good)
            let reparsed = try Predicate.parse(p.description)
            XCTAssertEqual(p, reparsed, "display roundtrip for \(good)")
        }
        XCTAssertEqual(try Predicate.parse("true"), .always)
        XCTAssertEqual(try Predicate.parse("false"), .never)
    }

    // core/crates/commands/src/keymap.rs::predicate_specificity_and_overlap
    func testPredicateSpecificityAndOverlap() throws {
        XCTAssertEqual(Predicate.always.specificity, 0)
        XCTAssertEqual(
            try Predicate.parse("editor && vim-normal").specificity,
            2
        )
        XCTAssertFalse(Predicate.never.overlaps(.always))
        let notEditor = try Predicate.parse("!editor")
        let editor = try Predicate.parse("editor")
        XCTAssertFalse(notEditor.overlaps(editor))
        XCTAssertTrue(editor.overlaps(try Predicate.parse("terminal")))
    }

    // --- dispatch: basics ------------------------------------------------

    // core/crates/commands/src/keymap.rs::dispatch_single_bound_and_unbound
    func testDispatchSingleBoundAndUnbound() {
        var km = Keymap()
        km.bind(Binding(seq("cmd-shift-p"), "workbench.showCommands"))
        var d = km.dispatcher()
        let t0 = ContinuousClock.now
        XCTAssertEqual(
            d.dispatch(stroke("cmd-shift-p"), context: Context(), at: t0),
            .bound(CommandId("workbench.showCommands"))
        )
        XCTAssertEqual(
            d.dispatch(stroke("cmd-x"), context: Context(), at: t0),
            .unbound
        )
    }

    // core/crates/commands/src/keymap.rs::dispatch_chord_pending_then_bound
    func testDispatchChordPendingThenBound() {
        var km = Keymap()
        km.bind(Binding(seq("cmd-k cmd-s"), "editor.openKeybindings"))
        var d = km.dispatcher()
        let t0 = ContinuousClock.now
        XCTAssertEqual(
            d.dispatch(stroke("cmd-k"), context: Context(), at: t0),
            .pending
        )
        XCTAssertEqual(d.pending, seq("cmd-k").strokes)
        XCTAssertEqual(
            d.dispatch(stroke("cmd-s"), context: Context(), at: at(t0, 100)),
            .bound(CommandId("editor.openKeybindings"))
        )
        XCTAssertFalse(d.isPending)
    }

    // core/crates/commands/src/keymap.rs::dispatch_chord_wrong_second_stroke_unbound_and_clears
    func testDispatchChordWrongSecondStrokeUnboundAndClears() {
        var km = Keymap()
        km.bind(Binding(seq("cmd-k cmd-s"), "editor.openKeybindings"))
        km.bind(Binding(seq("cmd-p"), "finder.show"))
        var d = km.dispatcher()
        let t0 = ContinuousClock.now
        XCTAssertEqual(
            d.dispatch(stroke("cmd-k"), context: Context(), at: t0),
            .pending
        )
        XCTAssertEqual(
            d.dispatch(stroke("cmd-x"), context: Context(), at: t0),
            .unbound
        )
        XCTAssertFalse(d.isPending)
        // fresh strokes work immediately after a failed chord
        XCTAssertEqual(
            d.dispatch(stroke("cmd-p"), context: Context(), at: t0),
            .bound(CommandId("finder.show"))
        )
    }

    // core/crates/commands/src/keymap.rs::dispatch_context_gates_binding
    func testDispatchContextGatesBinding() throws {
        var km = Keymap()
        km.bind(
            try Binding(seq("cmd-f"), "editor.find")
                .when("editor")
        )
        var d = km.dispatcher()
        let t0 = ContinuousClock.now
        XCTAssertEqual(
            d.dispatch(stroke("cmd-f"), context: editorCtx(), at: t0),
            .bound(CommandId("editor.find"))
        )
        XCTAssertEqual(
            d.dispatch(stroke("cmd-f"), context: Context.with("terminal"), at: t0),
            .unbound
        )
    }

    // --- dispatch: precedence --------------------------------------------

    // core/crates/commands/src/keymap.rs::precedence_user_overrides_default
    func testPrecedenceUserOverridesDefault() throws {
        var km = Keymap()
        km.bind(
            try Binding(seq("cmd-z"), "editor.undo")
                .when("editor")
        )
        km.bind(
            try Binding(seq("cmd-z"), "my.undo")
                .when("editor")
                .inLayer(.user)
        )
        var d = km.dispatcher()
        XCTAssertEqual(
            d.dispatch(stroke("cmd-z"), context: editorCtx(), at: ContinuousClock.now),
            .bound(CommandId("my.undo"))
        )
    }

    // core/crates/commands/src/keymap.rs::precedence_specific_predicate_wins_within_layer
    func testPrecedenceSpecificPredicateWinsWithinLayer() throws {
        var km = Keymap()
        km.bind(
            try Binding(seq("cmd-k"), "generic")
                .when("editor")
        )
        km.bind(
            try Binding(seq("cmd-k"), "specific")
                .when("editor && vim-normal")
        )
        var d = km.dispatcher()
        let t0 = ContinuousClock.now
        XCTAssertEqual(
            d.dispatch(stroke("cmd-k"), context: editorCtx(), at: t0),
            .bound(CommandId("generic"))
        )
        let vimCtx = Context.fromNames(["editor", "vim-normal"])
        XCTAssertEqual(
            d.dispatch(stroke("cmd-k"), context: vimCtx, at: t0),
            .bound(CommandId("specific"))
        )
    }

    // core/crates/commands/src/keymap.rs::precedence_later_registration_wins_tie_and_reports_conflict
    func testPrecedenceLaterRegistrationWinsTieAndReportsConflict() throws {
        var km = Keymap()
        let first = try Binding(seq("cmd-k"), "first").when("editor")
        XCTAssertTrue(km.bind(first).isEmpty)
        let second = try Binding(seq("cmd-k"), "second").when("editor")
        let conflicts = km.bind(second)
        XCTAssertEqual(conflicts.count, 1)
        XCTAssertEqual(conflicts[0].existingCommand, CommandId("first"))
        XCTAssertEqual(conflicts[0].incomingCommand, CommandId("second"))
        var d = km.dispatcher()
        XCTAssertEqual(
            d.dispatch(stroke("cmd-k"), context: editorCtx(), at: ContinuousClock.now),
            .bound(CommandId("second"))
        )
    }

    // core/crates/commands/src/keymap.rs::duplicate_binding_is_noop
    func testDuplicateBindingIsNoop() {
        var km = Keymap()
        let b = Binding(seq("cmd-z"), "editor.undo")
        XCTAssertTrue(km.bind(b).isEmpty)
        XCTAssertTrue(km.bind(b).isEmpty)
        XCTAssertEqual(km.bindingCount, 1)
    }

    // --- dispatch: timeouts ------------------------------------------------

    private func chordWithFallback() -> Keymap {
        var km = Keymap()
        km.bind(Binding(seq("cmd-k"), "fallback"))
        km.bind(Binding(seq("cmd-k cmd-s"), "chord"))
        return km
    }

    // core/crates/commands/src/keymap.rs::chord_timeout_fires_fallback_via_poll
    func testChordTimeoutFiresFallbackViaPoll() {
        let km = chordWithFallback()
        var d = Dispatcher.withTimeout(km, .milliseconds(1000))
        let t0 = ContinuousClock.now
        XCTAssertEqual(
            d.dispatch(stroke("cmd-k"), context: Context(), at: t0),
            .pending
        )
        XCTAssertEqual(
            d.poll(context: Context(), at: at(t0, 999)),
            .idle
        )
        XCTAssertEqual(
            d.poll(context: Context(), at: at(t0, 1000)),
            .timedOut(CommandId("fallback"))
        )
        XCTAssertFalse(d.isPending)
        XCTAssertEqual(
            d.poll(context: Context(), at: at(t0, 2000)),
            .idle
        )
    }

    // core/crates/commands/src/keymap.rs::chord_timeout_without_fallback
    func testChordTimeoutWithoutFallback() {
        var km = Keymap()
        km.bind(Binding(seq("cmd-k cmd-s"), "chord"))
        var d = km.dispatcher()
        let t0 = ContinuousClock.now
        XCTAssertEqual(
            d.dispatch(stroke("cmd-k"), context: Context(), at: t0),
            .pending
        )
        XCTAssertEqual(
            d.poll(context: Context(), at: at(t0, 5000)),
            .timedOut(nil)
        )
    }

    // core/crates/commands/src/keymap.rs::chord_deadline_slides_on_each_stroke
    func testChordDeadlineSlidesOnEachStroke() {
        var km = Keymap()
        km.bind(Binding(seq("cmd-k cmd-s cmd-x"), "deep"))
        var d = Dispatcher.withTimeout(km, .milliseconds(1000))
        let t0 = ContinuousClock.now
        let ctx = Context()
        XCTAssertEqual(
            d.dispatch(stroke("cmd-k"), context: ctx, at: t0),
            .pending
        )
        XCTAssertEqual(
            d.dispatch(stroke("cmd-s"), context: ctx, at: at(t0, 900)),
            .pending
        )
        // 1500ms after the first stroke but only 600ms after the second:
        // the sliding deadline keeps the chord alive.
        XCTAssertEqual(d.poll(context: ctx, at: at(t0, 1500)), .idle)
        XCTAssertEqual(
            d.dispatch(stroke("cmd-x"), context: ctx, at: at(t0, 1700)),
            .bound(CommandId("deep"))
        )
    }

    // core/crates/commands/src/keymap.rs::stroke_after_deadline_fires_fallback_then_processes
    func testStrokeAfterDeadlineFiresFallbackThenProcesses() {
        var km = chordWithFallback()
        km.bind(Binding(seq("cmd-p"), "finder.show"))
        var d = Dispatcher.withTimeout(km, .milliseconds(1000))
        let t0 = ContinuousClock.now
        let ctx = Context()
        XCTAssertEqual(
            d.dispatch(stroke("cmd-k"), context: ctx, at: t0),
            .pending
        )
        // Stroke arrives after the deadline: fallback fires first...
        XCTAssertEqual(
            d.dispatch(stroke("cmd-p"), context: ctx, at: at(t0, 2000)),
            .bound(CommandId("fallback"))
        )
        // ...and the arriving stroke's own outcome is delivered next.
        XCTAssertEqual(
            d.poll(context: ctx, at: at(t0, 2000)),
            .bound(CommandId("finder.show"))
        )
        XCTAssertEqual(d.poll(context: ctx, at: at(t0, 2000)), .idle)
    }

    // core/crates/commands/src/keymap.rs::reset_clears_pending_chord
    func testResetClearsPendingChord() {
        let km = chordWithFallback()
        var d = km.dispatcher()
        let t0 = ContinuousClock.now
        XCTAssertEqual(
            d.dispatch(stroke("cmd-k"), context: Context(), at: t0),
            .pending
        )
        d.reset()
        XCTAssertFalse(d.isPending)
        XCTAssertEqual(
            d.poll(context: Context(), at: at(t0, 5000)),
            .idle
        )
    }

    // core/crates/commands/src/keymap.rs::context_mismatch_longer_chord_does_not_block_exact
    func testContextMismatchLongerChordDoesNotBlockExact() throws {
        // The longer chord only exists in the terminal; in the editor the
        // exact binding must fire immediately, not after the timeout.
        var km = Keymap()
        km.bind(Binding(seq("cmd-k"), "editor.k"))
        km.bind(
            try Binding(seq("cmd-k cmd-s"), "terminal.chord")
                .when("terminal")
        )
        var d = km.dispatcher()
        let t0 = ContinuousClock.now
        XCTAssertEqual(
            d.dispatch(stroke("cmd-k"), context: editorCtx(), at: t0),
            .bound(CommandId("editor.k"))
        )
        XCTAssertEqual(
            d.dispatch(stroke("cmd-k"), context: Context.with("terminal"), at: t0),
            .pending
        )
        XCTAssertEqual(
            d.dispatch(stroke("cmd-s"), context: Context.with("terminal"), at: t0),
            .bound(CommandId("terminal.chord"))
        )
    }

    // --- defaults ----------------------------------------------------------

    // core/crates/commands/src/keymap.rs::default_keymap_dispatches_and_chords
    func testDefaultKeymapDispatchesAndChords() {
        let km = Keymap.withDefaults()
        var d = km.dispatcher()
        let t0 = ContinuousClock.now
        XCTAssertEqual(
            d.dispatch(stroke("cmd-shift-p"), context: editorCtx(), at: t0),
            .bound(CommandId("workbench.showCommands"))
        )
        XCTAssertEqual(
            d.dispatch(stroke("cmd-k"), context: editorCtx(), at: t0),
            .pending
        )
        XCTAssertEqual(
            d.dispatch(stroke("cmd-s"), context: editorCtx(), at: t0),
            .bound(CommandId("editor.openKeybindings"))
        )
        // every default binding targets a registered default command
        let registry = CommandRegistry.withDefaults()
        XCTAssertTrue(km.unregisteredCommands(in: registry).isEmpty)
    }

    // --- JSON loading ------------------------------------------------------

    // core/crates/commands/src/keymap.rs::json_load_defaults_then_user_override
    func testJsonLoadDefaultsThenUserOverride() throws {
        var km = Keymap()
        let report = try km.loadJson(
            #"{"bindings": [{"keys": "cmd-z", "command": "editor.undo", "when": "editor"}]}"#,
            layer: .default
        )
        XCTAssertEqual(report.added, 1)
        XCTAssertTrue(report.isClean)
        let userReport = try km.loadUserJson(
            #"{"bindings": [{"keys": "cmd-z", "command": "my.undo", "when": "editor"}]}"#
        )
        XCTAssertEqual(userReport.added, 1)
        XCTAssertTrue(
            userReport.isClean,
            "user-over-default is an override, not a conflict"
        )
        var d = km.dispatcher()
        XCTAssertEqual(
            d.dispatch(stroke("cmd-z"), context: editorCtx(), at: ContinuousClock.now),
            .bound(CommandId("my.undo"))
        )
    }

    // core/crates/commands/src/keymap.rs::json_bare_array_form
    func testJsonBareArrayForm() throws {
        var km = Keymap()
        let report = try km.loadUserJson(
            #"[{"keys": "cmd-p", "command": "finder.show"}]"#
        )
        XCTAssertEqual(report.added, 1)
        XCTAssertEqual(km.bindingCount, 1)
    }

    // core/crates/commands/src/keymap.rs::json_same_layer_conflict_reported
    func testJsonSameLayerConflictReported() throws {
        var km = Keymap()
        let report = try km.loadUserJson(
            #"{"bindings": [{"keys": "cmd-k", "command": "one", "when": "editor"}, {"keys": "cmd-k", "command": "two", "when": "editor"}]}"#
        )
        XCTAssertEqual(report.added, 2)
        XCTAssertEqual(report.conflicts.count, 1)
        XCTAssertEqual(report.conflicts[0].incomingCommand, CommandId("two"))
        XCTAssertEqual(report.conflicts[0].sequence, seq("cmd-k"))
        // disjoint predicates do not conflict
        var km2 = Keymap()
        let report2 = try km2.loadUserJson(
            #"{"bindings": [{"keys": "cmd-k", "command": "one", "when": "editor"}, {"keys": "cmd-k", "command": "two", "when": "!editor"}]}"#
        )
        XCTAssertTrue(report2.isClean)
    }

    // core/crates/commands/src/keymap.rs::json_negative_command_removes_default
    func testJsonNegativeCommandRemovesDefault() throws {
        var km = Keymap()
        try km.loadJson(
            #"{"bindings": [{"keys": "cmd-z", "command": "editor.undo", "when": "editor"}]}"#,
            layer: .default
        )
        let report = try km.loadUserJson(
            #"{"bindings": [{"keys": "cmd-z", "command": "-editor.undo"}]}"#
        )
        XCTAssertEqual(report.removed, 1)
        XCTAssertEqual(report.added, 0)
        XCTAssertTrue(km.isEmpty)
        var d = km.dispatcher()
        XCTAssertEqual(
            d.dispatch(stroke("cmd-z"), context: editorCtx(), at: ContinuousClock.now),
            .unbound
        )
    }

    // core/crates/commands/src/keymap.rs::json_load_is_atomic_on_error
    func testJsonLoadIsAtomicOnError() {
        var km = Keymap()
        let error = expectLoadError(
            &km,
            #"{"bindings": [{"keys": "cmd-p", "command": "finder.show"}, {"keys": "cmd-f", "command": "editor.find"}, {"keys": "hyper-x", "command": "editor.find"}]}"#
        )
        guard case .invalidSequence(let index, _) = error else {
            XCTFail("expected InvalidSequence, got \(String(describing: error))")
            return
        }
        XCTAssertEqual(index, 2)
        XCTAssertEqual(km.bindingCount, 0, "no partial load on error")
    }

    // core/crates/commands/src/keymap.rs::json_load_rejects_bad_predicate_layer_and_command
    func testJsonLoadRejectsBadPredicateLayerAndCommand() {
        var km = Keymap()
        if let error = expectLoadError(
            &km,
            #"[{"keys": "cmd-p", "command": "x", "when": "editor &&"}]"#
        ) {
            guard case .invalidPredicate(let index, _) = error else {
                XCTFail("expected InvalidPredicate, got \(error)")
                return
            }
            XCTAssertEqual(index, 0)
        }
        if let error = expectLoadError(
            &km,
            #"[{"keys": "cmd-p", "command": "x", "layer": "system"}]"#
        ) {
            guard case .invalidLayer(let index, _) = error else {
                XCTFail("expected InvalidLayer, got \(error)")
                return
            }
            XCTAssertEqual(index, 0)
        }
        if let error = expectLoadError(
            &km,
            #"[{"keys": "cmd-p", "command": ""}]"#
        ) {
            guard case .invalidCommand(let index, _) = error else {
                XCTFail("expected InvalidCommand, got \(error)")
                return
            }
            XCTAssertEqual(index, 0)
        }
        if let error = expectLoadError(
            &km,
            #"[{"keys": "cmd-p", "command": "-"}]"#
        ) {
            guard case .invalidCommand(let index, _) = error else {
                XCTFail("expected InvalidCommand, got \(error)")
                return
            }
            XCTAssertEqual(index, 0)
        }
        if let error = expectLoadError(&km, "{not json") {
            guard case .json = error else {
                XCTFail("expected Json error, got \(error)")
                return
            }
        }
        XCTAssertTrue(km.isEmpty)
    }

    // core/crates/commands/src/keymap.rs::unregistered_commands_are_listed_sorted
    func testUnregisteredCommandsAreListedSorted() {
        var km = Keymap()
        km.bind(Binding(seq("cmd-z"), "editor.undo"))
        km.bind(Binding(seq("cmd-q"), "zzz.custom"))
        km.bind(Binding(seq("cmd-w"), "aaa.custom"))
        km.bind(Binding(seq("cmd-e"), "zzz.custom"))
        let registry = CommandRegistry.withDefaults()
        let unknown = km.unregisteredCommands(in: registry)
        XCTAssertEqual(
            unknown,
            [CommandId("aaa.custom"), CommandId("zzz.custom")]
        )
    }

    // core/crates/commands/src/keymap.rs::unbind_removes_binding
    func testUnbindRemovesBinding() {
        var km = Keymap()
        km.bind(Binding(seq("cmd-z"), "editor.undo"))
        XCTAssertTrue(km.unbind(seq("cmd-z"), CommandId("editor.undo"), layer: .default))
        XCTAssertFalse(km.unbind(seq("cmd-z"), CommandId("editor.undo"), layer: .default))
        XCTAssertTrue(km.isEmpty)
    }

    // core/crates/commands/src/keymap.rs::keystroke_canonical_display_roundtrip
    func testKeystrokeCanonicalDisplayRoundtrip() {
        XCTAssertEqual(stroke("Shift-CMD-P").description, "cmd-shift-p")
        XCTAssertEqual(stroke("control-option-x").description, "ctrl-alt-x")
        XCTAssertThrowsError(
            try Keystroke.parse("cmd-cmd-p"),
            "duplicate modifiers are rejected"
        )
    }

    // core/crates/commands/src/keymap.rs::sequence_constructors_and_accessors
    func testSequenceConstructorsAndAccessors() {
        do {
            _ = try KeySequence([])
            XCTFail("expected error")
        } catch let emptyError as SequenceParseError {
            XCTAssertEqual(
                emptyError.description,
                "invalid key sequence: sequence is empty"
            )
        } catch {
            XCTFail("unexpected error: \(error)")
        }

        let single = KeySequence.single(stroke("cmd-p"))
        XCTAssertEqual(single.len, 1)
        XCTAssertFalse(single.isEmpty)
        XCTAssertEqual(single.asSlice, [stroke("cmd-p")])
        XCTAssertEqual(single.strokes, [stroke("cmd-p")])
        XCTAssertEqual(KeySequence(stroke("cmd-p")), single)

        let chord = seq("cmd-k cmd-s")
        XCTAssertTrue(chord.isPrefix(of: chord), "equal counts as a prefix")
        XCTAssertFalse(chord.isProperPrefix(of: chord))
        XCTAssertFalse(seq("cmd-s").isPrefix(of: chord), "suffix is not a prefix")
        XCTAssertFalse(chord.isPrefix(of: seq("cmd-k")), "longer is not a prefix of shorter")
        XCTAssertFalse(chord.isProperPrefix(of: seq("cmd-k")))
    }

    // core/crates/commands/src/keymap.rs::context_insert_remove_and_collection
    func testContextInsertRemoveAndCollection() {
        var ctx = Context()
        XCTAssertTrue(ctx.isEmpty)
        XCTAssertTrue(ctx.insert("editor"))
        XCTAssertFalse(ctx.insert("editor"), "second insert reports already active")
        XCTAssertEqual(ctx.len, 1)
        XCTAssertTrue(ctx.contains("editor"))
        XCTAssertFalse(ctx.contains("finder"))
        XCTAssertTrue(ctx.remove("editor"))
        XCTAssertFalse(ctx.remove("editor"), "second remove reports not active")
        XCTAssertTrue(ctx.isEmpty)

        let deduped = Context.fromNames(["editor", "editor", "vim-normal"])
        XCTAssertEqual(deduped.len, 2)
        let collected: Context = ["editor", "finder"]
        XCTAssertEqual(collected.len, 2)
        XCTAssertTrue(collected.contains("finder"))
        XCTAssertEqual(collected.names.count, 2)
    }

    // core/crates/commands/src/keymap.rs::predicate_always_never_specificity_and_overlap_edges
    func testPredicateAlwaysNeverSpecificityAndOverlapEdges() {
        XCTAssertTrue(Predicate.always.isAlways)
        XCTAssertFalse(Predicate.never.isAlways)
        XCTAssertFalse(Predicate.context("editor").isAlways)
        let ctx = Context.with("editor")
        XCTAssertTrue(Predicate.always.evaluate(ctx))
        XCTAssertFalse(Predicate.never.evaluate(ctx))
        XCTAssertFalse(Predicate.never.evaluate(Context()))

        XCTAssertEqual(Predicate.always.specificity, 0)
        XCTAssertEqual(Predicate.never.specificity, 0)
        XCTAssertEqual(
            Predicate.not(.context("editor")).specificity,
            1,
            "negation passes specificity through"
        )

        let editor = Predicate.context("editor")
        let finder = Predicate.context("finder")
        XCTAssertFalse(Predicate.never.overlaps(editor))
        XCTAssertFalse(editor.overlaps(.never))
        XCTAssertFalse(Predicate.always.overlaps(.never))
        XCTAssertTrue(Predicate.always.overlaps(editor))
        XCTAssertTrue(editor.overlaps(finder), "distinct names assumed satisfiable")
        let notEditor = Predicate.not(editor)
        XCTAssertFalse(notEditor.overlaps(editor))
        XCTAssertFalse(editor.overlaps(notEditor))
        XCTAssertTrue(notEditor.overlaps(finder))
    }

    // core/crates/commands/src/keymap.rs::layer_from_str_trim_case_and_errors
    func testLayerFromStrTrimCaseAndErrors() {
        XCTAssertEqual(try Layer.parse("default"), .default)
        XCTAssertEqual(try Layer.parse(" USER "), .user)
        XCTAssertLessThan(Layer.default, Layer.user)
        do {
            _ = try Layer.parse("project")
            XCTFail("expected layer parse error")
        } catch let err as LayerParseError {
            XCTAssertTrue(
                err.description.contains("(expected \"default\" or \"user\")"),
                err.description
            )
        } catch {
            XCTFail("unexpected error: \(error)")
        }
    }

    // core/crates/commands/src/keymap.rs::binding_getters_and_when_error
    func testBindingGettersAndWhenError() throws {
        let binding = Binding(seq("cmd-z"), "editor.undo")
        XCTAssertEqual(binding.sequence, seq("cmd-z"))
        XCTAssertEqual(binding.command.asString, "editor.undo")
        XCTAssertEqual(binding.predicate, .always)
        XCTAssertEqual(binding.layer, .default)
        XCTAssertEqual(binding.order, 0, "fresh bindings have order 0")

        let refined = binding
            .withPredicate(.context("editor"))
            .inLayer(.user)
        XCTAssertEqual(refined.predicate, .context("editor"))
        XCTAssertEqual(refined.layer, .user)

        XCTAssertThrowsError(
            try Binding(seq("cmd-z"), "editor.undo").when("editor &&")
        )
        let guarded = try Binding(seq("cmd-z"), "editor.undo").when("editor")
        XCTAssertEqual(guarded.predicate.description, "editor")
    }

    // core/crates/commands/src/keymap.rs::load_report_is_clean_reflects_conflicts
    func testLoadReportIsCleanReflectsConflicts() {
        XCTAssertTrue(LoadReport().isClean)
        let dirty = LoadReport(
            added: 1,
            removed: 0,
            conflicts: [
                Conflict(
                    sequence: seq("cmd-z"),
                    existingCommand: CommandId("editor.undo"),
                    incomingCommand: CommandId("editor.redo"),
                    existingLayer: .default,
                    incomingLayer: .default
                )
            ]
        )
        XCTAssertFalse(dirty.isClean)
    }

    // core/crates/commands/src/keymap.rs::keymap_clear_resets_counts_and_bindings
    func testKeymapClearResetsCountsAndBindings() {
        var km = Keymap()
        XCTAssertTrue(km.isEmpty)
        km.bind(Binding(seq("cmd-z"), "editor.undo"))
        km.bind(Binding(seq("cmd-k cmd-s"), "workbench.showSettings"))
        XCTAssertEqual(km.bindingCount, 2)
        XCTAssertEqual(km.sequenceCount, 2)
        XCTAssertFalse(km.isEmpty)
        km.clear()
        XCTAssertTrue(km.isEmpty)
        XCTAssertEqual(km.bindingCount, 0)
        XCTAssertEqual(km.sequenceCount, 0)
        XCTAssertTrue(km.lookup(seq("cmd-z")).isEmpty)
        XCTAssertTrue(km.bindings().isEmpty)
    }

    // ---- property tests ----

    // core/crates/commands/src/keymap.rs::keystroke_display_parse_roundtrip
    func testKeystrokeDisplayParseRoundtrip() {
        let keys = ["a", "b", "k", "s", "p", "f5", "enter", "escape", "space", "["]
        var rng = SplitMix64(seed: 0x1001)
        for run in 0..<256 {
            let k = Keystroke(
                modifiers: Modifiers(
                    cmd: rng.bool(),
                    ctrl: rng.bool(),
                    alt: rng.bool(),
                    shift: rng.bool()
                ),
                key: keys[rng.nextInt(upperBound: keys.count)]
            )
            let parsed = try! Keystroke.parse(k.description)
            XCTAssertEqual(parsed, k, "run \(run)")
        }
    }

    // core/crates/commands/src/keymap.rs::sequence_parse_never_panics_and_roundtrips
    func testSequenceParseNeverPanicsAndRoundtrips() {
        let chars = printableAscii + ["é", "→", "\t"]
        var rng = SplitMix64(seed: 0x1002)
        for run in 0..<256 {
            let s = randomString(&rng, from: chars, maxLen: 128)
            if let sequence = try? KeySequence.parse(s) {
                let reparsed = try! KeySequence.parse(sequence.description)
                XCTAssertEqual(reparsed, sequence, "run \(run): \(s.debugDescription)")
                XCTAssertFalse(sequence.isEmpty)
                XCTAssertLessThanOrEqual(sequence.len, MAX_SEQUENCE_LEN)
            }
        }
    }

    // core/crates/commands/src/keymap.rs::predicate_parse_never_panics_and_roundtrips
    func testPredicateParseNeverPanicsAndRoundtrips() {
        let chars = printableAscii + ["é", "→"]
        var rng = SplitMix64(seed: 0x1003)
        let ctx = Context.fromNames(["editor", "a", "b"])
        for run in 0..<256 {
            let s = randomString(&rng, from: chars, maxLen: 64)
            if let p = try? Predicate.parse(s) {
                let reparsed = try! Predicate.parse(p.description)
                XCTAssertEqual(reparsed, p, "run \(run): \(s.debugDescription)")
                XCTAssertEqual(p.evaluate(ctx), p.evaluate(ctx))
            }
        }
    }

    // core/crates/commands/src/keymap.rs::json_load_never_panics
    func testJsonLoadNeverPanics() {
        var chars = Array("{}[]\":,.-_ abcdefghijklmnopqrstuvwxyz0123456789!&|()\\/")
        chars.append("\n")
        chars.append("\t")
        var rng = SplitMix64(seed: 0x1004)
        for run in 0..<256 {
            let s = randomString(&rng, from: chars, maxLen: 128)
            var km = Keymap()
            do {
                let report = try km.loadUserJson(s)
                XCTAssertEqual(
                    km.bindingCount + report.removed,
                    report.added,
                    "run \(run): \(s.debugDescription)"
                )
            } catch {
                XCTAssertEqual(km.bindingCount, 0, "failed loads are atomic")
            }
        }
    }

    // core/crates/commands/src/keymap.rs::dispatcher_pending_is_always_a_prefix
    func testDispatcherPendingIsAlwaysAPrefix() {
        let keys = ["a", "b", "k", "s", "p", "f5", "enter", "escape", "space", "["]
        var rng = SplitMix64(seed: 0x1005)
        let bindings: [(String, String)] = [
            ("cmd-k cmd-s", "chord.one"),
            ("cmd-k cmd-s cmd-p", "chord.two"),
            ("cmd-shift-p", "palette"),
        ]
        for run in 0..<256 {
            var km = Keymap()
            for (sequence, command) in bindings {
                km.bind(Binding(seq(sequence), command))
            }
            let sequences = km.bindings().map { $0.sequence }
            let ctx = Context()
            var d = km.dispatcher()
            let t0 = ContinuousClock.now
            let count = rng.nextInt(upperBound: 40)
            for i in 0..<count {
                let stroke = Keystroke(
                    modifiers: Modifiers(
                        cmd: rng.bool(),
                        ctrl: rng.bool(),
                        alt: rng.bool(),
                        shift: rng.bool()
                    ),
                    key: keys[rng.nextInt(upperBound: keys.count)]
                )
                _ = d.dispatch(stroke, context: ctx, at: t0.advanced(by: .milliseconds(i)))
                if !d.pending.isEmpty {
                    let pending = try! KeySequence(d.pending)
                    XCTAssertTrue(
                        sequences.contains(where: { pending.isProperPrefix(of: $0) }),
                        "run \(run): pending \(pending) is not a prefix of any binding"
                    )
                }
            }
        }
    }
}
