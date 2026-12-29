import XCTest
import KestrelTheme

/// Exhaustive WCAG contrast audit for the three built-in themes
/// (issue #261). `Theme.contrastViolations` audits a subset of the
/// pairs that actually paint; this suite enumerates every
/// foreground/background pair the editor can produce and reports
/// *every* failing pair with its ratio, so a regression names the
/// exact colors instead of hiding behind the full UI audit.
///
/// Thresholds (WCAG 2.x): normal text needs AA 4.5:1
/// (`MIN_CONTRAST_AA`) — editor text, line numbers and scope-token
/// colors are all normal-size text, so the large-text 3:1 tier does
/// not apply to them. The caret and the diff-gutter markers are
/// non-text UI indicators (WCAG 1.4.11) and need 3:1
/// (`MIN_NON_TEXT_CONTRAST`).
///
/// Pair matrix (paint layers, per `KestrelEditor`'s frame builder):
/// - `ui.foreground` on background, current-line and gutter surfaces
///   (the fold placeholder falls back to it in the gutter).
/// - Selected text: `selectionForeground ?? foreground` on
///   `selectionBackground` — the model's own audit pair. Scope
///   colors are audited on background/current-line, the surfaces
///   unselected glyphs paint on.
/// - Line numbers on the gutter strip and the editor background.
///   (The gutter strip overpaints the current-line rect, so line
///   numbers never sit on `currentLineBackground`.)
/// - Caret on every surface it crosses at 3:1.
/// - Diff markers in the gutter at 3:1.
/// - Every scope rule's foreground on background and current-line.
///
/// Kestrel Day and Kestrel Night High Contrast must pass everything.
/// Kestrel Night is deliberately dim: its comment/line-number gray
/// and several hues on the current-line highlight fall below AA.
/// Those failures are pinned below with their measured ratios —
/// the pin is a ratchet, not an excuse: fixing a Night pair fails
/// this suite until the pin is removed, and any *new* failure
/// fails it immediately. Do not loosen a threshold or drop a pair
/// to make this pass; fix the theme (or re-pin with the new ratio
/// and say why in the PR).
final class ContrastAuditTests: XCTestCase {

    private struct PairResult {
        let label: String
        let foreground: Rgba
        let background: Rgba
        let ratio: Double
        let required: Double

        var ok: Bool { ratio + 1e-9 >= required }
        var failure: String {
            "\(label): \(foreground) on \(background) is "
                + "\(String(format: "%.2f", ratio)):1 (needs \(String(format: "%.1f", required)):1)"
        }
    }

    /// Every foreground/background pair the theme can paint.
    private func auditPairs(for theme: Theme) -> [PairResult] {
        var pairs: [PairResult] = []
        func add(_ label: String, _ fg: Rgba, _ bg: Rgba, _ required: Double) {
            pairs.append(PairResult(
                label: label, foreground: fg, background: bg,
                ratio: contrastRatio(fg, bg), required: required))
        }

        let ui = theme.ui
        let text = MIN_CONTRAST_AA
        add("ui.foreground/background", ui.foreground, ui.background, text)
        add("ui.foreground/currentLineBackground", ui.foreground, ui.currentLineBackground, text)
        add("ui.foreground/gutterBackground", ui.foreground, ui.gutterBackground, text)
        add(
            "ui.selectionForeground/selectionBackground",
            ui.selectionForeground ?? ui.foreground, ui.selectionBackground, text)
        add("ui.lineNumberForeground/gutterBackground", ui.lineNumberForeground, ui.gutterBackground, text)
        add("ui.lineNumberForeground/background", ui.lineNumberForeground, ui.background, text)
        add("ui.lineNumberActiveForeground/gutterBackground", ui.lineNumberActiveForeground, ui.gutterBackground, text)
        add("ui.lineNumberActiveForeground/background", ui.lineNumberActiveForeground, ui.background, text)

        for rule in theme.rules {
            guard let fg = rule.foreground else { continue }
            add("scope:\(rule.scope)/background", fg, ui.background, text)
            add("scope:\(rule.scope)/currentLineBackground", fg, ui.currentLineBackground, text)
        }

        let nonText = MIN_NON_TEXT_CONTRAST
        add("ui.caret/background", ui.caret, ui.background, nonText)
        add("ui.caret/currentLineBackground", ui.caret, ui.currentLineBackground, nonText)
        add("ui.caret/selectionBackground", ui.caret, ui.selectionBackground, nonText)
        add("ui.caret/gutterBackground", ui.caret, ui.gutterBackground, nonText)
        add("ui.diffAdded/gutterBackground", ui.diffAdded, ui.gutterBackground, nonText)
        add("ui.diffModified/gutterBackground", ui.diffModified, ui.gutterBackground, nonText)
        add("ui.diffDeleted/gutterBackground", ui.diffDeleted, ui.gutterBackground, nonText)
        return pairs
    }

    private func failures(for theme: Theme) -> [PairResult] {
        auditPairs(for: theme).filter { !$0.ok }
    }

    // MARK: - Enumeration completeness

    func testAuditEnumeratesEveryPaintablePairForEachBuiltin() {
        for theme in builtinThemes() {
            let pairs = auditPairs(for: theme)
            let scoped = theme.rules.filter { $0.foreground != nil }.count
            // 8 UI text pairs + 2 per colored scope rule + 7 non-text pairs.
            XCTAssertEqual(pairs.count, 8 + scoped * 2 + 7,
                           "\(theme.name): pair enumeration drifted from the matrix above")
            XCTAssertGreaterThan(scoped, 20, "\(theme.name): builtin must carry colored scope rules")
            for label in [
                "scope:comment/background",
                "scope:comment/currentLineBackground",
                "ui.caret/selectionBackground",
                "ui.diffDeleted/gutterBackground",
            ] {
                XCTAssertTrue(pairs.contains { $0.label == label },
                              "\(theme.name) is missing pair \(label)")
            }
        }
    }

    // MARK: - Themes that must fully pass

    func testKestrelDayPassesEveryPair() {
        let day = Theme.kestrelDay()
        let failed = failures(for: day)
        XCTAssertTrue(
            failed.isEmpty,
            "Kestrel Day contrast failures (\(failed.count)):\n"
                + failed.map(\.failure).joined(separator: "\n"))
    }

    func testKestrelNightHighContrastPassesEveryPair() {
        let hc = Theme.kestrelNightHighContrast()
        let failed = failures(for: hc)
        XCTAssertTrue(
            failed.isEmpty,
            "Kestrel Night High Contrast failures (\(failed.count)):\n"
                + failed.map(\.failure).joined(separator: "\n"))
    }

    // MARK: - Kestrel Night: pinned known failures (ratchet)

    /// The exact AA failures Kestrel Night ships today, with ratios.
    /// Anything outside this set — or a pinned pair drifting by more
    /// than rounding — fails the suite with every offender named.
    private let nightKnownFailures: [(label: String, ratio: Double)] = [
        ("ui.lineNumberForeground/gutterBackground", 3.03),
        ("ui.lineNumberForeground/background", 3.03),
        ("scope:comment/background", 3.03),
        ("scope:comment/currentLineBackground", 1.94),
        ("scope:keyword/currentLineBackground", 3.84),
        ("scope:operator/currentLineBackground", 3.84),
        ("scope:storage/currentLineBackground", 3.84),
        ("scope:entity.name.tag/currentLineBackground", 3.84),
        ("scope:constant.numeric/currentLineBackground", 3.79),
        ("scope:variable.parameter/currentLineBackground", 4.26),
        ("scope:parameter/currentLineBackground", 4.26),
        ("scope:macro/currentLineBackground", 2.91),
        ("scope:entity.name.constant.macro/currentLineBackground", 2.91),
        ("scope:invalid/currentLineBackground", 2.91),
        ("scope:error/currentLineBackground", 2.91),
    ]

    func testKestrelNightHasNoContrastFailuresBeyondThePinnedSet() {
        let night = Theme.kestrelNight()
        let failed = failures(for: night)
        let failedByLabel = Dictionary(uniqueKeysWithValues: failed.map { ($0.label, $0) })

        var problems: [String] = []
        for failure in failed where !nightKnownFailures.contains(where: { $0.label == failure.label }) {
            problems.append("NEW failure not in the pinned set: \(failure.failure)")
        }
        for pinned in nightKnownFailures {
            guard let actual = failedByLabel[pinned.label] else {
                problems.append(
                    "pinned failure \(pinned.label) now passes — remove it from nightKnownFailures")
                continue
            }
            if abs(actual.ratio - pinned.ratio) > 0.011 {
                problems.append(
                    "pinned failure \(pinned.label) drifted: was \(pinned.ratio):1, "
                        + "now \(actual.failure) — fix the theme or re-pin with a reason")
            }
        }

        XCTAssertTrue(
            problems.isEmpty,
            "Kestrel Night contrast audit:\n" + problems.joined(separator: "\n")
                + "\nAll current failures:\n"
                + failed.map(\.failure).joined(separator: "\n"))
    }

    func testKestrelNightCoreTextAndIndicatorsPass() {
        // The dim-by-design failures must not mask a regression in
        // the pairs that carry everyday reading: plain foreground,
        // selection, active line number, caret and diff markers.
        let night = Theme.kestrelNight()
        let failedLabels = Set(failures(for: night).map(\.label))
        for label in [
            "ui.foreground/background",
            "ui.foreground/currentLineBackground",
            "ui.foreground/gutterBackground",
            "ui.selectionForeground/selectionBackground",
            "ui.lineNumberActiveForeground/gutterBackground",
            "ui.lineNumberActiveForeground/background",
            "ui.caret/background",
            "ui.caret/currentLineBackground",
            "ui.caret/selectionBackground",
            "ui.caret/gutterBackground",
            "ui.diffAdded/gutterBackground",
            "ui.diffModified/gutterBackground",
            "ui.diffDeleted/gutterBackground",
        ] {
            XCTAssertFalse(failedLabels.contains(label), "Kestrel Night regressed: \(label)")
        }
    }

    // MARK: - Failure reporting

    func testAuditReportsEveryFailureWithItsRatio() {
        // A theme whose foreground equals its background must be
        // named with its measured 1.00:1 ratio, not swallowed.
        var theme = Theme.kestrelNight()
        theme.ui.foreground = theme.ui.background
        let failed = failures(for: theme)
        let foregroundFailures = failed.filter { $0.label.hasPrefix("ui.foreground/") }
        XCTAssertEqual(foregroundFailures.count, 3, "\(failed.map(\.failure))")
        // Background and gutter share a color in Kestrel Night, so
        // those pairs collapse to 1.00:1; the current-line surface
        // is a different color and measures 1.56:1. Every failure
        // must name its own measured ratio and threshold.
        let expectedRatios: [String: String] = [
            "ui.foreground/background": "1.00:1",
            "ui.foreground/gutterBackground": "1.00:1",
            "ui.foreground/currentLineBackground": "1.56:1",
        ]
        for failure in foregroundFailures {
            XCTAssertTrue(
                failure.failure.contains(expectedRatios[failure.label] ?? "?"),
                failure.failure)
            XCTAssertTrue(failure.failure.contains("needs 4.5:1"), failure.failure)
            XCTAssertTrue(failure.failure.contains(failure.foreground.toHex()), failure.failure)
            XCTAssertTrue(failure.failure.contains(failure.background.toHex()), failure.failure)
        }
    }
}
