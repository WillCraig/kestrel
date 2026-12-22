import XCTest
import Foundation
import KestrelSettings
import KestrelTestSupport

final class LayersTests: XCTestCase {
    private func stackWith(user: String, project: String) throws -> SettingsStack {
        var stack = SettingsStack()
        try stack.setUserText(user)
        try stack.setProjectText(project)
        return stack
    }

    // core/crates/settings/src/layers.rs::defaults_only
    func testDefaultsOnly() throws {
        let s = try SettingsStack().resolve()
        XCTAssertEqual(s, Settings())
    }

    // core/crates/settings/src/layers.rs::merge_order_defaults_user_project
    func testMergeOrderDefaultsUserProject() throws {
        let stack = try stackWith(
            user: "{ \"tab_width\": 2, \"font_size\": 16, \"vim_mode\": true }",
            project: "{ \"tab_width\": 8 }"
        )
        let s = try stack.resolve()
        XCTAssertEqual(s.tabWidth, 8, "project beats user")
        XCTAssertEqual(s.fontSize, 16.0, "user beats default")
        XCTAssertTrue(s.vimMode)
        XCTAssertEqual(s.theme, "Kestrel Night", "untouched default survives")
    }

    // core/crates/settings/src/layers.rs::deep_merge_of_language_objects
    func testDeepMergeOfLanguageObjects() throws {
        let stack = try stackWith(
            user: "{ \"languages\": { \"rust\": { \"tab_width\": 2 } } }",
            project: "{ \"languages\": { \"rust\": { \"formatter\": \"rustfmt\" } } }"
        )
        let eff = try stack.effectiveForLanguage("rust")
        XCTAssertEqual(eff.tabWidth, 2, "user language key survives project merge")
        XCTAssertEqual(eff.formatter, "rustfmt")
        // Other languages fall back to top level.
        XCTAssertEqual(try stack.effectiveForLanguage("swift").tabWidth, 4)
    }

    // core/crates/settings/src/layers.rs::project_language_key_wins_over_user
    func testProjectLanguageKeyWinsOverUser() throws {
        let stack = try stackWith(
            user: "{ \"languages\": { \"rust\": { \"tab_width\": 2 } } }",
            project: "{ \"languages\": { \"rust\": { \"tab_width\": 8 } } }"
        )
        XCTAssertEqual(try stack.effectiveForLanguage("rust").tabWidth, 8)
    }

    // core/crates/settings/src/layers.rs::language_names_are_case_insensitive_across_layers
    func testLanguageNamesAreCaseInsensitiveAcrossLayers() throws {
        let stack = try stackWith(
            user: "{ \"languages\": { \"Rust\": { \"tab_width\": 2 } } }",
            project: "{ \"languages\": { \"RUST\": { \"formatter\": \"rustfmt\" } } }"
        )
        let s = try stack.resolve()
        XCTAssertEqual(s.languages.count, 1)
        XCTAssertNotNil(s.languages["rust"])
        let eff = s.forLanguage("RuSt")
        XCTAssertEqual(eff.tabWidth, 2)
        XCTAssertEqual(eff.formatter, "rustfmt")
    }

    // core/crates/settings/src/layers.rs::null_clears_back_to_lower_layer
    func testNullClearsBackToLowerLayer() throws {
        let stack = try stackWith(
            user: "{ \"vim_mode\": true, \"tab_width\": 2 }",
            project: "{ \"vim_mode\": null, \"tab_width\": null }"
        )
        let s = try stack.resolve()
        XCTAssertTrue(s.vimMode, "project null clears to user true")
        XCTAssertEqual(s.tabWidth, 2)
        // …and with no lower layer, null clears to the coded default.
        var empty = SettingsStack()
        try empty.setUserText("{ \"vim_mode\": null }")
        XCTAssertFalse(try empty.resolve().vimMode)
    }

    // core/crates/settings/src/layers.rs::arrays_replace_not_concatenate
    func testArraysReplaceNotConcatenate() throws {
        let stack = try stackWith(
            user: "{ \"lsp\": { \"command\": \"clangd\", \"args\": [\"--a\", \"--b\"] } }",
            project: "{ \"lsp\": { \"args\": [\"--c\"] } }"
        )
        let eff = try stack.effectiveForLanguage("c")
        XCTAssertEqual(eff.lspArgs, ["--c"])
        XCTAssertEqual(eff.lspCommand, "clangd", "sibling key deep-merges")
    }

    // core/crates/settings/src/layers.rs::per_language_lsp_override_resolves
    func testPerLanguageLspOverrideResolves() throws {
        let stack = try stackWith(
            user: "{ \"lsp\": { \"command\": \"sourcekit-lsp\" },\n               \"languages\": { \"swift\": { \"lsp\": { \"enabled\": false } } } }",
            project: "{}"
        )
        let swift = try stack.effectiveForLanguage("swift")
        XCTAssertFalse(swift.lspEnabled)
        XCTAssertEqual(swift.lspCommand, "sourcekit-lsp")
        let rust = try stack.effectiveForLanguage("rust")
        XCTAssertTrue(rust.lspEnabled)
    }

    // core/crates/settings/src/layers.rs::unknown_top_level_key_error_is_precise
    func testUnknownTopLevelKeyErrorIsPrecise() throws {
        let src = "{\n  \"tab_widt\": 2\n}"
        var stack = SettingsStack()
        let err = expectingSettingsError { try stack.setUserText(src) }
        XCTAssertEqual(err.kind, .unknownKey)
        XCTAssertEqual(err.layer, "user")
        XCTAssertEqual(err.path, "tab_widt")
        XCTAssertEqual(err.line(), 2)
        XCTAssertEqual(err.column(), 3)
        let span = try XCTUnwrap(err.span)
        XCTAssertEqual(sliceUTF8(src, span: span), "\"tab_widt\"")
        XCTAssertTrue(err.message.contains("did you mean `tab_width`"), err.message)
        XCTAssertTrue(err.description.contains("user: tab_widt at line 2 column 3"), err.description)
        // Failed load leaves the stack untouched.
        XCTAssertNil(stack.userText)
    }

    // core/crates/settings/src/layers.rs::unknown_nested_key_error_is_precise
    func testUnknownNestedKeyErrorIsPrecise() throws {
        let src = "// prefs\n{\n  \"languages\": {\n    \"rust\": { \"tab_widt\": 4 }\n  }\n}"
        var stack = SettingsStack()
        let err = expectingSettingsError { try stack.setProjectText(src) }
        XCTAssertEqual(err.layer, "project")
        XCTAssertEqual(err.path, "languages.rust.tab_widt")
        XCTAssertEqual(err.line(), 4)
        let span = try XCTUnwrap(err.span)
        XCTAssertEqual(sliceUTF8(src, span: span), "\"tab_widt\"")
    }

    // core/crates/settings/src/layers.rs::unknown_lsp_key_error
    func testUnknownLspKeyError() throws {
        var stack = SettingsStack()
        let err = expectingSettingsError {
            try stack.setUserText("{ \"lsp\": { \"enable\": true } }")
        }
        XCTAssertEqual(err.kind, .unknownKey)
        XCTAssertEqual(err.path, "lsp.enable")
        XCTAssertTrue(err.message.contains("`enabled`"), err.message)
    }

    // core/crates/settings/src/layers.rs::type_errors_point_at_the_value
    func testTypeErrorsPointAtTheValue() throws {
        var stack = SettingsStack()
        let src = "{\n  \"tab_width\": \"four\"\n}"
        let err = expectingSettingsError { try stack.setUserText(src) }
        XCTAssertEqual(err.kind, .typeMismatch(expected: "number", found: "string"))
        XCTAssertEqual(err.path, "tab_width")
        XCTAssertEqual(err.line(), 2)
        let span = try XCTUnwrap(err.span)
        XCTAssertEqual(sliceUTF8(src, span: span), "\"four\"")
    }

    // core/crates/settings/src/layers.rs::type_errors_at_every_level
    func testTypeErrorsAtEveryLevel() throws {
        let cases: [(String, String)] = [
            ("{ \"vim_mode\": \"yes\" }", "vim_mode"),
            ("{ \"languages\": [] }", "languages"),
            ("{ \"languages\": { \"rust\": 3 } }", "languages.rust"),
            ("{ \"languages\": { \"rust\": { \"formatter\": 9 } } }", "languages.rust.formatter"),
            ("{ \"lsp\": { \"args\": \"--stdio\" } }", "lsp.args"),
            ("{ \"lsp\": { \"args\": [\"ok\", 5] } }", "lsp.args[1]"),
            ("{ \"lsp\": true }", "lsp"),
            ("[1, 2]", "$"),
            ("\"hello\"", "$"),
        ]
        for (src, path) in cases {
            var stack = SettingsStack()
            let err = expectingSettingsError { try stack.setUserText(src) }
            XCTAssertEqual(err.path, path, "src: \(src)")
            guard case .typeMismatch = err.kind else {
                XCTFail("src: \(src), err: \(err)")
                continue
            }
        }
    }

    // core/crates/settings/src/layers.rs::range_and_value_errors
    func testRangeAndValueErrors() throws {
        let cases: [(String, String)] = [
            ("{ \"tab_width\": 0 }", "between 1 and 32"),
            ("{ \"tab_width\": 33 }", "between 1 and 32"),
            ("{ \"tab_width\": -2 }", "between 1 and 32"),
            ("{ \"tab_width\": 2.5 }", "must be an integer"),
            ("{ \"font_size\": 0 }", "font_size must be between"),
            ("{ \"font_size\": 1000 }", "font_size must be between"),
            ("{ \"theme\": \"\" }", "must not be empty"),
            ("{ \"formatter\": \"\" }", "must not be empty"),
            ("{ \"languages\": { \"\": { \"tab_width\": 2 } } }", "invalid language name"),
            ("{ \"languages\": { \"rust lang\": {} } }", "invalid language name"),
        ]
        for (src, fragment) in cases {
            var stack = SettingsStack()
            let err = expectingSettingsError { try stack.setUserText(src) }
            XCTAssertEqual(err.kind, .invalidValue, "src: \(src)")
            XCTAssertTrue(err.message.contains(fragment), "src: \(src), err: \(err)")
            XCTAssertNotNil(err.span, "src: \(src)")
        }
    }

    // core/crates/settings/src/layers.rs::boundary_values_are_accepted
    func testBoundaryValuesAreAccepted() throws {
        var stack = SettingsStack()
        try stack.setUserText(
            "{ \"tab_width\": 1, \"font_size\": 4.0, \"languages\": { \"C++\": { \"tab_width\": 32 } } }"
        )
        let s = try stack.resolve()
        XCTAssertEqual(s.tabWidth, 1)
        XCTAssertEqual(s.forLanguage("c++").tabWidth, 32)
        // Integral floats are accepted for integer settings.
        var floatStack = SettingsStack()
        try floatStack.setUserText("{ \"tab_width\": 2.0 }")
        XCTAssertEqual(try floatStack.resolve().tabWidth, 2)
    }

    // core/crates/settings/src/layers.rs::shadowed_bad_values_still_error_in_their_own_layer
    func testShadowedBadValuesStillErrorInTheirOwnLayer() throws {
        // Project would fix tab_width, but the user file is still wrong and
        // must say so, pointing at the user layer.
        var stack = SettingsStack()
        let err = expectingSettingsError {
            try stack.setUserText("{ \"tab_width\": \"four\" }")
        }
        XCTAssertEqual(err.layer, "user")
        XCTAssertEqual(err.path, "tab_width")
    }

    // core/crates/settings/src/layers.rs::parse_errors_carry_layer_and_location
    func testParseErrorsCarryLayerAndLocation() throws {
        var stack = SettingsStack()
        let err = expectingSettingsError {
            try stack.setProjectText("{\n  \"tab_width\": 2,\n  \"tab_width\": 4\n}")
        }
        XCTAssertEqual(err.kind, .parse)
        XCTAssertEqual(err.layer, "project")
        XCTAssertEqual(err.line(), 3)
        XCTAssertTrue(err.message.contains("duplicate key"), err.message)

        let unterminated = expectingSettingsError {
            try stack.setUserText("{ /* unterminated")
        }
        XCTAssertEqual(unterminated.kind, .parse)
        XCTAssertEqual(unterminated.layer, "user")
    }

    // core/crates/settings/src/layers.rs::live_reload_reports_changed_keys
    func testLiveReloadReportsChangedKeys() throws {
        var stack = SettingsStack()
        try stack.setUserText("{ \"tab_width\": 2 }")
        let report = try stack.reloadUserText(
            "{ \"tab_width\": 8, \"languages\": { \"rust\": { \"tab_width\": 4 } } }"
        )
        XCTAssertEqual(report.settings.tabWidth, 8)
        XCTAssertEqual(report.changedKeys, ["languages.rust.tab_width", "tab_width"])
        // Reloading identical text changes nothing.
        let report2 = try stack.reloadUserText(
            "{ \"tab_width\": 8, \"languages\": { \"rust\": { \"tab_width\": 4 } } }"
        )
        XCTAssertTrue(report2.changedKeys.isEmpty)
    }

    // core/crates/settings/src/layers.rs::failed_reload_is_atomic
    func testFailedReloadIsAtomic() throws {
        var stack = SettingsStack()
        try stack.setUserText("{ \"tab_width\": 2 }")
        let before = try stack.resolve()
        let err = expectingSettingsError {
            try stack.reloadUserText("{ \"tab_width\": \"four\" }")
        }
        XCTAssertEqual(err.path, "tab_width")
        XCTAssertEqual(try stack.resolve(), before, "old layer survives bad reload")
        XCTAssertEqual(stack.userText, "{ \"tab_width\": 2 }")
        // And a later good reload still works.
        XCTAssertNoThrow(try stack.reloadUserText("{ \"tab_width\": 3 }"))
        XCTAssertEqual(try stack.resolve().tabWidth, 3)
    }

    // core/crates/settings/src/layers.rs::replacing_a_layer_with_empty_object_resets_to_defaults
    func testReplacingALayerWithEmptyObjectResetsToDefaults() throws {
        var stack = SettingsStack()
        try stack.setUserText("{ \"tab_width\": 2 }")
        try stack.setUserText("{}")
        XCTAssertEqual(try stack.resolve().tabWidth, 4)
    }

    // core/crates/settings/src/layers.rs::custom_defaults_form_the_bottom_layer
    func testCustomDefaultsFormTheBottomLayer() throws {
        let defaults = Settings(tabWidth: 3)
        var stack = SettingsStack(defaults: defaults)
        XCTAssertEqual(try stack.resolve().tabWidth, 3)
        try stack.setProjectText("{ \"tab_width\": null }")
        XCTAssertEqual(try stack.resolve().tabWidth, 3)
    }

    // core/crates/settings/src/layers.rs::reload_file_round_trip_and_missing_file
    func testReloadFileRoundTripAndMissingFile() throws {
        let dir = tempDirectory("kestrel-settings-test")
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("settings.jsonc")
        try "// mine\n{ \"tab_width\": 7, }".write(to: path, atomically: true, encoding: .utf8)
        var stack = SettingsStack()
        let report = try stack.reloadFile(kind: .user, path: path.path)
        XCTAssertEqual(report.settings.tabWidth, 7)
        // Missing file: Io error naming the path, layer untouched.
        let missing = dir.appendingPathComponent("nope.jsonc")
        let err = expectingSettingsError {
            try stack.reloadFile(kind: .user, path: missing.path)
        }
        XCTAssertEqual(err.kind, .io)
        XCTAssertTrue(err.message.contains("nope.jsonc"), err.message)
        XCTAssertEqual(try stack.resolve().tabWidth, 7)
    }

    // core/crates/settings/src/layers.rs::layer_kind_names_and_stack_default
    func testLayerKindNamesAndStackDefault() {
        XCTAssertEqual(LayerKind.user.name, "user")
        XCTAssertEqual(LayerKind.project.name, "project")
        let stack = SettingsStack()
        XCTAssertEqual(stack.defaults, Settings())
        XCTAssertNil(stack.userText)
        XCTAssertNil(stack.projectText)
    }

    // core/crates/settings/src/layers.rs::stack_text_getters_track_loaded_layers
    func testStackTextGettersTrackLoadedLayers() throws {
        let defaults = Settings(tabWidth: 3)
        var stack = SettingsStack(defaults: defaults)
        XCTAssertEqual(stack.defaults, defaults)
        try stack.setUserText("{ \"tab_width\": 2 }")
        try stack.setProjectText("{ \"font_size\": 18 }")
        XCTAssertEqual(stack.userText, "{ \"tab_width\": 2 }")
        XCTAssertEqual(stack.projectText, "{ \"font_size\": 18 }")
        // A failed load keeps the previously loaded text.
        XCTAssertThrowsError(try stack.setUserText("{ \"nope\": 1 }"))
        XCTAssertEqual(stack.userText, "{ \"tab_width\": 2 }")
    }

    // core/crates/settings/src/layers.rs::io_error_has_no_location_in_display
    func testIOErrorHasNoLocationInDisplay() {
        let missing = tempDirectory("kestrel-settings-missing-833")
            .appendingPathComponent("settings.jsonc")
        var stack = SettingsStack()
        let err = expectingSettingsError {
            try stack.reloadFile(kind: .project, path: missing.path)
        }
        XCTAssertEqual(err.kind, .io)
        XCTAssertNil(err.line())
        XCTAssertNil(err.column())
        let text = err.description
        XCTAssertTrue(
            text.contains("project") || text.contains("settings.jsonc"),
            text
        )
        XCTAssertTrue(text.contains("$"), text)
        XCTAssertFalse(text.contains("at line"), text)
        XCTAssertNil((err as NSError).userInfo[NSUnderlyingErrorKey])
    }

    // core/crates/settings/src/layers.rs::reload_project_text_reports_changed_keys
    func testReloadProjectTextReportsChangedKeys() throws {
        var stack = SettingsStack()
        try stack.setProjectText("{ \"tab_width\": 2 }")
        let report = try stack.reloadProjectText("{ \"tab_width\": 6 }")
        XCTAssertEqual(report.settings.tabWidth, 6)
        XCTAssertEqual(report.changedKeys, ["tab_width"])
        XCTAssertEqual(stack.projectText, "{ \"tab_width\": 6 }")
        // An identical reload reports no changed keys.
        let again = try stack.reloadProjectText("{ \"tab_width\": 6 }")
        XCTAssertTrue(again.changedKeys.isEmpty)
    }

    // core/crates/settings/src/layers.rs::parse_error_kind_and_path
    func testParseErrorKindAndPath() {
        var stack = SettingsStack()
        let err = expectingSettingsError { try stack.setProjectText("{oops") }
        XCTAssertEqual(err.kind, .parse)
        XCTAssertEqual(err.layer, "project")
        XCTAssertEqual(err.path, "$")
        XCTAssertNotNil(err.line())
        XCTAssertNotNil(err.column())
    }

    // core/crates/settings/src/layers.rs::case_folded_duplicate_languages_merge_within_one_layer
    func testCaseFoldedDuplicateLanguagesMergeWithinOneLayer() throws {
        var stack = SettingsStack()
        try stack.setUserText(
            "{ \"languages\": { \"Rust\": { \"tab_width\": 2 }, \"RUST\": { \"formatter\": \"rustfmt\" } } }"
        )
        let s = try stack.resolve()
        XCTAssertEqual(s.languages.count, 1, "Rust/RUST are one language: \(s)")
        let eff = s.forLanguage("rust")
        XCTAssertEqual(eff.tabWidth, 2)
        XCTAssertEqual(eff.formatter, "rustfmt")
    }

    // core/crates/settings/src/layers.rs::unknown_key_suggestions_cover_prefix_and_no_match
    func testUnknownKeySuggestionsCoverPrefixAndNoMatch() throws {
        var stack = SettingsStack()
        // A proper prefix suggests the full key even beyond edit distance 2.
        let err = expectingSettingsError { try stack.setUserText("{ \"tab\": 2 }") }
        XCTAssertTrue(err.message.contains("did you mean `tab_width`"), err.message)
        // A key nowhere near any allowed name gets no suggestion.
        let err2 = expectingSettingsError { try stack.setUserText("{ \"zzzzzz\": 2 }") }
        XCTAssertEqual(err2.kind, .unknownKey)
        XCTAssertFalse(err2.message.contains("did you mean"), err2.message)
        // Unknown keys under a per-language lsp override name the full path.
        let err3 = expectingSettingsError {
            try stack.setUserText("{ \"languages\": { \"rust\": { \"lsp\": { \"enable\": true } } } }")
        }
        XCTAssertEqual(err3.path, "languages.rust.lsp.enable")
    }

    // core/crates/settings/src/layers.rs::reload_reports_removed_optional_keys_and_nested_changes
    func testReloadReportsRemovedOptionalKeysAndNestedChanges() throws {
        var stack = SettingsStack()
        try stack.setUserText(
            "{ \"formatter\": \"rustfmt\", \"lsp\": { \"command\": \"clangd\", \"args\": [\"--a\"] }, \"languages\": { \"rust\": { \"lsp\": { \"enabled\": false } } } }"
        )
        let report = try stack.reloadUserText("{}")
        XCTAssertNil(report.settings.formatter)
        XCTAssertNil(report.settings.lsp)
        XCTAssertTrue(report.settings.languages.isEmpty)
        for key in [
            "formatter",
            "lsp.args",
            "lsp.command",
            "lsp.enabled",
            "languages.rust.lsp.enabled",
        ] {
            XCTAssertTrue(
                report.changedKeys.contains(key),
                "\(key) in \(report.changedKeys)"
            )
        }

        // Changing only lsp.args reports just that leaf.
        _ = try stack.reloadUserText("{ \"lsp\": { \"args\": [\"--a\"] } }")
        let argsReport = try stack.reloadUserText("{ \"lsp\": { \"args\": [\"--b\"] } }")
        XCTAssertEqual(argsReport.changedKeys, ["lsp.args"])
    }

    // core/crates/settings/src/layers.rs::null_object_member_reveals_the_layer_below
    func testNullObjectMemberRevealsTheLayerBelow() throws {
        // A null member clears only its own layer's contribution: the user
        // value below the project null reappears.
        let stack = try stackWith(
            user: "{ \"lsp\": { \"command\": \"clangd\" }, \"languages\": { \"rust\": { \"tab_width\": 2 } } }",
            project: "{ \"lsp\": null, \"languages\": null }"
        )
        let s = try stack.resolve()
        XCTAssertEqual(
            s.lsp,
            LspSettings(enabled: true, command: "clangd", args: [])
        )
        XCTAssertEqual(s.forLanguage("rust").tabWidth, 2)
        XCTAssertEqual(s.tabWidth, Settings().tabWidth)
    }

    // core/crates/settings/src/layers.rs::reload_file_invalid_content_names_the_path_and_preserves_layer
    func testReloadFileInvalidContentNamesThePathAndPreservesLayer() throws {
        let dir = tempDirectory("kestrel-settings-reload-bad")
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("bad.jsonc")
        try "{ \"tab_width\": \"four\" }".write(to: path, atomically: true, encoding: .utf8)

        var stack = SettingsStack()
        try stack.setUserText("{ \"tab_width\": 2 }")
        let err = expectingSettingsError {
            try stack.reloadFile(kind: .user, path: path.path)
        }
        XCTAssertEqual(err.kind, .typeMismatch(expected: "number", found: "string"))
        XCTAssertEqual(err.layer, path.path)
        XCTAssertEqual(err.path, "tab_width")
        XCTAssertEqual(try stack.resolve().tabWidth, 2, "old layer survives")

        // A directory cannot be read as a settings file: Io, layer intact.
        let dirErr = expectingSettingsError {
            try stack.reloadFile(kind: .project, path: dir.path)
        }
        XCTAssertEqual(dirErr.kind, .io)
        XCTAssertEqual(dirErr.layer, dir.path)
        XCTAssertNil(dirErr.line())
        XCTAssertEqual(try stack.resolve().tabWidth, 2)
        XCTAssertNil(stack.projectText)
    }

    // core/crates/settings/src/layers.rs::strict_numeric_boundaries_and_exponent_forms
    func testStrictNumericBoundariesAndExponentForms() throws {
        var stack = SettingsStack()
        try stack.setUserText("{ \"font_size\": 144.0, \"tab_width\": 2e1 }")
        let s = try stack.resolve()
        XCTAssertEqual(s.fontSize, 144.0)
        XCTAssertEqual(s.tabWidth, 20, "exponent form is integral")

        var badStack = SettingsStack()
        let err = expectingSettingsError {
            try badStack.setUserText("{ \"font_size\": 144.5 }")
        }
        XCTAssertEqual(err.kind, .invalidValue)
        XCTAssertEqual(err.path, "font_size")
        // A null inside an args array is a type error at the element path.
        let nullErr = expectingSettingsError {
            try badStack.setUserText("{ \"lsp\": { \"args\": [\"ok\", null] } }")
        }
        XCTAssertEqual(nullErr.path, "lsp.args[1]")
        XCTAssertEqual(nullErr.kind, .typeMismatch(expected: "string", found: "null"))
    }
}

// Property tests ported from core/crates/settings/src/layers.rs.
final class LayersPropertyTests: XCTestCase {
    // core/crates/settings/src/layers.rs::tab_width_precedence
    func testTabWidthPrecedence() throws {
        let harness = PropertyHarness(seed: 0x5EED, runs: 256)
        try harness.check({ rng -> (Int, Int, Int, Bool, Bool) in
            let defaultTab = Int(randomU32Range(&rng, 1...32))
            let userTab = Int(randomU32Range(&rng, 1...32))
            let projectTab = Int(randomU32Range(&rng, 1...32))
            return (defaultTab, userTab, projectTab, rng.bool(), rng.bool())
        }) { tuple in
            let (defaultTab, userTab, projectTab, hasUser, hasProject) = tuple
            let defaults = Settings(tabWidth: defaultTab)
            var stack = SettingsStack(defaults: defaults)
            if hasUser {
                try stack.setUserText("{ \"tab_width\": \(userTab) }")
            }
            if hasProject {
                try stack.setProjectText("{ \"tab_width\": \(projectTab) }")
            }
            let expected: Int
            if hasProject {
                expected = projectTab
            } else if hasUser {
                expected = userTab
            } else {
                expected = defaultTab
            }
            XCTAssertEqual(try stack.resolve().tabWidth, expected)
        }
    }

    // core/crates/settings/src/layers.rs::language_deep_merge_holds
    func testLanguageDeepMergeHolds() throws {
        let harness = PropertyHarness(seed: 0x5EED, runs: 256)
        try harness.check({ rng -> (Int, Int) in
            let userTab = Int(randomU32Range(&rng, 1...32))
            let tag = Int(rng.next() % 1000)
            return (userTab, tag)
        }) { tuple in
            let (userTab, tag) = tuple
            var stack = SettingsStack()
            try stack.setUserText(
                "{ \"languages\": { \"rust\": { \"tab_width\": \(userTab) } } }"
            )
            let formatter = "fmt-\(tag)"
            try stack.setProjectText(
                "{ \"languages\": { \"rust\": { \"formatter\": \"\(formatter)\" } } }"
            )
            let eff = try stack.effectiveForLanguage("rust")
            XCTAssertEqual(eff.tabWidth, userTab)
            XCTAssertEqual(eff.formatter, formatter)
        }
    }

    // core/crates/settings/src/layers.rs::arbitrary_layer_text_never_panics
    func testArbitraryLayerTextNeverPanics() {
        let harness = PropertyHarness(seed: 0x5EED, runs: 256)
        harness.check({ rng in randomText(&rng, maxLength: 159) }) { text in
            var stack = SettingsStack()
            _ = try? stack.setUserText(text)
            _ = try? stack.setProjectText(text)
            _ = try? stack.resolve()
            _ = try? stack.reloadUserText(text)
            _ = try? stack.resolve()
        }
    }
}
