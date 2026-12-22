import XCTest
import Foundation
import KestrelTheme

private func captureThemeError(_ body: () throws -> Theme) -> ThemeError? {
    do {
        _ = try body()
        XCTFail("expected error")
        return nil
    } catch let error as ThemeError {
        return error
    } catch {
        XCTFail("unexpected error type: \(error)")
        return nil
    }
}

private func captureValidationError(_ body: () throws -> Void) -> ThemeError? {
    do {
        try body()
        XCTFail("expected error")
        return nil
    } catch let error as ThemeError {
        return error
    } catch {
        XCTFail("unexpected error type: \(error)")
        return nil
    }
}

final class ModelTests: XCTestCase {
    // core/crates/theme/src/model.rs::partial_json_falls_back_to_dark_defaults
    func testPartialJsonFallsBackToDarkDefaults() throws {
        let empty = try Theme.fromJsonString("{}")
        XCTAssertEqual(empty.name, "Untitled Theme")
        XCTAssertEqual(empty.appearance, Appearance.dark)
        XCTAssertEqual(empty.ui.background, hex("#282a36"))
        XCTAssertTrue(empty.rules.isEmpty)
        XCTAssertEqual(empty.styleFor("keyword").foreground, hex("#f8f8f2"))

        let partial = try Theme.fromJsonString(
            ##"{ "name": "X", "ui": { "background": "#000000" } }"##
        )
        XCTAssertEqual(partial.ui.background, hex("#000000"))
        XCTAssertEqual(
            partial.ui.foreground,
            hex("#f8f8f2"),
            "sibling fields default"
        )
    }

    // core/crates/theme/src/model.rs::loader_rejects_bad_inputs_without_panicking
    func testLoaderRejectsBadInputsWithoutPanicking() {
        let badInputs = [
            "",
            "not json",
            "{",
            "[]",
            "42",
            ##"{ "ui": { "background": "red" } }"##,
            ##"{ "ui": { "background": "#12345" } }"##,
            ##"{ "ui": { "background": 42 } }"##,
            ##"{ "scopes": [{ "foreground": "#ff0000" }] }"##, // missing scope
            ##"{ "scopes": [{ "scope": "" }] }"##,
            ##"{ "scopes": [{ "scope": "  " }] }"##,
            ##"{ "scopes": [{ "scope": "keyword,,storage" }] }"##,
            ##"{ "name": "" }"##,
            ##"{ "name": "   " }"##,
            ##"{ "formatVersion": 2 }"##,
            ##"{ "formatVersion": 0 }"##,
            ##"{ "appearance": "sepia" }"##,
        ]
        for bad in badInputs {
            XCTAssertThrowsError(try Theme.fromJsonString(bad), "\(bad.debugDescription)")
        }
        XCTAssertEqual(
            captureThemeError { try Theme.fromJsonString(##"{ "formatVersion": 99 }"##) },
            ThemeError.unsupportedVersion(99)
        )
        XCTAssertEqual(
            captureThemeError { try Theme.fromJsonBytes([0xff, 0xfe, 0x00, 0x7b]) },
            ThemeError.notAnObject
        )
        let error = captureThemeError { try Theme.fromJsonBytes([0x7b, 0xff, 0x7d]) }
        if case .json = error {
            // expected
        } else {
            XCTFail("expected JSON error, got \(String(describing: error))")
        }
    }

    // core/crates/theme/src/model.rs::loader_enforces_size_and_count_limits
    func testLoaderEnforcesSizeAndCountLimits() {
        let huge = "{ \"name\": \"\(String(repeating: "a", count: 200))\" }"
        let hugeError = captureThemeError { try Theme.fromJsonString(huge) }
        if case .nameTooLong = hugeError {
            // expected
        } else {
            XCTFail("expected NameTooLong, got \(String(describing: hugeError))")
        }

        let oversized = String(repeating: " ", count: MAX_THEME_BYTES + 1)
        let oversizedStr = captureThemeError { try Theme.fromJsonString(oversized) }
        if case .tooLarge = oversizedStr {
            // expected
        } else {
            XCTFail("expected TooLarge, got \(String(describing: oversizedStr))")
        }
        let oversizedBytes = captureThemeError { try Theme.fromJsonBytes(Array(oversized.utf8)) }
        if case .tooLarge = oversizedBytes {
            // expected
        } else {
            XCTFail("expected TooLarge, got \(String(describing: oversizedBytes))")
        }

        var longScope = ##"{ "name": "X", "scopes": [{ "scope": ""##
        longScope += String(repeating: "a", count: MAX_SCOPE_LEN + 1)
        longScope += ##"" }] }"##
        let longScopeError = captureThemeError { try Theme.fromJsonString(longScope) }
        if case .scopeTooLong = longScopeError {
            // expected
        } else {
            XCTFail("expected ScopeTooLong, got \(String(describing: longScopeError))")
        }

        let manyRules = "{\"name\": \"X\", \"scopes\": [\(Array(repeating: ##"{ "scope": "keyword" }"##, count: MAX_RULES + 1).joined(separator: ","))]}"
        let manyRulesError = captureThemeError { try Theme.fromJsonString(manyRules) }
        if case .tooManyRules = manyRulesError {
            // expected
        } else {
            XCTFail("expected TooManyRules, got \(String(describing: manyRulesError))")
        }
    }

    // core/crates/theme/src/model.rs::comma_scopes_expand_and_normalize_case
    func testCommaScopesExpandAndNormalizeCase() throws {
        let theme = try Theme.fromJsonString(
            ##"{ "name": "X", "scopes": [ { "scope": " Keyword , STORAGE.type ", "foreground": "#ff79c6" } ]}"##
        )
        XCTAssertEqual(theme.rules.count, 2)
        XCTAssertEqual(theme.rules[0].scope, "keyword")
        XCTAssertEqual(theme.rules[1].scope, "storage.type")
        XCTAssertEqual(theme.foregroundFor("KEYWORD.CONTROL"), hex("#ff79c6"))
    }

    // core/crates/theme/src/model.rs::specificity_beats_order_and_later_rule_wins_ties
    func testSpecificityBeatsOrderAndLaterRuleWinsTies() throws {
        let theme = try Theme.fromJsonString(
            ##"{ "name": "X", "scopes": [ { "scope": "constant.numeric", "foreground": "#bd93f9" }, { "scope": "constant", "foreground": "#ffb86c" }, { "scope": "constant", "foreground": "#ff5555" } ]}"##
        )
        // Most specific wins even though the generic rules come later.
        XCTAssertEqual(theme.foregroundFor("constant.numeric"), hex("#bd93f9"))
        XCTAssertEqual(theme.foregroundFor("constant.numeric.float"), hex("#bd93f9"))
        // Equal specificity: later rule wins.
        XCTAssertEqual(theme.foregroundFor("constant.language"), hex("#ff5555"))
    }

    // core/crates/theme/src/model.rs::prefix_matching_respects_dot_boundaries
    func testPrefixMatchingRespectsDotBoundaries() throws {
        let theme = try Theme.fromJsonString(
            ##"{ "name": "X", "scopes": [ { "scope": "key", "foreground": "#111111" }, { "scope": "keyword", "foreground": "#222222" } ]}"##
        )
        XCTAssertEqual(theme.foregroundFor("keyword"), hex("#222222"))
        XCTAssertEqual(theme.foregroundFor("keyword.control"), hex("#222222"))
        XCTAssertEqual(theme.foregroundFor("key"), hex("#111111"))
        XCTAssertEqual(theme.foregroundFor("keyboard"), theme.ui.foreground)
    }

    // core/crates/theme/src/model.rs::style_fields_cascade_independently
    func testStyleFieldsCascadeIndependently() throws {
        let theme = try Theme.fromJsonString(
            ##"{ "name": "X", "scopes": [ { "scope": "keyword", "foreground": "#ff79c6", "bold": true }, { "scope": "keyword.control", "italic": true } ]}"##
        )
        let control = theme.styleFor("keyword.control.rust")
        XCTAssertEqual(control.foreground, hex("#ff79c6"), "color from generic rule")
        XCTAssertTrue(control.bold, "bold from generic rule")
        XCTAssertTrue(control.italic, "italic from specific rule")
        XCTAssertFalse(control.underline)

        let plainKeyword = theme.styleFor("keyword.operator")
        XCTAssertTrue(plainKeyword.bold)
        XCTAssertFalse(plainKeyword.italic, "specific rule must not leak sideways")
    }

    // core/crates/theme/src/model.rs::wildcard_matches_everything_at_lowest_specificity
    func testWildcardMatchesEverythingAtLowestSpecificity() throws {
        let theme = try Theme.fromJsonString(
            ##"{ "name": "X", "scopes": [ { "scope": "*", "foreground": "#101010", "underline": true }, { "scope": "string", "foreground": "#f1fa8c" } ]}"##
        )
        let other = theme.styleFor("comment")
        XCTAssertEqual(other.foreground, hex("#101010"))
        XCTAssertTrue(other.underline)
        let string = theme.styleFor("string.quoted")
        XCTAssertEqual(string.foreground, hex("#f1fa8c"), "specific beats wildcard")
        XCTAssertTrue(string.underline, "unspecified fields still cascade from *")
    }

    // core/crates/theme/src/model.rs::unknown_and_empty_scopes_get_the_plain_default
    func testUnknownAndEmptyScopesGetThePlainDefault() {
        let theme = Theme.kestrelNight()
        for scope in ["", "  ", "totally.unknown.scope", ".", "..x"] {
            let style = theme.styleFor(scope)
            XCTAssertEqual(style.foreground, theme.ui.foreground, "\(scope.debugDescription)")
            XCTAssertFalse(style.bold || style.italic || style.underline, "\(scope.debugDescription)")
        }
    }

    // core/crates/theme/src/model.rs::hand_built_themes_resolve_without_loader_normalization
    func testHandBuiltThemesResolveWithoutLoaderNormalization() {
        let theme = Theme(rules: [ScopeRule.colored("Keyword, Storage", hex("#ff79c6"))])
        XCTAssertEqual(theme.foregroundFor("storage.type"), hex("#ff79c6"))
        XCTAssertEqual(theme.foregroundFor("KEYWORD"), hex("#ff79c6"))
    }

    // core/crates/theme/src/model.rs::json_round_trip_preserves_the_theme
    func testJsonRoundTripPreservesTheTheme() throws {
        for theme in [Theme.kestrelNight(), Theme.kestrelNightHighContrast(), Theme.kestrelDay()] {
            let json = theme.toJsonString()
            let reparsed = try Theme.fromJsonString(json)
            XCTAssertEqual(reparsed, theme, "round trip changed \(theme.name)")
        }
    }

    // core/crates/theme/src/model.rs::contrast_audit_flags_bad_pairs_with_details
    func testContrastAuditFlagsBadPairsWithDetails() throws {
        let theme = try Theme.fromJsonString(
            ##"{ "name": "Low", "ui": { "background": "#282a36", "foreground": "#3a3f52", "lineNumberForeground": "#f8f8f2", "lineNumberActiveForeground": "#f8f8f2", "caret": "#f8f8f2", "currentLineBackground": "#282a36", "gutterBackground": "#282a36", "selectionBackground": "#44475a" }, "scopes": [{ "scope": "comment", "foreground": "#3a3f52" }] }"##
        )
        let violations = theme.contrastViolations(minRatio: MIN_CONTRAST_AA)
        XCTAssertFalse(theme.meetsWcagAA())
        XCTAssertTrue(violations.contains { $0.scope == "ui.foreground" }, "\(violations)")
        XCTAssertTrue(violations.contains { $0.scope == "comment" }, "\(violations)")
        for violation in violations {
            XCTAssertLessThan(violation.ratio, violation.required, "\(violation)")
            XCTAssertTrue(violation.description.contains(violation.scope), "\(violation)")
        }
    }

    // core/crates/theme/src/model.rs::appearance_spellings_are_stable
    func testAppearanceSpellingsAreStable() throws {
        XCTAssertEqual(Appearance.dark.asString, "dark")
        XCTAssertEqual(Appearance.light.asString, "light")
        XCTAssertTrue(Appearance.dark.isDark)
        XCTAssertFalse(Appearance.light.isDark)
        let light = try JSONDecoder().decode(Appearance.self, from: Data("\"light\"".utf8))
        XCTAssertEqual(light, Appearance.light)
    }

    // core/crates/theme/src/model.rs::errors_have_useful_messages_and_sources
    func testErrorsHaveUsefulMessages() {
        let err = captureThemeError { try Theme.fromJsonString("{") }
        XCTAssertTrue(err?.description.contains("invalid theme JSON") ?? false, "\(String(describing: err))")
        if case .json = err {
            // expected: JSON errors carry the parse failure
        } else {
            XCTFail("expected JSON error, got \(String(describing: err))")
        }

        let err7 = captureThemeError { try Theme.fromJsonString(##"{ "formatVersion": 7 }"##) }
        XCTAssertTrue(err7?.description.contains("7") ?? false, "\(String(describing: err7))")
        if case .json = err7 {
            XCTFail("non-JSON variant should not carry a parse source")
        }

        let tooLarge = ThemeError.tooLarge(size: 5, max: 4)
        XCTAssertTrue(tooLarge.description.contains("5"), "\(tooLarge)")
    }

    // core/crates/theme/src/model.rs::error_display_covers_every_variant
    func testErrorDisplayCoversEveryVariant() {
        let cases: [(ThemeError, String)] = [
            (.notAnObject, "must be an object"),
            (.unsupportedVersion(9), "unsupported theme formatVersion 9"),
            (.emptyName, "theme name is empty"),
            (.nameTooLong(len: 5, max: 4), "5 chars, exceeding the 4-char limit"),
            (.tooManyRules(count: 9, max: 4), "9 scope rules exceeds the limit of 4"),
            (.emptyScope(index: 2), "scope rule 2 has an empty scope"),
            (.scopeTooLong(index: 1, len: 300, max: MAX_SCOPE_LEN), "scope rule 1 selector is 300 bytes"),
        ]
        for (err, needle) in cases {
            let text = err.description
            XCTAssertTrue(text.contains(needle), text)
            if case .json = err {
                XCTFail("non-JSON variants carry no source: \(text)")
            }
        }
    }

    // core/crates/theme/src/model.rs::defaults_for_theme_ui_and_styles
    func testDefaultsForThemeUiAndStyles() {
        let theme = Theme()
        XCTAssertEqual(theme.name, "Untitled Theme")
        XCTAssertEqual(theme.formatVersion, SUPPORTED_FORMAT_VERSION)
        XCTAssertEqual(theme.appearance, Appearance.dark)
        XCTAssertFalse(theme.highContrast)
        XCTAssertTrue(theme.rules.isEmpty)
        XCTAssertNoThrow(try theme.validate())

        let ui = UiColors()
        XCTAssertEqual(ui.caret, hex("#f8f8f2"))
        XCTAssertEqual(ui.selectionForeground, hex("#f8f8f2"))
        XCTAssertEqual(ui.selectionBackground, hex("#44475a"))
        XCTAssertEqual(ui.diffAdded, hex("#50fa7b"))
        XCTAssertEqual(ui.diffModified, hex("#ffb86c"))
        XCTAssertEqual(ui.diffDeleted, hex("#ff5555"))
        XCTAssertEqual(ui.gutterBackground, ui.background)

        let plain = ResolvedStyle.plain(hex("#112233"))
        XCTAssertEqual(plain.foreground, hex("#112233"))
        XCTAssertFalse(plain.bold || plain.italic || plain.underline)

        let rule = ScopeRule.colored("keyword", hex("#ff79c6"))
        XCTAssertEqual(rule.scope, "keyword")
        XCTAssertEqual(rule.foreground, hex("#ff79c6"))
        XCTAssertNil(rule.bold)
        XCTAssertNil(rule.italic)
        XCTAssertNil(rule.underline)
    }

    // core/crates/theme/src/model.rs::validate_rejects_hand_built_limit_violations
    func testValidateRejectsHandBuiltLimitViolations() {
        let whitespace = Theme(name: "   ")
        XCTAssertEqual(captureValidationError { try whitespace.validate() }, ThemeError.emptyName)

        // Name length counts chars, not bytes: 129 accented chars fail.
        let longName = Theme(name: String(repeating: "é", count: MAX_NAME_LEN + 1))
        let longNameError = captureValidationError { try longName.validate() }
        if case .nameTooLong(let len, let max)? = longNameError {
            XCTAssertEqual(len, MAX_NAME_LEN + 1)
            XCTAssertEqual(max, MAX_NAME_LEN)
        } else {
            XCTFail("expected NameTooLong, got \(String(describing: longNameError))")
        }
        let atLimit = Theme(name: String(repeating: "é", count: MAX_NAME_LEN))
        XCTAssertNoThrow(try atLimit.validate())

        let manyRules = Theme(rules: Array(repeating: ScopeRule.colored("keyword", hex("#ff79c6")), count: MAX_RULES + 1))
        let manyRulesError = captureValidationError { try manyRules.validate() }
        if case .tooManyRules(let count, let max)? = manyRulesError {
            XCTAssertEqual(count, MAX_RULES + 1)
            XCTAssertEqual(max, MAX_RULES)
        } else {
            XCTFail("expected TooManyRules, got \(String(describing: manyRulesError))")
        }

        // Comma-separated parts are validated even without the loader.
        let emptyPart = Theme(rules: [ScopeRule.colored("keyword,,storage", hex("#ff79c6"))])
        XCTAssertEqual(
            captureValidationError { try emptyPart.validate() },
            ThemeError.emptyScope(index: 0)
        )

        // Scope length counts bytes: 129 two-byte chars exceed 256 bytes.
        let longScope = Theme(rules: [ScopeRule.colored(String(repeating: "é", count: MAX_SCOPE_LEN / 2 + 1), hex("#ff79c6"))])
        let longScopeError = captureValidationError { try longScope.validate() }
        if case .scopeTooLong(let index, let len, _)? = longScopeError {
            XCTAssertEqual(index, 0)
            XCTAssertEqual(len, (MAX_SCOPE_LEN / 2 + 1) * 2)
        } else {
            XCTFail("expected ScopeTooLong, got \(String(describing: longScopeError))")
        }
    }

    // core/crates/theme/src/model.rs::from_json_bytes_accepts_valid_document
    func testFromJsonBytesAcceptsValidDocument() throws {
        let theme = try Theme.fromJsonBytes(Array("{\"name\": \"Bytes\"}".utf8))
        XCTAssertEqual(theme.name, "Bytes")
        let text = theme.toJsonString()
        XCTAssertTrue(text.contains("\"formatVersion\": 1"), "\(text)")
        XCTAssertTrue(text.contains("\"name\": \"Bytes\""), "\(text)")
    }

    // core/crates/theme/src/model.rs::meets_contrast_at_custom_thresholds
    func testMeetsContrastAtCustomThresholds() {
        let night = Theme.kestrelNight()
        // Kestrel Night is not AA throughout (dim comments)...
        XCTAssertFalse(night.meetsWcagAA())
        // ...but at a 1:1 floor nothing can fail, caret included here
        // because its 3:1 non-text ratio also clears the night palette.
        XCTAssertTrue(night.meetsContrast(1.0), "\(night.contrastViolations(minRatio: 1.0))")
        // At AAA the plain night theme fails more pairs than at AA.
        let aaa = night.contrastViolations(minRatio: MIN_CONTRAST_AAA)
        let aa = night.contrastViolations(minRatio: MIN_CONTRAST_AA)
        XCTAssertGreaterThan(aaa.count, aa.count, "aaa=\(aaa.count) aa=\(aa.count)")
        XCTAssertTrue(aaa.allSatisfy { $0.required == MIN_CONTRAST_AAA || $0.scope == "ui.caret" })
    }

    // core/crates/theme/src/model.rs::foreground_for_matches_style_for
    func testForegroundForMatchesStyleFor() {
        let night = Theme.kestrelNight()
        for scope in ["keyword.control", "string.quoted", "nope.scope", ""] {
            XCTAssertEqual(night.foregroundFor(scope), night.styleFor(scope).foreground, scope)
        }
    }

    // core/crates/theme/src/model.rs::validate_boundaries_are_exact_for_hand_built_themes
    func testValidateBoundariesAreExactForHandBuiltThemes() {
        // Name length is counted in chars, not bytes.
        let atLimit = Theme(name: String(repeating: "a", count: MAX_NAME_LEN))
        XCTAssertNoThrow(try atLimit.validate())
        let over = Theme(name: String(repeating: "é", count: MAX_NAME_LEN + 1))
        XCTAssertEqual(
            captureValidationError { try over.validate() },
            ThemeError.nameTooLong(len: 129, max: MAX_NAME_LEN)
        )

        // Scope selector length is in bytes; exactly at the limit passes.
        let okScope = Theme(rules: [ScopeRule.colored(String(repeating: "a", count: MAX_SCOPE_LEN), hex("#000000"))])
        XCTAssertNoThrow(try okScope.validate())
        let longScope = Theme(rules: [ScopeRule.colored(String(repeating: "a", count: MAX_SCOPE_LEN + 1), hex("#000000"))])
        let longScopeError = captureValidationError { try longScope.validate() }
        if case .scopeTooLong(let index, _, _)? = longScopeError {
            XCTAssertEqual(index, 0)
        } else {
            XCTFail("expected ScopeTooLong, got \(String(describing: longScopeError))")
        }

        // Rule count: exactly MAX_RULES passes, one more fails.
        let atMaxRules = Theme(rules: Array(repeating: ScopeRule.colored("keyword", hex("#000000")), count: MAX_RULES))
        XCTAssertNoThrow(try atMaxRules.validate())
        let overMaxRules = Theme(rules: Array(repeating: ScopeRule.colored("keyword", hex("#000000")), count: MAX_RULES + 1))
        let overMaxRulesError = captureValidationError { try overMaxRules.validate() }
        if case .tooManyRules(let count, let max)? = overMaxRulesError {
            XCTAssertEqual(count, MAX_RULES + 1)
            XCTAssertEqual(max, MAX_RULES)
        } else {
            XCTFail("expected TooManyRules, got \(String(describing: overMaxRulesError))")
        }

        // Hand-built themes that skip loader normalization still fail on
        // an empty comma-separated part, naming the offending rule.
        let emptyPart = Theme(rules: [
            ScopeRule.colored("keyword", hex("#000000")),
            ScopeRule.colored("keyword,,storage", hex("#000000")),
        ])
        XCTAssertEqual(
            captureValidationError { try emptyPart.validate() },
            ThemeError.emptyScope(index: 1)
        )

        let badVersion = Theme(formatVersion: 2)
        XCTAssertEqual(
            captureValidationError { try badVersion.validate() },
            ThemeError.unsupportedVersion(2)
        )
    }

    // core/crates/theme/src/model.rs::theme_error_displays_are_exact_and_sources_are_right
    func testThemeErrorDisplaysAreExact() {
        let cases: [(ThemeError, String)] = [
            (.notAnObject, "theme JSON root must be an object"),
            (.tooLarge(size: 5, max: 4), "theme is 5 bytes, exceeding the 4-byte limit"),
            (.unsupportedVersion(7), "unsupported theme formatVersion 7 (this build supports 1)"),
            (.emptyName, "theme name is empty"),
            (.nameTooLong(len: 129, max: 128), "theme name is 129 chars, exceeding the 128-char limit"),
            (.tooManyRules(count: 4097, max: 4096), "4097 scope rules exceeds the limit of 4096"),
            (.emptyScope(index: 3), "scope rule 3 has an empty scope"),
            (.scopeTooLong(index: 2, len: 300, max: 256), "scope rule 2 selector is 300 bytes, exceeding the 256-byte limit"),
        ]
        for (err, expected) in cases {
            XCTAssertEqual(err.description, expected, "\(err)")
            if case .json = err {
                XCTFail("non-JSON variant should not carry a parse source: \(err)")
            }
        }

        // The json variant is the only one carrying a parse failure.
        let err = captureThemeError { try Theme.fromJsonString("{") }
        XCTAssertTrue(err?.description.hasPrefix("invalid theme JSON: ") ?? false, "\(String(describing: err))")
        if case .json = err {
            // expected
        } else {
            XCTFail("expected Json variant, got \(String(describing: err))")
        }
    }

    // core/crates/theme/src/model.rs::explicit_false_style_fields_override_generic_true
    func testExplicitFalseStyleFieldsOverrideGenericTrue() throws {
        let plain = ResolvedStyle.plain(hex("#f8f8f2"))
        XCTAssertEqual(plain.foreground, hex("#f8f8f2"))
        XCTAssertFalse(plain.bold || plain.italic || plain.underline)

        let theme = try Theme.fromJsonString(
            ##"{ "name": "X", "scopes": [ { "scope": "keyword", "foreground": "#ff79c6", "bold": true, "italic": true, "underline": true }, { "scope": "keyword.control.deep", "bold": true }, { "scope": "keyword.control", "bold": false, "underline": false } ]}"##
        )

        let control = theme.styleFor("keyword.control")
        XCTAssertEqual(control.foreground, hex("#ff79c6"))
        XCTAssertFalse(control.bold, "specific explicit false beats generic true")
        XCTAssertTrue(control.italic, "unspecified field still cascades from generic")
        XCTAssertFalse(control.underline)

        // Specificity beats recency for explicit false too: the later
        // generic false must not override the earlier specific true.
        let deep = theme.styleFor("keyword.control.deep")
        XCTAssertTrue(deep.bold)
        XCTAssertFalse(deep.underline)
    }

    // core/crates/theme/src/model.rs::contrast_audit_labels_caret_threshold_and_selection_fallback
    func testContrastAuditLabelsCaretThresholdAndSelectionFallback() throws {
        // Everything is white-on-white (ratio 1) except the caret at
        // #777777 on white (~4.48: below the 4.5 AA text bar, above the
        // 3.0 non-text bar): the caret must NOT be flagged at AA.
        let theme = try Theme.fromJsonString(
            ##"{ "name": "W", "ui": { "background": "#ffffff", "foreground": "#ffffff", "caret": "#777777", "selectionBackground": "#ffffff", "selectionForeground": null, "currentLineBackground": "#ffffff", "gutterBackground": "#ffffff", "lineNumberForeground": "#ffffff", "lineNumberActiveForeground": "#ffffff" }, "scopes": [{ "scope": "comment", "foreground": "#ffffff" }] }"##
        )
        XCTAssertNil(theme.ui.selectionForeground)
        let violations = theme.contrastViolations(minRatio: MIN_CONTRAST_AA)
        let scopes = violations.map(\.scope)
        XCTAssertEqual(
            scopes,
            [
                "ui.foreground",
                "ui.foreground (current line)",
                "ui.lineNumber",
                "ui.lineNumber",
                "ui.lineNumberActive",
                "ui.selection",
                "comment",
                "comment (current line)",
            ]
        )
        // ui.selection falls back to the editor foreground when the theme
        // sets no distinct selection foreground.
        let selection = violations.first { $0.scope == "ui.selection" }!
        XCTAssertEqual(selection.foreground, theme.ui.foreground)
        XCTAssertEqual(selection.background, theme.ui.selectionBackground)
        XCTAssertEqual(selection.required, MIN_CONTRAST_AA)
        // The line-number color is audited against both backgrounds.
        let lineNumbers = violations.filter { $0.scope == "ui.lineNumber" }
        XCTAssertEqual(lineNumbers.count, 2)
        XCTAssertEqual(lineNumbers[0].background, theme.ui.gutterBackground)
        XCTAssertEqual(lineNumbers[1].background, theme.ui.background)
        // A ratio of exactly 1.0 meets a 1.0 requirement.
        XCTAssertTrue(theme.meetsContrast(1.0))
    }

    // core/crates/theme/src/model.rs::contrast_violation_display_format_is_stable
    func testContrastViolationDisplayFormatIsStable() {
        let violation = ContrastViolation(
            scope: "comment",
            foreground: hex("#111111"),
            background: hex("#222222"),
            ratio: 2.3456,
            required: 4.5
        )
        XCTAssertEqual(
            violation.description,
            "comment: #111111 on #222222 is 2.35:1 (needs 4.5:1)"
        )
    }

    // core/crates/theme/src/model.rs::serde_spellings_stay_camel_case_and_unknown_fields_are_ignored
    func testJsonSpellingsStayCamelCaseAndUnknownFieldsAreIgnored() throws {
        func encodeToText<T: Encodable>(_ value: T) throws -> String {
            String(decoding: try JSONEncoder().encode(value), as: UTF8.self)
        }
        XCTAssertEqual(try encodeToText(Appearance.dark), "\"dark\"")
        XCTAssertEqual(try encodeToText(Appearance.light), "\"light\"")

        let data = Data(Theme().toJsonString().utf8)
        let value = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(value["formatVersion"] as? Int, 1)
        XCTAssertEqual(value["highContrast"] as? Bool, false)
        XCTAssertEqual(value["appearance"] as? String, "dark")
        XCTAssertEqual((value["scopes"] as? [Any])?.count, 0)
        let ui = try XCTUnwrap(value["ui"] as? [String: Any])
        XCTAssertNotNil(ui["selectionForeground"])
        XCTAssertNotNil(ui["currentLineBackground"])
        XCTAssertNotNil(ui["lineNumberActiveForeground"])
        XCTAssertTrue(ui.keys.allSatisfy { !$0.contains("_") }, "ui keys: \(ui.keys)")

        // ScopeRule.colored serialises only scope + foreground; absent
        // style fields stay absent rather than becoming nulls.
        let rule = ScopeRule.colored("keyword", hex("#ff79c6"))
        XCTAssertNil(rule.bold)
        let ruleObject = try XCTUnwrap(
            JSONSerialization.jsonObject(with: try JSONEncoder().encode(rule)) as? [String: Any]
        )
        XCTAssertEqual(ruleObject.count, 2)
        XCTAssertEqual(ruleObject["scope"] as? String, "keyword")
        XCTAssertEqual(ruleObject["foreground"] as? String, "#ff79c6")
        let parsed = try JSONDecoder().decode(ScopeRule.self, from: Data(#"{ "scope": "keyword" }"#.utf8))
        XCTAssertEqual(parsed, ScopeRule(scope: "keyword"))

        // Unknown fields at every level degrade gracefully (documented).
        let theme = try Theme.fromJsonString(
            ##"{ "name": "X", "futureField": 123, "ui": { "futureUi": true, "background": "#000000" }, "scopes": [{ "scope": "keyword", "futureRule": 1 }] }"##
        )
        XCTAssertEqual(theme.ui.background, hex("#000000"))
        XCTAssertEqual(theme.rules.count, 1)
    }

    // core/crates/theme/src/model.rs::from_json_bytes_parses_valid_input_and_metadata_fields
    func testFromJsonBytesParsesValidInputAndMetadataFields() throws {
        let text = ##"{ "name": "Bytes", "appearance": "light", "highContrast": true }"##
        let fromBytes = try Theme.fromJsonBytes(Array(text.utf8))
        let fromStr = try Theme.fromJsonString(text)
        XCTAssertEqual(fromBytes, fromStr)
        XCTAssertEqual(fromBytes.appearance, Appearance.light)
        XCTAssertTrue(fromBytes.highContrast)
        XCTAssertEqual(fromBytes.name, "Bytes")
    }

    // core/crates/theme/src/model.rs::loader_and_resolver_never_panic_on_arbitrary_text
    func testLoaderAndResolverNeverPanicOnArbitraryText() {
        var rng = DeterministicRng(seed: 0x0D0E_1A00)
        for index in 0..<256 {
            let s = rng.string(maxLength: 128)
            if let theme = try? Theme.fromJsonString(s) {
                _ = theme.styleFor(s)
                _ = theme.contrastViolations(minRatio: 4.5)
                _ = theme.toJsonString()
            }
            _ = try? Theme.fromJsonBytes(Array(s.utf8))
            if index % 4 == 0 {
                let doc = "{\"name\": \"X\", \"scopes\": [{ \"scope\": \"\(s)\" }]}"
                if let theme = try? Theme.fromJsonString(doc) {
                    _ = theme.styleFor(s)
                    _ = theme.contrastViolations(minRatio: 4.5)
                }
            }
        }
    }

    // core/crates/theme/src/model.rs::loader_never_panics_on_arbitrary_bytes
    func testLoaderNeverPanicsOnArbitraryBytes() {
        var rng = DeterministicRng(seed: 0x0D0E_1A01)
        for index in 0..<256 {
            var bytes = rng.bytes(maxLength: 255)
            if index % 2 == 0 {
                bytes.insert(0x7b, at: 0) // exercise the JSON decoder path too
            }
            _ = try? Theme.fromJsonBytes(bytes)
        }
    }

    // core/crates/theme/src/model.rs::style_for_is_deterministic
    func testStyleForIsDeterministic() {
        var rng = DeterministicRng(seed: 0x0D0E_1A02)
        let theme = Theme.kestrelNight()
        for _ in 0..<256 {
            let scope = rng.string(maxLength: 128)
            XCTAssertEqual(theme.styleFor(scope), theme.styleFor(scope))
            // Trimming/casing the query must not change the answer.
            XCTAssertEqual(
                theme.styleFor(scope),
                theme.styleFor("  \(scope.uppercased())  ")
            )
        }
    }

    // core/crates/theme/src/model.rs::rule_less_theme_always_falls_back
    func testRuleLessThemeAlwaysFallsBack() {
        var rng = DeterministicRng(seed: 0x0D0E_1A03)
        let theme = Theme(rules: [])
        for _ in 0..<256 {
            let scope = rng.string(maxLength: 128)
            XCTAssertEqual(theme.styleFor(scope), ResolvedStyle.plain(theme.ui.foreground))
        }
    }
}
