import XCTest
import Foundation
import KestrelSettings

final class SettingsTests: XCTestCase {
    // core/crates/settings/src/lib.rs::partial_settings_use_defaults
    func testPartialSettingsUseDefaults() throws {
        let s = try Settings.parseLegacy(#"{ "vim_mode": true, "tab_width": 2 }"#)
        XCTAssertTrue(s.vimMode)
        XCTAssertEqual(s.tabWidth, 2)
        XCTAssertEqual(s.theme, Settings().theme)
    }

    // core/crates/settings/src/lib.rs::legacy_parse_accepts_jsonc_and_languages
    func testLegacyParseAcceptsJSONCAndLanguages() throws {
        let s = try Settings.parseLegacy(
            "{\n // prefs\n \"tab_width\": 2,\n \"languages\": { \"Rust\": { \"tab_width\": 8, }, },\n}"
        )
        XCTAssertEqual(s.tabWidth, 2)
        XCTAssertEqual(s.forLanguage("rust").tabWidth, 8)
        XCTAssertNotNil(s.languages["rust"])
    }

    // core/crates/settings/src/lib.rs::legacy_parse_still_rejects_garbage
    func testLegacyParseStillRejectsGarbage() {
        XCTAssertThrowsError(try Settings.parseLegacy("{oops"))
        XCTAssertThrowsError(try Settings.parseLegacy(""))
    }

    // core/crates/settings/src/lib.rs::legacy_parse_accepts_line_and_block_comments
    func testLegacyParseAcceptsLineAndBlockComments() throws {
        let s = try Settings.parseLegacy("// hi\n{\"vim_mode\": true}")
        XCTAssertTrue(s.vimMode)
        let s2 = try Settings.parseLegacy("{\"vim_mode\": /*x*/ true}")
        XCTAssertTrue(s2.vimMode)
        let s3 = try Settings.parseLegacy("/* before */ {\"tab_width\": 2} /* after */")
        XCTAssertEqual(s3.tabWidth, 2)
    }

    // core/crates/settings/src/lib.rs::legacy_parse_comments_do_not_touch_string_literals
    func testLegacyParseCommentsDoNotTouchStringLiterals() throws {
        // `//` inside a string is data, not a comment opener.
        let s = try Settings.parseLegacy(#"{"formatter": "http://x"}"#)
        XCTAssertEqual(s.formatter, "http://x")
        // An escaped quote does not end the string, so the `//` after it
        // is still string content.
        let s2 = try Settings.parseLegacy(#"{"theme": "a\"//b"}"#)
        XCTAssertEqual(s2.theme, "a\"//b")
        // A block-comment opener inside a string is data too.
        let s3 = try Settings.parseLegacy(#"{"theme": "a/*b*/c"}"#)
        XCTAssertEqual(s3.theme, "a/*b*/c")
    }

    // core/crates/settings/src/lib.rs::legacy_parse_unterminated_block_comment_errors
    func testLegacyParseUnterminatedBlockCommentErrors() {
        XCTAssertThrowsError(try Settings.parseLegacy("/* never closed {\"tab_width\": 2}"))
        XCTAssertThrowsError(try Settings.parseLegacy("{\"tab_width\": 2 /* oops }"))
    }

    // core/crates/settings/src/lib.rs::legacy_parse_sanitizes_numeric_fields
    func testLegacyParseSanitizesNumericFields() throws {
        let s = try Settings.parseLegacy(#"{"tab_width": 0}"#)
        XCTAssertEqual(s.tabWidth, MIN_TAB_WIDTH)

        let lang = try Settings.parseLegacy(#"{"languages": {"rust": {"tab_width": 0}}}"#)
        XCTAssertEqual(lang.forLanguage("rust").tabWidth, MIN_TAB_WIDTH)

        for fontSize in ["0", "-1", "-2.5"] {
            let parsed = try Settings.parseLegacy(#"{"font_size": \#(fontSize)}"#)
            XCTAssertEqual(parsed.fontSize, Settings().fontSize, "font_size \(fontSize)")
        }

        // In-range values pass through untouched.
        let inRange = try Settings.parseLegacy(#"{"tab_width": 8, "font_size": 20.0}"#)
        XCTAssertEqual(inRange.tabWidth, 8)
        XCTAssertEqual(inRange.fontSize, 20.0)
    }

    // core/crates/settings/src/lib.rs::for_language_falls_back_to_top_level
    func testForLanguageFallsBackToTopLevel() {
        let s = Settings(
            tabWidth: 3,
            formatter: "prettier",
            lsp: LspSettings(
                enabled: true,
                command: "typescript-language-server",
                args: ["--stdio"]
            )
        )
        let eff = s.forLanguage("TypeScript")
        XCTAssertEqual(eff.language, "typescript")
        XCTAssertEqual(eff.tabWidth, 3)
        XCTAssertEqual(eff.formatter, "prettier")
        XCTAssertTrue(eff.lspEnabled)
        XCTAssertEqual(eff.lspCommand, "typescript-language-server")
        XCTAssertEqual(eff.lspArgs, ["--stdio"])
    }

    // core/crates/settings/src/lib.rs::for_language_applies_partial_lsp_override
    func testForLanguageAppliesPartialLspOverride() {
        var s = Settings(
            lsp: LspSettings(
                enabled: true,
                command: "sourcekit-lsp",
                args: ["--mode"]
            )
        )
        s.languages["swift"] = LanguageOverride(
            tabWidth: 4,
            formatter: "swift-format",
            lsp: LspOverride(enabled: false, command: nil, args: [])
        )
        let eff = s.forLanguage("swift")
        XCTAssertEqual(eff.tabWidth, 4)
        XCTAssertEqual(eff.formatter, "swift-format")
        XCTAssertFalse(eff.lspEnabled)
        // Command inherited, args replaced wholesale.
        XCTAssertEqual(eff.lspCommand, "sourcekit-lsp")
        XCTAssertTrue(eff.lspArgs.isEmpty)
    }

    // core/crates/settings/src/lib.rs::serde_round_trip_preserves_languages
    func testSerdeRoundTripPreservesLanguages() throws {
        var s = Settings()
        s.languages["rust"] = LanguageOverride(
            tabWidth: 4,
            formatter: "rustfmt",
            lsp: nil
        )
        let text = s.jsonString()
        let back = try Settings.fromJSONC(text)
        XCTAssertEqual(back, s)
    }

    // core/crates/settings/src/lib.rs::schema_describes_the_whole_file
    func testSchemaDescribesTheWholeFile() throws {
        let schema = Settings.jsonSchema()
        XCTAssertEqual(schema["type"], .string("object"))
        XCTAssertEqual(schema["additionalProperties"], .bool(false))
        let props = schema["properties"]
        for key in [
            "tab_width",
            "font_size",
            "theme",
            "vim_mode",
            "soft_wrap",
            "formatter",
            "lsp",
            "languages",
        ] {
            XCTAssertNotNil(props[key].asObject, "missing property \(key)")
        }
        // Defaults in the schema must not drift from the code defaults.
        let defaults = Settings()
        XCTAssertEqual(props["tab_width"]["default"], .int(Int64(defaults.tabWidth)))
        XCTAssertEqual(props["font_size"]["default"], .double(14.0))
        XCTAssertEqual(props["theme"]["default"], .string("Kestrel Night"))
        XCTAssertEqual(props["vim_mode"]["default"], .bool(false))
        XCTAssertEqual(props["soft_wrap"]["default"], .bool(true))
        XCTAssertEqual(props["tab_width"]["minimum"], .int(Int64(MIN_TAB_WIDTH)))
        XCTAssertEqual(props["tab_width"]["maximum"], .int(Int64(MAX_TAB_WIDTH)))
        // Per-language overrides accept any language name.
        XCTAssertEqual(
            schema["properties"]["languages"]["additionalProperties"]["$ref"],
            .string("#/$defs/languageOverride")
        )
        let languageOverride = schema["$defs"]["languageOverride"]
        XCTAssertEqual(languageOverride["additionalProperties"], .bool(false))
        for key in ["tab_width", "formatter", "lsp"] {
            XCTAssertNotNil(
                languageOverride["properties"][key].asObject,
                "missing languageOverride.\(key)"
            )
        }
        let lspSettings = schema["$defs"]["lspSettings"]
        XCTAssertEqual(lspSettings["additionalProperties"], .bool(false))
        XCTAssertEqual(lspSettings["properties"]["enabled"]["default"], .bool(true))
        // The free function and the associated function agree.
        XCTAssertEqual(jsonSchema(), schema)
        // And the schema itself is valid JSON text.
        let text = schema.jsonString()
        XCTAssertNoThrow(try JSONSerialization.jsonObject(with: Data(text.utf8)))
    }

    // core/crates/settings/src/lib.rs::for_language_lsp_command_override_replaces_top_level
    func testForLanguageLspCommandOverrideReplacesTopLevel() {
        var s = Settings(
            lsp: LspSettings(enabled: true, command: "clangd", args: ["--top"])
        )
        s.languages["rust"] = LanguageOverride(
            lsp: LspOverride(command: "rust-analyzer")
        )
        let rust = s.forLanguage("rust")
        XCTAssertEqual(rust.lspCommand, "rust-analyzer")
        XCTAssertTrue(rust.lspEnabled, "enabled inherited from the top level")
        XCTAssertEqual(rust.lspArgs, ["--top"], "args inherited when not overridden")
        let other = s.forLanguage("c")
        XCTAssertEqual(other.lspCommand, "clangd")
    }

    // core/crates/settings/src/lib.rs::legacy_parse_merges_case_differing_language_keys_per_field
    func testLegacyParseMergesCaseDifferingLanguageKeysPerField() throws {
        let s = try Settings.parseLegacy(
            #"{"languages": {"RUST": {"formatter": "rustfmt"}, "Rust": {"tab_width": 2}}}"#
        )
        XCTAssertEqual(s.languages.count, 1)
        let eff = s.forLanguage("rust")
        XCTAssertEqual(eff.tabWidth, 2)
        XCTAssertEqual(eff.formatter, "rustfmt")
    }

    // core/crates/settings/src/lib.rs::schema_lsp_override_and_scalar_constraints
    func testSchemaLspOverrideAndScalarConstraints() {
        let schema = Settings.jsonSchema()
        let props = schema["properties"]
        XCTAssertEqual(props["font_size"]["minimum"], .double(Double(MIN_FONT_SIZE)))
        XCTAssertEqual(props["font_size"]["maximum"], .double(Double(MAX_FONT_SIZE)))
        XCTAssertEqual(props["theme"]["minLength"], .int(1))
        XCTAssertEqual(props["formatter"]["minLength"], .int(1))
        XCTAssertEqual(
            props["vim_mode"]["type"],
            .array([.string("boolean"), .string("null")])
        )
        XCTAssertEqual(
            props["soft_wrap"]["type"],
            .array([.string("boolean"), .string("null")])
        )

        let lspOverride = schema["$defs"]["lspOverride"]
        XCTAssertEqual(lspOverride["additionalProperties"], .bool(false))
        for key in ["enabled", "command", "args"] {
            XCTAssertNotNil(
                lspOverride["properties"][key].asObject,
                "missing lspOverride.\(key)"
            )
        }
        XCTAssertEqual(lspOverride["properties"]["command"]["minLength"], .int(1))
        let orNull = schema["$defs"]["lspSettingsOrNull"]
        XCTAssertEqual(orNull["anyOf"].asArray?.count, 2)
        let languageTab = schema["$defs"]["languageOverride"]["properties"]["tab_width"]
        XCTAssertEqual(languageTab["minimum"], .int(Int64(MIN_TAB_WIDTH)))
        XCTAssertEqual(languageTab["maximum"], .int(Int64(MAX_TAB_WIDTH)))
        let lspCommand = schema["$defs"]["lspSettings"]["properties"]["command"]
        XCTAssertEqual(lspCommand["minLength"], .int(1))
        let lspArgs = schema["$defs"]["lspSettings"]["properties"]["args"]
        XCTAssertEqual(lspArgs["items"], .object(["type": .string("string")]))
    }

    // core/crates/settings/src/lib.rs::from_jsonc_empty_document_is_a_parse_error
    func testFromJSONCEmptyDocumentIsAParseError() {
        let err = expectingSettingsError { try Settings.fromJSONC("") }
        XCTAssertEqual(err.kind, .parse)
        XCTAssertEqual(err.layer, "user")
        XCTAssertEqual(err.path, "$")
    }

    // core/crates/settings/src/lib.rs::lsp_settings_default_enables_without_command
    func testLspSettingsDefaultEnablesWithoutCommand() {
        let lsp = LspSettings()
        XCTAssertTrue(lsp.enabled)
        XCTAssertNil(lsp.command)
        XCTAssertTrue(lsp.args.isEmpty)
        // A language with no top-level LSP block inherits those defaults.
        let eff = Settings().forLanguage("rust")
        XCTAssertTrue(eff.lspEnabled)
        XCTAssertNil(eff.lspCommand)
        XCTAssertTrue(eff.lspArgs.isEmpty)
    }

    // core/crates/settings/src/lib.rs::from_jsonc_is_strict_where_legacy_parse_is_lenient
    func testFromJSONCIsStrictWhereLegacyParseIsLenient() throws {
        // Strict entry point: unknown keys and bad values are precise errors.
        let err = expectingSettingsError {
            try Settings.fromJSONC("{ \"tab_widt\": 2 }")
        }
        XCTAssertEqual(err.kind, .unknownKey)
        XCTAssertEqual(err.layer, "user")
        XCTAssertEqual(err.path, "tab_widt")
        let valueErr = expectingSettingsError {
            try Settings.fromJSONC("{ \"font_size\": 1000 }")
        }
        XCTAssertEqual(valueErr.kind, .invalidValue)
        XCTAssertEqual(valueErr.path, "font_size")

        // The legacy lenient entry point ignores unknown keys…
        let s = try Settings.parseLegacy("{ \"future_key\": 1, \"tab_width\": 2 }")
        XCTAssertEqual(s.tabWidth, 2)
        // …but still rejects wrong-typed values.
        XCTAssertThrowsError(try Settings.parseLegacy("{ \"tab_width\": \"four\" }"))
    }

    // core/crates/settings/src/lib.rs::legacy_parse_merges_case_duplicate_languages
    func testLegacyParseMergesCaseDuplicateLanguages() throws {
        let s = try Settings.parseLegacy(
            "{ \"languages\": { \"Rust\": { \"tab_width\": 2 }, \"rust\": { \"formatter\": \"rustfmt\" } } }"
        )
        XCTAssertEqual(s.languages.count, 1, "case duplicates merge: \(s.languages)")
        let eff = s.forLanguage("RUST")
        XCTAssertEqual(eff.tabWidth, 2, "field from the first spelling survives")
        XCTAssertEqual(eff.formatter, "rustfmt")

        // The entry later in iteration (BTreeMap) order wins a scalar clash.
        let clash = try Settings.parseLegacy(
            "{ \"languages\": { \"Rust\": { \"tab_width\": 2 }, \"rust\": { \"tab_width\": 8 } } }"
        )
        XCTAssertEqual(clash.forLanguage("rust").tabWidth, 8)
    }

    // core/crates/settings/src/lib.rs::schema_refs_resolve_and_every_field_allows_null
    func testSchemaRefsResolveAndEveryFieldAllowsNull() throws {
        func collectRefs(_ value: JSONValue, _ out: inout [String]) {
            switch value {
            case .object(let map):
                for (key, child) in map {
                    if key == "$ref", let reference = child.asString {
                        out.append(reference)
                    }
                    collectRefs(child, &out)
                }
            case .array(let items):
                for item in items {
                    collectRefs(item, &out)
                }
            default:
                break
            }
        }
        let schema = Settings.jsonSchema()
        let defs = try XCTUnwrap(schema["$defs"].asObject)
        for name in [
            "languageOverride",
            "lspSettings",
            "lspSettingsOrNull",
            "lspOverride",
            "lspOverrideOrNull",
        ] {
            XCTAssertNotNil(defs[name], "missing $defs/\(name)")
        }
        var refs: [String] = []
        collectRefs(schema, &refs)
        XCTAssertFalse(refs.isEmpty)
        for reference in refs {
            guard let target = reference.hasPrefix("#/$defs/")
                ? String(reference.dropFirst("#/$defs/".count))
                : nil
            else {
                XCTFail("ref \(reference) escapes $defs")
                continue
            }
            XCTAssertNotNil(defs[target], "dangling ref \(reference)")
        }
        // Every documented field accepts null so it can clear a lower layer.
        func typeAllowsNull(_ value: JSONValue) -> Bool {
            guard let types = value["type"].asArray else { return false }
            return types.contains(.string("null"))
        }
        for (key, prop) in try XCTUnwrap(schema["properties"].asObject) {
            if key == "lsp" {
                continue // via lspSettingsOrNull anyOf
            }
            XCTAssertTrue(typeAllowsNull(prop), "properties.\(key) must allow null")
        }
        for def in ["languageOverride", "lspSettings", "lspOverride"] {
            let properties = try XCTUnwrap(schema["$defs"][def]["properties"].asObject)
            for (key, prop) in properties {
                if key == "lsp" {
                    continue
                }
                XCTAssertTrue(
                    typeAllowsNull(prop),
                    "$defs.\(def).properties.\(key) must allow null"
                )
            }
        }
        let lang = schema["$defs"]["languageOverride"]["properties"]
        XCTAssertEqual(lang["tab_width"]["minimum"], .int(Int64(MIN_TAB_WIDTH)))
        XCTAssertEqual(lang["tab_width"]["maximum"], .int(Int64(MAX_TAB_WIDTH)))
        XCTAssertEqual(lang["formatter"]["minLength"], .int(1))
        XCTAssertEqual(schema["properties"]["theme"]["minLength"], .int(1))
        XCTAssertEqual(
            schema["$defs"]["lspSettings"]["properties"]["enabled"]["default"],
            .bool(true)
        )
    }

    // core/crates/settings/src/lib.rs::serialization_skips_absent_optionals
    func testSerializationSkipsAbsentOptionals() {
        let value = Settings().toJSONValue()
        let keys = Set(try! XCTUnwrap(value.asObject).keys)
        XCTAssertEqual(
            keys,
            Set(["font_size", "soft_wrap", "tab_width", "theme", "vim_mode"])
        )

        // LspSettings default serialises only `enabled`.
        let lsp = LspSettings().toJSONValue()
        XCTAssertEqual(lsp, .object(["enabled": .bool(true)]))

        // A fully-absent language override is an empty object, not nulls.
        let lang = LanguageOverride().toJSONValue()
        XCTAssertEqual(lang, .object([:]))
        let overrideEmpty = LspOverride().toJSONValue()
        XCTAssertEqual(overrideEmpty, .object([:]))
    }
}
