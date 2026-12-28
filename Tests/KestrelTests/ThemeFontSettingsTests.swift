import CoreText
import KestrelEditor
import KestrelSearch
import UIKit
import XCTest

@testable import Kestrel

/// Unit tests for issue #45: the Dracula Colorful default theme
/// (and the light option) mapped onto core's highlight colours,
/// the cursor-line/gutter painting, persisted font family and
/// size (pinch + ⌘+/⌘−), and the Vim mode palette. No XCUITests
/// tonight by design — every path here is exercised without UI
/// automation.
final class ThemeFontSettingsTests: XCTestCase {
    private let builder = EditorFrameBuilder()
    private lazy var font: CTFont = MetalEditorView.ctFont(
        from: UIFont.monospacedSystemFont(ofSize: 17, weight: .regular))
    private lazy var metrics = EditorFontMetrics.metrics(for: font)

    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUpWithError() throws {
        try super.setUpWithError()
        suiteName = "KestrelTests.ThemeFont.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDownWithError() throws {
        if let suiteName {
            defaults.removePersistentDomain(forName: suiteName)
        }
        try super.tearDownWithError()
    }

    /// Every colour core can paint today (`SyntaxPalette`'s
    /// table): comment, cyan, green, orange, pink, purple, red,
    /// yellow, blue, teal — in core scope-category order
    /// (comment, keyword/pink, type/cyan, function/green, string/
    /// yellow, constant/orange, number/purple, macro/red,
    /// parameter/blue, property/teal).
    private let coreTokens: [UInt32] = [
        0x6272A4FF, 0xFF79C6FF, 0x8BE9FDFF, 0x50FA7BFF, 0xF1FA8CFF,
        0xFFB86CFF, 0xBD93F9FF, 0xFF5555FF, 0x6CB6FFFF, 0x57E6D9FF,
    ]

    // MARK: - Defaults and stored-blob compatibility

    func testFreshSettingsDefaultToDraculaColorfulAndSystemMono() {
        let settings = EditorSettings()
        XCTAssertEqual(settings.theme, .draculaColorful)
        XCTAssertEqual(settings.fontFamily, .systemMono)
    }

    func testStoredThemeChoicesSurviveTheNewDefault() throws {
        // Blobs written by pre-#45 builds keep their choice: the
        // raw values did not move, only the absent-key default did.
        for (json, expected) in [
            (#"{"theme":"automatic"}"#, EditorThemeKind.automatic),
            (#"{"theme":"dracula"}"#, EditorThemeKind.dracula),
            (#"{"theme":"highContrast"}"#, EditorThemeKind.highContrast),
        ] {
            let decoded = try JSONDecoder().decode(
                EditorSettings.self, from: Data(json.utf8))
            XCTAssertEqual(decoded.theme, expected, json)
        }
    }

    func testUnknownFontFamilyFallsBackWithoutDroppingOtherFields() throws {
        let json = #"{"fontFamily":"Comic Sans","fontSize":19,"theme":"light"}"#
        let decoded = try JSONDecoder().decode(
            EditorSettings.self, from: Data(json.utf8))
        XCTAssertEqual(decoded.fontFamily, .systemMono)
        XCTAssertEqual(decoded.fontSize, 19)
        XCTAssertEqual(decoded.theme, .light)
    }

    func testFontFamilyPersistsThroughStoreRoundTrip() {
        let store = EditorSettingsStore(defaults: defaults)
        store.fontFamily = .menlo
        store.setFontSize(20)
        let reloaded = EditorSettingsStore(defaults: defaults)
        XCTAssertEqual(reloaded.fontFamily, .menlo)
        XCTAssertEqual(reloaded.fontSize, 20)
        XCTAssertEqual(reloaded.settings, store.settings)
    }

    func testSoftWrapSettingDefaultsOnPersistsAndDecodesLegacyBlobs() throws {
        XCTAssertTrue(EditorSettings().softWrapEnabled,
            "normal editor windows wrap long lines by default")
        let store = EditorSettingsStore(defaults: defaults)
        XCTAssertTrue(store.softWrapEnabled)
        store.softWrapEnabled = false
        let reloaded = EditorSettingsStore(defaults: defaults)
        XCTAssertFalse(reloaded.softWrapEnabled)
        XCTAssertFalse(reloaded.settings.softWrapEnabled)
        // Older blobs without the key adopt the wrap-by-default behaviour.
        let legacy = try JSONDecoder().decode(
            EditorSettings.self, from: Data(#"{"theme":"light","fontSize":19}"#.utf8))
        XCTAssertTrue(legacy.softWrapEnabled)
        let encoded = try JSONEncoder().encode(EditorSettings(softWrapEnabled: false))
        let decoded = try JSONDecoder().decode(EditorSettings.self, from: encoded)
        XCTAssertFalse(decoded.softWrapEnabled)
    }

    func testBloodFuzzySettingDefaultsOnPersistsAndDecodesLegacyBlobs() throws {
        let previous = FuzzyEngineSelection.current
        defer {
            FuzzyEngineSelection.current = previous
            EditorSettingsStore(defaults: defaults).bloodFuzzyEnabled = true
        }
        XCTAssertTrue(EditorSettings().bloodFuzzyEnabled,
            "the Blood fuzzy matcher is the default")
        let store = EditorSettingsStore(defaults: defaults)
        XCTAssertTrue(store.bloodFuzzyEnabled)
        XCTAssertEqual(FuzzyEngineSelection.current, .blood)
        store.bloodFuzzyEnabled = false
        XCTAssertEqual(FuzzyEngineSelection.current, .swift)
        let reloaded = EditorSettingsStore(defaults: defaults)
        XCTAssertFalse(reloaded.bloodFuzzyEnabled)
        XCTAssertFalse(reloaded.settings.bloodFuzzyEnabled)
        XCTAssertEqual(FuzzyEngineSelection.current, .swift)
        let legacy = try JSONDecoder().decode(
            EditorSettings.self, from: Data(#"{"theme":"light","fontSize":19}"#.utf8))
        XCTAssertTrue(legacy.bloodFuzzyEnabled)
        let encoded = try JSONEncoder().encode(EditorSettings(bloodFuzzyEnabled: false))
        let decoded = try JSONDecoder().decode(EditorSettings.self, from: encoded)
        XCTAssertFalse(decoded.bloodFuzzyEnabled)
        reloaded.bloodFuzzyEnabled = true
        XCTAssertEqual(FuzzyEngineSelection.current, .blood)
    }

    func testBloodFindSettingDefaultsOnPersistsAndDecodesLegacyBlobs() throws {
        let previous = FindEngineSelection.current
        defer {
            FindEngineSelection.current = previous
            EditorSettingsStore(defaults: defaults).bloodFindEnabled = true
        }
        XCTAssertTrue(EditorSettings().bloodFindEnabled,
            "the Blood find matcher is the default")
        let store = EditorSettingsStore(defaults: defaults)
        XCTAssertTrue(store.bloodFindEnabled)
        XCTAssertEqual(FindEngineSelection.current, .blood)
        store.bloodFindEnabled = false
        XCTAssertEqual(FindEngineSelection.current, .swift)
        let reloaded = EditorSettingsStore(defaults: defaults)
        XCTAssertFalse(reloaded.bloodFindEnabled)
        XCTAssertFalse(reloaded.settings.bloodFindEnabled)
        XCTAssertEqual(FindEngineSelection.current, .swift)
        let legacy = try JSONDecoder().decode(
            EditorSettings.self, from: Data(#"{"theme":"light","fontSize":19}"#.utf8))
        XCTAssertTrue(legacy.bloodFindEnabled)
        let encoded = try JSONEncoder().encode(EditorSettings(bloodFindEnabled: false))
        let decoded = try JSONDecoder().decode(EditorSettings.self, from: encoded)
        XCTAssertFalse(decoded.bloodFindEnabled)
        reloaded.bloodFindEnabled = true
        XCTAssertEqual(FindEngineSelection.current, .blood)
    }

    // MARK: - Theme resolution and palette coherence

    func testExplicitColorfulAndLightThemesIgnoreContrastTrait() {
        for contrast in [UIAccessibilityContrast.normal, .high] {
            XCTAssertEqual(
                EditorThemeKind.draculaColorful.resolvedTheme(
                    accessibilityContrast: contrast),
                .draculaColorful)
            XCTAssertEqual(
                EditorThemeKind.light.resolvedTheme(
                    accessibilityContrast: contrast),
                .kestrelDay)
        }
        XCTAssertTrue(EditorThemeKind.draculaColorful.isExplicit)
        XCTAssertTrue(EditorThemeKind.light.isExplicit)
    }

    func testColorfulThemeMatchesItsPalette() {
        let theme = EditorFrameBuilder.Theme.draculaColorful
        XCTAssertEqual(theme.background, DraculaColorfulPalette.background)
        XCTAssertEqual(theme.foreground, DraculaColorfulPalette.foreground)
        XCTAssertEqual(theme.caret, DraculaColorfulPalette.caret)
        XCTAssertEqual(theme.selection, DraculaColorfulPalette.selection)
        XCTAssertEqual(theme.currentLine, DraculaColorfulPalette.currentLine)
        XCTAssertEqual(theme.lineNumberForeground, DraculaColorfulPalette.lineNumberForeground)
        XCTAssertEqual(
            theme.lineNumberActiveForeground,
            DraculaColorfulPalette.lineNumberActiveForeground)
        XCTAssertEqual(theme.gutterBackground, DraculaColorfulPalette.gutterBackground)
        XCTAssertTrue(theme.showLineNumbers)
        XCTAssertEqual(theme.tokenRemap, DraculaColorfulPalette.coreTokenRemap)
        XCTAssertEqual(theme.vimPalette, .dracula)
    }

    func testDayThemeMatchesItsPalette() {
        let theme = EditorFrameBuilder.Theme.kestrelDay
        XCTAssertEqual(theme.background, KestrelDayPalette.background)
        XCTAssertEqual(theme.foreground, KestrelDayPalette.foreground)
        XCTAssertEqual(theme.caret, KestrelDayPalette.caret)
        XCTAssertEqual(theme.selection, KestrelDayPalette.selection)
        XCTAssertEqual(theme.currentLine, KestrelDayPalette.currentLine)
        XCTAssertTrue(theme.showLineNumbers)
        XCTAssertEqual(theme.tokenRemap, KestrelDayPalette.coreTokenRemap)
        XCTAssertEqual(theme.vimPalette, .kestrelDay)
    }

    func testColorfulAndDayForegroundsMeetContrast() {
        // AAA-class body text on both shipped default candidates.
        XCTAssertGreaterThanOrEqual(
            EditorFrameBuilder.Theme.contrastRatio(
                foreground: DraculaColorfulPalette.foreground,
                background: DraculaColorfulPalette.background),
            7.0)
        XCTAssertGreaterThanOrEqual(
            EditorFrameBuilder.Theme.contrastRatio(
                foreground: KestrelDayPalette.foreground,
                background: KestrelDayPalette.background),
            7.0)
        // Selection foregrounds stay AA on the selection itself.
        XCTAssertGreaterThanOrEqual(
            EditorFrameBuilder.Theme.contrastRatio(
                foreground: KestrelDayPalette.selectionForeground,
                background: KestrelDayPalette.selection),
            4.5)
        XCTAssertGreaterThanOrEqual(
            EditorFrameBuilder.Theme.contrastRatio(
                foreground: DraculaColorfulPalette.selectionForeground,
                background: DraculaColorfulPalette.selection),
            4.5)
    }

    func testEveryLightTokenMeetsAAOnBackgroundAndCurrentLine() {
        // Core's Kestrel Day asserts AA for every scope colour on
        // both surfaces; the app remap must not regress that.
        for (core, day) in KestrelDayPalette.coreTokenRemap {
            XCTAssertGreaterThanOrEqual(
                EditorFrameBuilder.Theme.contrastRatio(
                    foreground: day, background: KestrelDayPalette.background),
                4.5, "day token for core \(core) on background")
            XCTAssertGreaterThanOrEqual(
                EditorFrameBuilder.Theme.contrastRatio(
                    foreground: day, background: KestrelDayPalette.currentLine),
                4.5, "day token for core \(core) on current line")
        }
        XCTAssertEqual(KestrelDayPalette.coreTokenRemap.count, coreTokens.count)
    }

    func testEveryHighContrastTokenMeetsAAOnBlack() {
        let theme = EditorFrameBuilder.Theme.kestrelNightHighContrast
        XCTAssertEqual(theme.tokenRemap.count, coreTokens.count)
        for (core, mapped) in theme.tokenRemap {
            XCTAssertGreaterThanOrEqual(
                EditorFrameBuilder.Theme.contrastRatio(
                    foreground: mapped, background: theme.background),
                4.5, "HC token for core \(core)")
        }
    }

    // MARK: - Syntax colour remapping (core tokens → theme tokens)

    func testColorfulThemePassesCoreTokensThroughUnchanged() {
        for token in coreTokens {
            XCTAssertEqual(
                SyntaxPalette.color(
                    forCoreRGBA: token, theme: .draculaColorful),
                token, "core token \(token) is already Dracula Colorful")
        }
    }

    func testLightThemeRemapsEachCategoryToItsDayCounterpart() {
        let theme = EditorFrameBuilder.Theme.kestrelDay
        let expected: [UInt32: UInt32] = [
            0xFF79C6FF: 0xC2185BFF, // keyword/operator: pink → day pink
            0x8BE9FDFF: 0x0A6D82FF, // type: cyan → day teal-dark
            0x50FA7BFF: 0x116B35FF, // function: green → day green
            0xF1FA8CFF: 0x7D6200FF, // string: yellow → day olive
            0xBD93F9FF: 0x6D28C9FF, // number: purple → day purple
            0xFFB86CFF: 0xA34E00FF, // constant: orange → day orange
            0xFF5555FF: 0xC41F1FFF, // macro: red → day red
            0x6CB6FFFF: 0x1D5FD6FF, // parameter: blue → day blue
            0x57E6D9FF: 0x40691AFF, // property: teal → day green-dark
            0x6272A4FF: 0x5A6376FF, // comment: dim blue → day slate
        ]
        for (core, day) in expected {
            XCTAssertEqual(
                SyntaxPalette.color(forCoreRGBA: core, theme: theme), day,
                "core \(core)")
            XCTAssertEqual(KestrelDayPalette.coreTokenRemap[core], day)
        }
    }

    func testUnknownColorsPassThroughUnderEveryTheme() {
        for theme in [EditorFrameBuilder.Theme.draculaColorful,
                      .kestrelDay, .kestrelNightHighContrast] {
            XCTAssertEqual(SyntaxPalette.color(forCoreRGBA: 0x12345678, theme: theme),
                           0x12345678)
        }
    }

    // MARK: - Extractor + highlighter under non-dark themes

    private func glyph(_ scalar: UInt32) -> EncodedGlyph {
        EncodedGlyph(glyphID: scalar, dx: 0, dy: 0)
    }

    /// A one-row KDL1 blob: pink "ab" then foreground "c", with a
    /// gutter strip + number run like a real core frame.
    private func syntheticRowFrame() throws -> [UInt8] {
        let primitives: [DisplayListPrimitive] = [
            .rect(x: 0, y: 0, w: 200, h: 100, rgba: 0x282A36FF),
            .rect(x: 0, y: 0, w: 30, h: 100, rgba: 0x282A36FF),
            .glyphRun(x: 30, y: 10, rgba: DraculaPalette.pink,
                      glyphs: [glyph(97), glyph(98)]),
            .glyphRun(x: 50, y: 10, rgba: DraculaPalette.foreground,
                      glyphs: [glyph(99)]),
            .glyphRun(x: 5, y: 10, rgba: DraculaPalette.comment,
                      glyphs: [glyph(49)]),
        ]
        return try DisplayListCodec.encode(DisplayListFrame(primitives: primitives))
    }

    func testExtractorRemapsUnderLightThemeAndStillSkipsCoreForeground() throws {
        let bytes = try syntheticRowFrame()
        // Light: pink remaps to Day pink; the core-foreground "c"
        // produces no span (builder fallback paints Day fg), even
        // though its unmapped colour is near-white.
        XCTAssertEqual(
            HighlightSpanExtractor.spans(
                frameBytes: bytes, text: "abc", firstLine: 0, theme: .kestrelDay),
            [SyntaxHighlightSpan(range: 0..<2, rgba: 0xC2185BFF)])
        // Colorful: identity.
        XCTAssertEqual(
            HighlightSpanExtractor.spans(
                frameBytes: bytes, text: "abc", firstLine: 0, theme: .draculaColorful),
            [SyntaxHighlightSpan(range: 0..<2, rgba: DraculaPalette.pink)])
    }

    func testHighlighterDoesNotServeStaleColorsAcrossThemes() {
        let source = "public class Day01 {\n    // read the input\n}\n"
        let highlighter = SyntaxHighlighter()
        let colorful = highlighter.spans(
            text: source, filename: "Day01.java", firstLine: 0, rowCount: 3,
            theme: .draculaColorful)
        XCTAssertTrue(
            colorful.contains { $0.rgba == DraculaPalette.pink },
            "keyword pink under Dracula Colorful")

        let daylight = highlighter.spans(
            text: source, filename: "Day01.java", firstLine: 0, rowCount: 3,
            theme: .kestrelDay)
        XCTAssertTrue(
            daylight.contains { $0.rgba == 0xC2185BFF },
            "keyword remapped to Day pink")
        XCTAssertFalse(
            daylight.contains { $0.rgba == DraculaPalette.pink },
            "no stale hot-pink spans after the theme switch")
    }

    // MARK: - Builder: cursor line, gutter, insets

    private func decodedPrimitives(
        _ frame: DisplayListFrame
    ) -> [DisplayListPrimitive] {
        frame.primitives
    }

    private func buildColorful(
        text: String, caret: Int, theme: EditorFrameBuilder.Theme
    ) -> DisplayListFrame {
        builder.build(
            text: text,
            viewportSize: CGSize(width: 400, height: 300),
            scrollOffset: .zero,
            caretCharIndex: caret,
            selection: nil,
            font: font, metrics: metrics, theme: theme)
    }

    func testColorfulFramePaintsCursorLineGutterAndNumbers() throws {
        let text = "alpha\nbeta\ngamma"
        let theme = EditorFrameBuilder.Theme.draculaColorful
        let gutterW = builder.gutterWidth(lineCount: 3, metrics: metrics, theme: theme)
        XCTAssertGreaterThan(gutterW, 0)
        let primitives = try decodedPrimitives(buildColorful(
            text: text, caret: 8, theme: theme)) // caret on "beta" (line 2)

        // Cursor-line rect in the colorful current-line colour.
        XCTAssertTrue(primitives.contains { primitive in
            if case let .rect(_, _, _, _, rgba) = primitive {
                return rgba == DraculaColorfulPalette.currentLine
            }
            return false
        }, "current-line rect painted")

        // Gutter strip rect spanning the gutter width.
        XCTAssertTrue(primitives.contains { primitive in
            if case let .rect(x, _, w, _, rgba) = primitive {
                return x == 0 && abs(w - Float(gutterW)) < 0.5
                    && rgba == DraculaColorfulPalette.gutterBackground
            }
            return false
        }, "gutter strip painted")

        // Line numbers: runs inside the gutter, the caret line's
        // number in the active colour, others in the dim colour.
        let numberRuns: [(x: Float, rgba: UInt32)] = primitives.compactMap {
            if case let .glyphRun(x, _, rgba, _) = $0, x < Float(gutterW) {
                return (x, rgba)
            }
            return nil
        }
        XCTAssertGreaterThanOrEqual(numberRuns.count, 3, "one number run per line")
        XCTAssertTrue(numberRuns.contains {
            $0.rgba == DraculaColorfulPalette.lineNumberActiveForeground
        }, "active line number painted")
        XCTAssertTrue(numberRuns.contains {
            $0.rgba == DraculaColorfulPalette.lineNumberForeground
        }, "inactive line numbers painted")

        // Text starts after the gutter.
        let leftInset = builder.textLeftInset(
            lineCount: 3, metrics: metrics, theme: theme)
        let textRuns: [Float] = primitives.compactMap {
            if case let .glyphRun(x, _, _, _) = $0, x >= Float(gutterW) {
                return x
            }
            return nil
        }
        XCTAssertFalse(textRuns.isEmpty)
        XCTAssertTrue(textRuns.allSatisfy { $0 >= Float(leftInset) - 0.5 })
    }

    func testNightThemeFrameShapeUnchangedNoCursorLineNoGutter() throws {
        let theme = EditorFrameBuilder.Theme.kestrelNight
        XCTAssertEqual(
            builder.textLeftInset(lineCount: 3, metrics: metrics, theme: theme),
            builder.contentInsetLeft)
        let primitives = try decodedPrimitives(buildColorful(
            text: "alpha\nbeta", caret: 6, theme: theme))
        XCTAssertFalse(primitives.contains { primitive in
            if case let .rect(_, _, _, _, rgba) = primitive {
                return rgba == DraculaColorfulPalette.currentLine
            }
            return false
        })
    }

    func testGutterWidthGrowsByOneColumnPerDigit() {
        let theme = EditorFrameBuilder.Theme.draculaColorful
        let nine = builder.gutterWidth(lineCount: 9, metrics: metrics, theme: theme)
        let ten = builder.gutterWidth(lineCount: 10, metrics: metrics, theme: theme)
        XCTAssertGreaterThan(ten, nine)
        XCTAssertEqual(ten - nine, metrics.charAdvance, accuracy: 0.01)
        XCTAssertEqual(builder.gutterWidth(lineCount: 0, metrics: metrics, theme: theme), 0)
    }

    func testContentSizeIncludesGutter() {
        let text = "alpha\nbeta"
        let night = builder.contentSize(text: text, metrics: metrics, theme: .kestrelNight)
        let colorful = builder.contentSize(
            text: text, metrics: metrics, theme: .draculaColorful)
        let gutterW = builder.gutterWidth(
            lineCount: 2, metrics: metrics, theme: .draculaColorful)
        XCTAssertEqual(colorful.width - night.width, gutterW, accuracy: 0.01)
        XCTAssertEqual(colorful.height, night.height)
    }

    func testTapInsideGutterClampsToLineStartAndTextColumnMaps() {
        let text = "alpha\nbeta"
        let theme = EditorFrameBuilder.Theme.draculaColorful
        let leftInset = builder.textLeftInset(
            lineCount: 2, metrics: metrics, theme: theme)
        // A point just inside column 0.
        let inside = TouchSelectionPlanner.charIndex(
            forPoint: CGPoint(x: leftInset + 1, y: builder.contentInsetTop + 1),
            in: text, builder: builder, metrics: metrics, scrollOffset: .zero,
            theme: theme)
        XCTAssertEqual(inside, 0)
        // A point over the gutter strip itself clamps to line start.
        let inGutter = TouchSelectionPlanner.charIndex(
            forPoint: CGPoint(x: 2, y: builder.contentInsetTop + 1),
            in: text, builder: builder, metrics: metrics, scrollOffset: .zero,
            theme: theme)
        XCTAssertEqual(inGutter, 0)
        // Same point under the night theme (no gutter) lands at
        // least as far right — the inset really moved.
        let nightIndex = TouchSelectionPlanner.charIndex(
            forPoint: CGPoint(x: leftInset + 1, y: builder.contentInsetTop + 1),
            in: text, builder: builder, metrics: metrics, scrollOffset: .zero,
            theme: .kestrelNight)
        XCTAssertGreaterThanOrEqual(nightIndex, inside)
    }

    func testDamageRectsFullRedrawWhenGutterWidthChanges() {
        let theme = EditorFrameBuilder.Theme.draculaColorful
        let nineLines = (1...9).map { "line\($0)" }.joined(separator: "\n")
        let tenLines = nineLines + "\nline10"
        let damage = builder.damageRects(
            oldText: nineLines, newText: tenLines,
            viewportSize: CGSize(width: 400, height: 300),
            scrollOffset: .zero, metrics: metrics, theme: theme)
        XCTAssertEqual(damage.count, 1)
        XCTAssertEqual(damage.first?.h, 300, "digit boundary damages everything")

        let edited = nineLines.replacingOccurrences(of: "line1", with: "LINE1")
        let band = builder.damageRects(
            oldText: nineLines, newText: edited,
            viewportSize: CGSize(width: 400, height: 300),
            scrollOffset: .zero, metrics: metrics, theme: theme)
        XCTAssertFalse(band.isEmpty)
        XCTAssertTrue(band.allSatisfy { $0.h < 300 }, "same-width edit stays a band")
    }

    // MARK: - Font families

    func testEveryFamilyResolvesAtExplicitSize() {
        for family in EditorFontFamily.allCases {
            let font = family.uiFont(size: 20)
            XCTAssertEqual(font.pointSize, 20, family.displayName)
        }
        // The named workhorses really resolve on iOS (no fallback).
        XCTAssertTrue(EditorFontFamily.menlo.uiFont(size: 20).fontName.contains("Menlo"))
        XCTAssertTrue(
            EditorFontFamily.courierNew.uiFont(size: 20).fontName.contains("Courier"))
    }

    // MARK: - OpenMono bundled editor font (issue #68)

    func testOpenMonoIsSelectableButDoesNotChangeTheDefault() throws {
        XCTAssertEqual(EditorSettings().fontFamily, .systemMono,
                       "fresh settings keep SF Mono as the default")
        XCTAssertTrue(EditorFontFamily.allCases.contains(.openMono))
        XCTAssertEqual(EditorFontFamily.openMono.displayName, "OpenMono")
        XCTAssertEqual(EditorFontFamily.openMono.familyName, "OpenMono")

        let store = EditorSettingsStore(defaults: defaults)
        store.fontFamily = .openMono
        let reloaded = EditorSettingsStore(defaults: defaults)
        XCTAssertEqual(reloaded.fontFamily, .openMono)
        XCTAssertEqual(reloaded.settings.fontFamily, .openMono)

        let encoded = try JSONEncoder().encode(EditorSettings(fontFamily: .openMono))
        XCTAssertTrue(String(decoding: encoded, as: UTF8.self).contains("OpenMono"))
        let decoded = try JSONDecoder().decode(EditorSettings.self, from: encoded)
        XCTAssertEqual(decoded.fontFamily, .openMono)
    }

    func testOpenMonoIsBundledWithItsLicenseAndResolves() throws {
        // Every shipped face plus the OFL license text is in the app
        // bundle, and the generated Info.plist registers the faces.
        let faces = [
            "OpenMono-Regular.ttf", "OpenMono-Bold.ttf",
            "OpenMono-Italic.ttf", "OpenMono-BoldItalic.ttf",
        ]
        for face in faces {
            let url = try XCTUnwrap(
                Bundle.main.url(forResource: face, withExtension: nil),
                "\(face) missing from app bundle")
            XCTAssertNotNil(CTFontManagerCreateFontDescriptorsFromURL(url as CFURL),
                            "\(face) is not a readable font")
        }
        let registered = try XCTUnwrap(
            Bundle.main.object(forInfoDictionaryKey: "UIAppFonts") as? [String])
        for face in faces {
            XCTAssertTrue(registered.contains(face), "\(face) not in UIAppFonts")
        }
        let license = try XCTUnwrap(Bundle.main.url(forResource: "OFL", withExtension: "txt"))
        let licenseText = try String(contentsOf: license, encoding: .utf8)
        XCTAssertTrue(licenseText.contains("SIL Open Font License"))
        XCTAssertTrue(licenseText.contains("Version 1.1"))
        XCTAssertTrue(licenseText.contains("Anomaly"))

        // Selecting OpenMono resolves the bundled face, not the mono
        // fallback, and it is actually monospaced.
        let font = EditorFontFamily.openMono.uiFont(size: 20)
        XCTAssertEqual(font.pointSize, 20)
        XCTAssertEqual(font.fontName, "OpenMono-Regular")
        XCTAssertEqual(font.familyName, "OpenMono")
        let ctFont = MetalEditorView.ctFont(from: font)
        let narrow = ("iiii" as NSString).size(withAttributes: [.font: font]).width
        let wide = ("WWWW" as NSString).size(withAttributes: [.font: font]).width
        XCTAssertEqual(narrow, wide, accuracy: 0.01)
        let glyphs = Array("abc019".utf16)
        var cgGlyphs = [CGGlyph](repeating: 0, count: glyphs.count)
        XCTAssertTrue(CTFontGetGlyphsForCharacters(ctFont, glyphs, &cgGlyphs, glyphs.count))
        XCTAssertFalse(cgGlyphs.contains(0), "OpenMono covers ASCII letters and digits")
    }

    func testUnknownNamedFamilyFallsBackToSystemMonospacedFont() {
        let fallback = EditorFontFamily.font(
            familyName: "No Such Kestrel Test Family", size: 20)
        let systemMono = UIFont.monospacedSystemFont(ofSize: 20, weight: .regular)
        XCTAssertEqual(fallback.pointSize, 20)
        XCTAssertEqual(fallback.fontName, systemMono.fontName)
        XCTAssertEqual(fallback.familyName, systemMono.familyName)
        XCTAssertNotEqual(fallback.fontName, "OpenMono-Regular")

        // nil (the systemMono case) takes the same monospaced path.
        let system = EditorFontFamily.font(familyName: nil, size: 20)
        XCTAssertEqual(system.fontName, systemMono.fontName)
        XCTAssertEqual(system.pointSize, 20)
    }

    func testScaledFontTracksDynamicTypeBase() {
        XCTAssertGreaterThan(EditorFontFamily.systemMono.scaledUIFont().pointSize, 0)
        XCTAssertGreaterThan(EditorFontFamily.menlo.scaledUIFont().pointSize, 0)
    }

    func testViewAppliesFamilyAndSizeTogether() {
        let view = MetalEditorView(text: "hello")
        view.preferredFontFamily = .menlo
        view.preferredPointSize = 22
        XCTAssertEqual(view.currentEditorPointSize, 22)
        view.preferredPointSize = nil
        XCTAssertGreaterThan(view.currentEditorPointSize, 0,
                             "Dynamic Type size after reset")
    }

    // MARK: - Pinch sizing

    func testPinchPlannerScalesAndClamps() {
        XCTAssertEqual(FontPinchPlanner.size(baseSize: 17, scale: 1.5), 25.5)
        XCTAssertEqual(FontPinchPlanner.size(baseSize: 17, scale: 1), 17)
        XCTAssertEqual(FontPinchPlanner.size(baseSize: 17, scale: 3),
                       EditorSettings.maximumFontSize)
        XCTAssertEqual(FontPinchPlanner.size(baseSize: 17, scale: 0.4),
                       EditorSettings.minimumFontSize)
    }

    func testPinchPlannerRejectsGarbageScales() {
        XCTAssertNil(FontPinchPlanner.size(baseSize: 17, scale: 0))
        XCTAssertNil(FontPinchPlanner.size(baseSize: 17, scale: -1))
        XCTAssertNil(FontPinchPlanner.size(baseSize: 17, scale: .nan))
        XCTAssertNil(FontPinchPlanner.size(baseSize: 17, scale: .infinity))
        XCTAssertNil(FontPinchPlanner.size(baseSize: .nan, scale: 1.2))
    }

    func testPinchPlannerEmissionThrottle() {
        XCTAssertTrue(FontPinchPlanner.shouldEmit(size: 18, lastEmitted: nil))
        XCTAssertFalse(FontPinchPlanner.shouldEmit(size: 17.4, lastEmitted: 17))
        XCTAssertTrue(FontPinchPlanner.shouldEmit(size: 17.5, lastEmitted: 17))
        XCTAssertTrue(FontPinchPlanner.shouldEmit(size: 16.5, lastEmitted: 17))
    }

    // MARK: - ⌘+ / ⌘− / ⌘0 chords

    private func uiCommand(input: String, flags: UIKeyModifierFlags) -> UIKeyCommand {
        UIKeyCommand(
            title: "", image: nil, action: #selector(UIView.resignFirstResponder),
            input: input, modifierFlags: flags, propertyList: nil,
            alternates: [], discoverabilityTitle: nil, attributes: [], state: .off)
    }

    func testFontChordsResolveFromEitherPlusSpelling() {
        XCTAssertEqual(
            EditorKeyCommands.binding(for: uiCommand(input: "=", flags: .command))?.action,
            .increaseFontSize)
        XCTAssertEqual(
            EditorKeyCommands.binding(for: uiCommand(input: "+", flags: .command))?.action,
            .increaseFontSize)
        XCTAssertEqual(
            EditorKeyCommands.binding(
                for: uiCommand(input: "+", flags: [.command, .shift]))?.action,
            .increaseFontSize, "⌘⇧+ (the shifted = cap) normalizes")
        XCTAssertEqual(
            EditorKeyCommands.binding(for: uiCommand(input: "-", flags: .command))?.action,
            .decreaseFontSize)
        XCTAssertEqual(
            EditorKeyCommands.binding(for: uiCommand(input: "0", flags: .command))?.action,
            .resetFontSize)
        XCTAssertNil(
            EditorKeyCommands.binding(for: uiCommand(input: "=", flags: []))?.action,
            "unmodified = stays text input")
    }

    func testFontChordsDiscoverabilityShowsOneIncreaseEntry() {
        let increases = EditorKeyCommands.all.filter { $0.action == .increaseFontSize }
        XCTAssertEqual(increases.count, 2, "both = and + spellings registered")
        // Both spellings carry the title (the keymap invariant:
        // every ⌘ binding is discoverable), so the hold-⌘ overlay
        // names the action whichever cap the user presses.
        XCTAssertTrue(increases.allSatisfy(\.isDiscoverable))
        XCTAssertTrue(increases.allSatisfy { $0.title == "Increase Font Size" })
        XCTAssertEqual(EditorKeyCommands.all.count, EditorKeyCommands.rawCount,
                       "every raw row still parses")
    }

    // MARK: - Vim mode palette

    func testVimModePaletteMapsEveryModeFamily() {
        let palette = VimModePalette.dracula
        XCTAssertEqual(palette.color(for: .normal), 0xFF79C6FF)
        XCTAssertEqual(palette.color(for: .insert), 0x50FA7BFF)
        XCTAssertEqual(palette.color(for: .visual), 0xBD93F9FF)
        XCTAssertEqual(palette.color(for: .visualLine), palette.color(for: .visual))
        XCTAssertEqual(palette.color(for: .visualBlock), palette.color(for: .visual))
        XCTAssertEqual(palette.color(for: .replace), 0xFF5555FF)
        XCTAssertEqual(palette.color(for: .select), 0xFFB86CFF)
        XCTAssertEqual(palette.color(for: .selectLine), palette.color(for: .select))
        XCTAssertEqual(palette.color(for: .selectBlock), palette.color(for: .select))
    }

    func testVimModePalettesAreVisuallyDistinct() {
        for palette in [VimModePalette.dracula, .kestrelDay, .highContrast] {
            let colors: Set<UInt32> = [
                palette.normal, palette.insert, palette.visual,
                palette.replace, palette.select,
            ]
            XCTAssertEqual(colors.count, 5, "all five mode colours differ")
        }
    }
}
