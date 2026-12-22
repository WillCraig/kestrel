import XCTest
import KestrelTheme

final class DefaultsTests: XCTestCase {
    // core/crates/theme/src/defaults.rs::palette_const_parses_and_keeps_original_slots
    func testPaletteConstParsesAndKeepsOriginalSlots() {
        for (name, colorHex) in KESTREL_NIGHT {
            XCTAssertNotNil(parseHex(colorHex), name)
        }
        XCTAssertEqual(KESTREL_NIGHT[0].name, "background")
        XCTAssertEqual(KESTREL_NIGHT[0].hex, "#282a36")
        XCTAssertEqual(KESTREL_NIGHT[2].name, "foreground")
        XCTAssertEqual(KESTREL_NIGHT[2].hex, "#f8f8f2")
        XCTAssertEqual(KESTREL_NIGHT[7].name, "pink")
        XCTAssertEqual(KESTREL_NIGHT[7].hex, "#ff79c6")
        let names = Set(KESTREL_NIGHT.map(\.name))
        XCTAssertEqual(names.count, KESTREL_NIGHT.count, "palette names are unique")
    }

    // core/crates/theme/src/defaults.rs::embedded_json_matches_constructors_and_assets
    func testEmbeddedJsonMatchesConstructorsAndAssets() {
        let night = Theme.kestrelNight()
        XCTAssertEqual(night.name, "Kestrel Night")
        XCTAssertEqual(night.appearance, Appearance.dark)
        XCTAssertFalse(night.highContrast)

        let hc = Theme.kestrelNightHighContrast()
        XCTAssertEqual(hc.name, "Kestrel Night High Contrast")
        XCTAssertTrue(hc.highContrast)

        let day = Theme.kestrelDay()
        XCTAssertEqual(day.name, "Kestrel Day")
        XCTAssertEqual(day.appearance, Appearance.light)
        XCTAssertFalse(day.highContrast)

        // The settings crate defaults to this exact string.
        XCTAssertTrue(BUILTIN_NAMES.contains("Kestrel Night"))
    }

    // core/crates/theme/src/defaults.rs::builtin_lookup_accepts_names_and_stems
    func testBuiltinLookupAcceptsNamesAndStems() {
        for theme in builtinThemes() {
            XCTAssertEqual(builtinTheme(theme.name)?.name, theme.name)
        }
        XCTAssertEqual(builtinTheme("kestrel-night")?.name, "Kestrel Night")
        XCTAssertEqual(builtinTheme("  KESTREL_DAY ")?.name, "Kestrel Day")
        XCTAssertEqual(
            builtinTheme("kestrel_night_high_contrast")?.name,
            "Kestrel Night High Contrast"
        )
        XCTAssertNil(builtinTheme("Solarized"))
        XCTAssertNil(builtinTheme(""))
    }

    // core/crates/theme/src/defaults.rs::builtins_validate_and_have_real_rules
    func testBuiltinsValidateAndHaveRealRules() {
        for theme in builtinThemes() {
            XCTAssertNoThrow(try theme.validate(), theme.name)
            XCTAssertGreaterThanOrEqual(theme.rules.count, 20, theme.name)
            XCTAssertEqual(theme.formatVersion, 1)
        }
    }

    // core/crates/theme/src/defaults.rs::nine_categories_are_pairwise_distinct_in_every_builtin
    func testNineCategoriesArePairwiseDistinctInEveryBuiltin() {
        for theme in builtinThemes() {
            var colors: [Rgba] = []
            for (category, scope) in DISTINCT_SCOPE_CATEGORIES {
                let color = theme.foregroundFor(scope)
                XCTAssertNotEqual(
                    color,
                    theme.ui.foreground,
                    "\(theme.name): \(category) fell back to plain fg"
                )
                colors.append(color)
            }
            let unique = Set(colors)
            XCTAssertEqual(
                unique.count,
                DISTINCT_SCOPE_CATEGORIES.count,
                "\(theme.name): category colors must be pairwise distinct: \(colors)"
            )
        }
    }

    // core/crates/theme/src/defaults.rs::kestrel_night_uses_the_dracula_hues_for_core_categories
    func testKestrelNightUsesTheDraculaHuesForCoreCategories() {
        let night = Theme.kestrelNight()
        let expect: [(String, String)] = [
            ("keyword.control", "#ff79c6"),
            ("entity.name.type", "#8be9fd"),
            ("entity.name.function", "#50fa7b"),
            ("string.quoted.double", "#f1fa8c"),
            ("constant.numeric", "#bd93f9"),
            ("constant.language", "#ffb86c"),
            ("entity.name.constant.macro", "#ff5555"),
            ("variable.parameter", "#6cb6ff"),
            ("property.access", "#57e6d9"),
            ("comment", "#6272a4"),
        ]
        for (scope, colorHex) in expect {
            XCTAssertEqual(night.foregroundFor(scope), hex(colorHex), scope)
        }
        XCTAssertEqual(night.ui.background, hex("#282a36"))
        XCTAssertEqual(night.ui.foreground, hex("#f8f8f2"))
    }

    // core/crates/theme/src/defaults.rs::scope_attributes_showcase_bold_italic_underline
    func testScopeAttributesShowcaseBoldItalicUnderline() {
        let night = Theme.kestrelNight()
        XCTAssertTrue(night.styleFor("comment").italic)
        XCTAssertTrue(night.styleFor("variable.parameter").italic)
        XCTAssertTrue(night.styleFor("storage.type").bold)
        XCTAssertTrue(night.styleFor("markup.heading").bold)
        XCTAssertTrue(night.styleFor("markup.link").underline)
        XCTAssertTrue(night.styleFor("invalid").bold)
        // And plain code does not accidentally acquire attributes.
        let keyword = night.styleFor("keyword.control")
        XCTAssertFalse(keyword.bold || keyword.italic || keyword.underline)
    }

    // core/crates/theme/src/defaults.rs::nested_scopes_inherit_from_their_parent_category
    func testNestedScopesInheritFromTheirParentCategory() {
        let night = Theme.kestrelNight()
        for scope in [
            "string.quoted.single",
            "string.template",
            "function.call",
            "keyword.operator.logical",
            "constant.numeric.hex",
            "entity.name.function.method",
            "type.primitive",
        ] {
            let parent = String(scope.split(separator: ".").first!)
            // constant.numeric.* must come from constant.numeric, not constant:
            // compare against the immediate category scope instead.
            let category: String
            if scope.hasPrefix("constant.numeric") {
                category = "constant.numeric"
            } else if scope.hasPrefix("entity.name.function") {
                category = "entity.name.function"
            } else {
                category = parent
            }
            XCTAssertEqual(
                night.foregroundFor(scope),
                night.foregroundFor(category),
                "\(scope) vs \(category)"
            )
        }
    }

    // core/crates/theme/src/defaults.rs::high_contrast_meets_wcag_aa_everywhere
    func testHighContrastMeetsWcagAAEverywhere() {
        let hc = Theme.kestrelNightHighContrast()
        let violations = hc.contrastViolations(minRatio: MIN_CONTRAST_AA)
        XCTAssertTrue(
            violations.isEmpty,
            "high contrast must meet AA, got: \(violations)"
        )
        XCTAssertTrue(hc.meetsWcagAA())
    }

    // core/crates/theme/src/defaults.rs::kestrel_day_meets_wcag_aa_everywhere
    func testKestrelDayMeetsWcagAAEverywhere() {
        let day = Theme.kestrelDay()
        let violations = day.contrastViolations(minRatio: MIN_CONTRAST_AA)
        XCTAssertTrue(
            violations.isEmpty,
            "day should be AA too: \(violations)"
        )
        XCTAssertTrue(day.meetsWcagAA())
    }

    // core/crates/theme/src/defaults.rs::plain_night_foreground_is_aa_even_though_comments_are_dim
    func testPlainNightForegroundIsAAEvenThoughCommentsAreDim() {
        let night = Theme.kestrelNight()
        // Editor text proper passes AA...
        XCTAssertGreaterThanOrEqual(
            night.ui.foreground.contrastRatio(night.ui.background),
            MIN_CONTRAST_AA
        )
        // ...but the deliberately dim comment/line-number grays do not,
        // which is exactly why the high-contrast variant exists.
        XCTAssertFalse(night.meetsWcagAA())
        let violations = night.contrastViolations(minRatio: MIN_CONTRAST_AA)
        XCTAssertTrue(violations.contains { $0.scope == "comment" }, "\(violations)")
        XCTAssertFalse(violations.contains { $0.scope == "ui.foreground" }, "\(violations)")
    }

    // core/crates/theme/src/defaults.rs::palette_const_is_exactly_the_documented_slots
    func testPaletteConstIsExactlyTheDocumentedSlots() {
        let expected: [(String, String)] = [
            ("background", "#282a36"),
            ("current_line", "#44475a"),
            ("foreground", "#f8f8f2"),
            ("comment", "#6272a4"),
            ("cyan", "#8be9fd"),
            ("green", "#50fa7b"),
            ("orange", "#ffb86c"),
            ("pink", "#ff79c6"),
            ("purple", "#bd93f9"),
            ("red", "#ff5555"),
            ("yellow", "#f1fa8c"),
            ("blue", "#6cb6ff"),
            ("teal", "#57e6d9"),
        ]
        XCTAssertEqual(KESTREL_NIGHT.count, expected.count)
        for (index, pair) in expected.enumerated() {
            XCTAssertEqual(KESTREL_NIGHT[index].name, pair.0)
            XCTAssertEqual(KESTREL_NIGHT[index].hex, pair.1)
        }
    }

    // core/crates/theme/src/defaults.rs::distinct_scope_categories_are_exactly_the_documented_pairs
    func testDistinctScopeCategoriesAreExactlyTheDocumentedPairs() {
        // The nine-category tests iterate this constant, so pin the
        // constant itself: a wrong representative scope would otherwise
        // be invisible to them.
        let expected: [(String, String)] = [
            ("keyword", "keyword.control"),
            ("type", "entity.name.type"),
            ("function", "entity.name.function"),
            ("string", "string.quoted.double"),
            ("number", "constant.numeric"),
            ("constant", "constant.language"),
            ("macro", "entity.name.constant.macro"),
            ("parameter", "variable.parameter"),
            ("property", "property.access"),
        ]
        XCTAssertEqual(DISTINCT_SCOPE_CATEGORIES.count, expected.count)
        for (index, pair) in expected.enumerated() {
            XCTAssertEqual(DISTINCT_SCOPE_CATEGORIES[index].category, pair.0)
            XCTAssertEqual(DISTINCT_SCOPE_CATEGORIES[index].scope, pair.1)
        }
        let scopes = DISTINCT_SCOPE_CATEGORIES.map(\.scope)
        XCTAssertEqual(Set(scopes).count, scopes.count, "representative scopes are distinct")
    }
}
