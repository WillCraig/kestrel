import XCTest

@testable import KestrelText

final class CoreTextShaperTests: XCTestCase {
    private func monoMetricTolerance(_ value: Float) -> Float {
        max(abs(value) * 0.05, 0.05)
    }

    // Concrete CoreText shaper: ASCII fast path matches MonospaceShaper metrics within tolerance.
    func testCoreTextShaperMatchesMonospaceMetricsForAscii() {
        let coreText = CoreTextMonospaceShaper()
        let monospace = MonospaceShaper()
        let font = FontKey.monospace()
        let lines = [
            "", "a", "abc", "let x = 1;", "hello world", "\tindented", "a\tbb\ncc",
            "  indented();",
        ]
        for size: Float in [10.0, 14.0, 20.0] {
            for line in lines {
                let ct = coreText.shape(line, font: font, size: size)
                let mono = monospace.shape(line, font: font, size: size)
                XCTAssertEqual(ct.clusters.count, mono.clusters.count, "\(line) @\(size)")
                XCTAssertEqual(ct.glyphs.count, mono.glyphs.count, "\(line) @\(size)")
                XCTAssertEqual(ct.runs.count, mono.runs.count, "\(line) @\(size)")
                XCTAssertEqual(ct.sourceCharCount, mono.sourceCharCount, "\(line) @\(size)")
                if ct.width > 0 || mono.width > 0 {
                    XCTAssertEqual(
                        ct.width, mono.width, accuracy: monoMetricTolerance(mono.width),
                        "\(line) @\(size)"
                    )
                }
                for (c, m) in zip(ct.clusters, mono.clusters) {
                    XCTAssertEqual(c.charRange, m.charRange, "\(line) @\(size)")
                    XCTAssertEqual(c.byteRange, m.byteRange, "\(line) @\(size)")
                }
                for col in 0...mono.sourceCharCount {
                    XCTAssertEqual(
                        ct.xForColumn(col),
                        mono.xForColumn(col),
                        accuracy: monoMetricTolerance(mono.xForColumn(col)),
                        "\(line) @\(size) col \(col)"
                    )
                }
                for cluster in ct.clusters {
                    let x = ct.xForColumn(cluster.charRange.lowerBound)
                    XCTAssertEqual(
                        ct.columnForX(x),
                        cluster.charRange.lowerBound,
                        "\(line) @\(size)"
                    )
                }
            }
        }

        let abc = coreText.shape("abc", font: font, size: 12.0)
        XCTAssertEqual(abc.glyphs.count, 3)
        XCTAssertTrue(abc.glyphs.allSatisfy { $0.glyphId != 0 })
    }

    func testCoreTextShaperUsesWidthModelForNonAsciiClusters() {
        let coreText = CoreTextMonospaceShaper()
        let monospace = MonospaceShaper()
        let font = FontKey.monospace()
        let line = "a中e\u{301}👨‍👩‍👧‍👦"
        let ct = coreText.shape(line, font: font, size: 12.0)
        let mono = monospace.shape(line, font: font, size: 12.0)
        XCTAssertEqual(ct.clusters.count, mono.clusters.count)
        for (c, m) in zip(ct.clusters, mono.clusters) {
            XCTAssertEqual(c.charRange, m.charRange)
            XCTAssertEqual(c.byteRange, m.byteRange)
            XCTAssertEqual(c.advance, m.advance, accuracy: monoMetricTolerance(m.advance))
        }
        XCTAssertEqual(ct.width, mono.width, accuracy: monoMetricTolerance(mono.width))
        for cluster in ct.clusters {
            let x = ct.xForColumn(cluster.charRange.lowerBound)
            XCTAssertEqual(ct.columnForX(x), cluster.charRange.lowerBound)
        }
    }

    func testCoreTextShaperMetricsAndSanitization() {
        let shaper = CoreTextMonospaceShaper()
        let font = FontKey.monospace()
        let metrics = shaper.fontMetrics(font, size: 12.0)
        XCTAssertGreaterThan(metrics.ascent, 0)
        XCTAssertGreaterThanOrEqual(metrics.descent, 0)
        XCTAssertEqual(metrics.lineHeight, metrics.ascent + metrics.descent, accuracy: 1e-4)
        XCTAssertGreaterThan(metrics.lineHeight, 6.0)
        XCTAssertLessThan(metrics.lineHeight, 24.0)

        let sanitized = shaper.shape("ab", font: font, size: Float.nan)
        let normal = shaper.shape("ab", font: font, size: DEFAULT_FONT_SIZE)
        XCTAssertEqual(sanitized.width, normal.width, accuracy: 1e-4)
        let defaulted = coreTextDefaultTolerance(normal.width)
        XCTAssertEqual(
            normal.width, 2.0 * DEFAULT_FONT_SIZE * DEFAULT_CHAR_WIDTH_RATIO,
            accuracy: defaulted
        )
    }

    private func coreTextDefaultTolerance(_ value: Float) -> Float {
        max(abs(value) * 0.05, 0.05)
    }

    func testCoreTextShaperTabWidthAndCacheIntegration() {
        let font = FontKey.monospace()
        let defaultShaper = CoreTextMonospaceShaper()
        let tabOne = defaultShaper.withTabWidth(1)
        let tabLine = tabOne.shape("a\tb", font: font, size: 12.0)
        let threeColumns = defaultShaper.shape("abc", font: font, size: 12.0)
        XCTAssertEqual(tabLine.width, threeColumns.width, accuracy: 0.1)

        let defaultTab = defaultShaper.shape("a\tb", font: font, size: 12.0)
        let fiveColumns = defaultShaper.shape("abcde", font: font, size: 12.0)
        XCTAssertEqual(defaultTab.width, fiveColumns.width, accuracy: 0.1)

        let cache = LayoutCache(capacity: 8)
        let first = cache.layout("CoreText", font: font, size: 14.0, shaper: defaultShaper)
        let second = cache.layout("CoreText", font: font, size: 14.0, shaper: defaultShaper)
        XCTAssertTrue(first === second)
        XCTAssertEqual(cache.stats.misses, 1)
        XCTAssertEqual(cache.stats.hits, 1)
    }
}
