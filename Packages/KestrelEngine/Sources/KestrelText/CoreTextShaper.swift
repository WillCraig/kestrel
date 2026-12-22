import CoreText
// Ported from docs/swift-rewrite-architecture.md §4.4
// Concrete CoreText-backed monospace shaper. Speaks bytes/scalar offsets, never String per glyph
// on the ASCII fast path; non-ASCII clusters use CoreText fallback shaping.
import Foundation

/// A concrete `Shaper` using CoreText for glyph IDs and metrics.
///
/// Cluster boundaries, advance widths, column snapping, and tab expansion follow the same
/// ported width model as `MonospaceShaper`, while glyph identifiers and vertical metrics come
/// from the resolved CoreText font (including fallback fonts for non-ASCII clusters).
public final class CoreTextMonospaceShaper: Shaper, @unchecked Sendable {
    public let tabWidth: Int

    /// Stable non-zero identity for a resolved CoreText font, used to keep
    /// its cached laid-out lines separate from the scalar-id MonospaceShaper
    /// (and other CTFonts) inside a shared `LayoutCache`.
    public static func fontIdentity(for font: CTFont) -> UInt64 {
        let hash = UInt64(CFHash(font))
        return hash == 0 ? 1 : hash
    }

    private struct FontCacheKey: Hashable {
        let family: String
        let weight: UInt16
        let italic: Bool
        let sizeBits: UInt32
    }

    private let lock = NSLock()
    private var fontCache: [FontCacheKey: CTFont] = [:]

    /// Creates a CoreText shaper with tab stops every `tabWidth` columns (minimum 1).
    public init(tabWidth: Int = DEFAULT_TAB_WIDTH) {
        self.tabWidth = max(tabWidth, 1)
    }

    /// Returns a copy configured with a different tab stop width.
    public func withTabWidth(_ tabWidth: Int) -> CoreTextMonospaceShaper {
        CoreTextMonospaceShaper(tabWidth: max(tabWidth, 1))
    }

    private func makeFont(_ key: FontKey, size: Float) -> CTFont {
        let sanitized = sanitizeFontSize(size)
        let cacheKey = FontCacheKey(
            family: key.family,
            weight: key.weight,
            italic: key.italic,
            sizeBits: sanitized.bitPattern
        )
        lock.lock()
        if let cached = fontCache[cacheKey] {
            lock.unlock()
            return cached
        }
        lock.unlock()

        let pointSize = CGFloat(sanitized)
        var font: CTFont
        if key.family == "monospace" {
            font =
                CTFontCreateUIFontForLanguage(.userFixedPitch, pointSize, nil)
                ?? CTFontCreateWithName("Menlo" as CFString, pointSize, nil)
        } else {
            font = CTFontCreateWithName(key.family as CFString, pointSize, nil)
        }
        var traits: CTFontSymbolicTraits = []
        if key.italic { traits.insert(.italicTrait) }
        if key.weight >= 600 { traits.insert(.boldTrait) }
        if !traits.isEmpty,
            let variant = CTFontCreateCopyWithSymbolicTraits(
                font, pointSize, nil, traits, traits
            )
        {
            font = variant
        }

        lock.lock()
        if let existing = fontCache[cacheKey] {
            lock.unlock()
            return existing
        }
        fontCache[cacheKey] = font
        lock.unlock()
        return font
    }

    private func columnAdvance(for font: CTFont) -> Float {
        var space: UniChar = 0x20
        var glyph: CGGlyph = 0
        if CTFontGetGlyphsForCharacters(font, &space, &glyph, 1) {
            var advance = CGSize.zero
            CTFontGetAdvancesForGlyphs(font, .horizontal, &glyph, &advance, 1)
            if advance.width.isFinite && advance.width > 0 {
                return Float(advance.width)
            }
        }
        let size = Float(CTFontGetSize(font))
        return sanitizeFontSize(size) * DEFAULT_CHAR_WIDTH_RATIO
    }

    /// CoreText glyph id for one non-ASCII cluster, using fallback shaping where needed.
    private func glyphId(for cluster: String, font: CTFont) -> UInt32 {
        let scalars = cluster.unicodeScalars
        if scalars.count == 1, let scalar = scalars.first, scalar.value <= 0xFFFF {
            var ch = UniChar(scalar.value)
            var glyph: CGGlyph = 0
            if CTFontGetGlyphsForCharacters(font, &ch, &glyph, 1), glyph != 0 {
                return UInt32(glyph)
            }
        }
        let attributes = [kCTFontAttributeName as String: font] as CFDictionary
        guard
            let attributed = CFAttributedStringCreate(nil, cluster as CFString, attributes)
        else {
            return 0
        }
        let line = CTLineCreateWithAttributedString(attributed)
        let runCount = CFArrayGetCount(CTLineGetGlyphRuns(line))
        for index in 0..<runCount {
            let rawRun = CFArrayGetValueAtIndex(CTLineGetGlyphRuns(line), index)
            let run = unsafeBitCast(rawRun, to: CTRun.self)
            if CTRunGetGlyphCount(run) > 0 {
                var glyph: CGGlyph = 0
                CTRunGetGlyphs(run, CFRange(location: 0, length: 1), &glyph)
                if glyph != 0 { return UInt32(glyph) }
            }
        }
        return 0
    }

    /// Resolves `fontKey` at sanitized `size` to the concrete CoreText font
    /// used for shaping/metrics (cached per font key and size bits).
    public func resolvedFont(_ font: FontKey, size: Float) -> CTFont {
        makeFont(font, size: size)
    }

    /// Advance of one display column for a resolved CoreText font.
    public func charAdvance(for font: CTFont) -> Float {
        columnAdvance(for: font)
    }

    /// Vertical metrics for a resolved CoreText font. Non-finite/non-positive
    /// fonts sanitize to the deterministic `FontMetrics(fromSize:)` fallback
    /// so frame primitives never inherit NaN metrics.
    public func fontMetrics(_ font: CTFont) -> FontMetrics {
        let ascent = Float(CTFontGetAscent(font))
        let descent = Float(CTFontGetDescent(font))
        if ascent.isFinite, descent.isFinite, ascent >= 0, descent >= 0,
            ascent + descent > 0
        {
            return FontMetrics(ascent: ascent, descent: descent)
        }
        return FontMetrics(fromSize: Float(CTFontGetSize(font)))
    }

    /// Shapes a line with an explicit resolved CTFont. The font's own glyph
    /// ids, column advance, and metrics are used; no font key lookup occurs.
    public func shape(_ line: String, resolvedFont font: CTFont) -> LaidOutLine {
        shape(line, resolvedFont: font, advancePerColumn: nil)
    }

    /// Shapes a line with an explicit resolved CTFont and a precomputed
    /// column advance (avoids re-reading the space glyph advance per row).
    public func shape(
        _ line: String,
        resolvedFont font: CTFont,
        advancePerColumn: Float?
    ) -> LaidOutLine {
        let advance: Float
        if let advancePerColumn, advancePerColumn.isFinite, advancePerColumn > 0 {
            advance = advancePerColumn
        } else {
            advance = columnAdvance(for: font)
        }
        if isASCIIString(line) {
            return withUTF8Bytes(line) { bytes in
                shapeASCII(line, bytes, font, advancePerColumn: advance)
            }
        }
        return shapeNonASCII(line, font: font, advancePerColumn: advance)
    }

    private func shapeASCII(_ line: String, _ bytes: UnsafeBufferPointer<UInt8>, _ font: CTFont,
                            advancePerColumn: Float)
        -> LaidOutLine
    {
        var chars = [UniChar](repeating: 0, count: bytes.count)
        for i in 0..<bytes.count {
            chars[i] = UniChar(bytes[i])
        }
        var ctGlyphs = [CGGlyph](repeating: 0, count: bytes.count)
        if !bytes.isEmpty {
            _ = CTFontGetGlyphsForCharacters(font, &chars, &ctGlyphs, bytes.count)
        }

        var clusters: [Cluster] = []
        var glyphs: [Glyph] = []
        clusters.reserveCapacity(bytes.count)
        glyphs.reserveCapacity(bytes.count)
        var x: Float = 0.0
        var columns = 0
        var i = 0
        while i < bytes.count {
            let b = bytes[i]
            if b == 0x0D || b == 0x0A {
                if b == 0x0D && i + 1 < bytes.count && bytes[i + 1] == 0x0A {
                    i += 2
                } else {
                    i += 1
                }
                continue
            }
            let glyphId = UInt32(ctGlyphs[i])
            if b == 0x09 {
                let tabCols = tabWidth - columns % tabWidth
                let advance = Float(tabCols) * advancePerColumn
                pushCluster(
                    &clusters, &glyphs,
                    charRange: i..<(i + 1), byteRange: i..<(i + 1),
                    x: x, advance: advance, glyphId: glyphId
                )
                x += advance
                columns += tabCols
                i += 1
                continue
            }
            if b >= 0x20 && b <= 0x7E {
                pushCluster(
                    &clusters, &glyphs,
                    charRange: i..<(i + 1), byteRange: i..<(i + 1),
                    x: x, advance: advancePerColumn, glyphId: glyphId
                )
                x += advancePerColumn
                columns += 1
                i += 1
                continue
            }
            // Remaining ASCII controls (including DEL) fold into the previous cluster.
            if !clusters.isEmpty {
                let last = clusters.count - 1
                clusters[last].charRange = clusters[last].charRange.lowerBound..<(i + 1)
                clusters[last].byteRange = clusters[last].byteRange.lowerBound..<(i + 1)
            } else {
                pushCluster(
                    &clusters, &glyphs,
                    charRange: i..<(i + 1), byteRange: i..<(i + 1),
                    x: x, advance: 0.0, glyphId: glyphId
                )
            }
            i += 1
        }

        let runs: [GlyphRun]
        if let last = clusters.last {
            runs = [
                GlyphRun(
                    charRange: 0..<last.charRange.upperBound,
                    byteRange: 0..<last.byteRange.upperBound,
                    glyphRange: 0..<glyphs.count,
                    clusterRange: 0..<clusters.count,
                    direction: .ltr
                )
            ]
        } else {
            runs = []
        }
        return LaidOutLine.fromParts(text: line, runs: runs, glyphs: glyphs, clusters: clusters)
    }

    public func shape(_ line: String, font fontKey: FontKey, size: Float) -> LaidOutLine {
        let font = makeFont(fontKey, size: size)
        return shape(line, resolvedFont: font, advancePerColumn: nil)
    }

    private func shapeNonASCII(
        _ line: String,
        font: CTFont,
        advancePerColumn: Float
    ) -> LaidOutLine {
        var clusters: [Cluster] = []
        var glyphs: [Glyph] = []
        var x: Float = 0.0
        var columns = 0
        var charIdx = 0

        for grapheme in splitGraphemes(line) {
            let charEnd = charIdx + grapheme.scalarCount
            if grapheme.text.unicodeScalars.allSatisfy({
                $0.value == 0x0A || $0.value == 0x0D
            }) {
                charIdx = charEnd
                continue
            }
            let glyphId = glyphId(for: grapheme.text, font: font)
            if grapheme.text == "\t" {
                let tabCols = tabWidth - columns % tabWidth
                let advance = Float(tabCols) * advancePerColumn
                pushCluster(
                    &clusters, &glyphs,
                    charRange: charIdx..<charEnd,
                    byteRange: grapheme.byteStart..<grapheme.byteEnd,
                    x: x, advance: advance, glyphId: glyphId
                )
                x += advance
                columns += tabCols
            } else {
                let widthCols = graphemeWidth(grapheme.text)
                if widthCols == 0 {
                    if !clusters.isEmpty {
                        let last = clusters.count - 1
                        clusters[last].charRange = clusters[last].charRange.lowerBound..<charEnd
                        clusters[last].byteRange =
                            clusters[last].byteRange.lowerBound..<grapheme.byteEnd
                    } else {
                        pushCluster(
                            &clusters, &glyphs,
                            charRange: charIdx..<charEnd,
                            byteRange: grapheme.byteStart..<grapheme.byteEnd,
                            x: x, advance: 0.0, glyphId: glyphId
                        )
                    }
                } else {
                    let advance = Float(widthCols) * advancePerColumn
                    pushCluster(
                        &clusters, &glyphs,
                        charRange: charIdx..<charEnd,
                        byteRange: grapheme.byteStart..<grapheme.byteEnd,
                        x: x, advance: advance, glyphId: glyphId
                    )
                    x += advance
                    columns += widthCols
                }
            }
            charIdx = charEnd
        }

        let runs: [GlyphRun]
        if let last = clusters.last {
            runs = [
                GlyphRun(
                    charRange: 0..<last.charRange.upperBound,
                    byteRange: 0..<last.byteRange.upperBound,
                    glyphRange: 0..<glyphs.count,
                    clusterRange: 0..<clusters.count,
                    direction: .ltr
                )
            ]
        } else {
            runs = []
        }
        return LaidOutLine.fromParts(text: line, runs: runs, glyphs: glyphs, clusters: clusters)
    }

    public func fontMetrics(_ font: FontKey, size: Float) -> FontMetrics {
        let resolved = makeFont(font, size: size)
        return fontMetrics(resolved)
    }
}
