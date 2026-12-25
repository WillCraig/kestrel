import CoreText
// Ported from docs/archive/swift-rewrite-slow-plan/swift-rewrite-architecture.md §4.4
// Concrete CoreText-backed monospace shaper. Speaks bytes/scalar offsets, never String per glyph
// on the ASCII fast path; non-ASCII clusters use CoreText fallback shaping.
import Foundation

/// A concrete `Shaper` using CoreText for glyph IDs and metrics.
///
/// Cluster boundaries, advance widths, column snapping, and tab expansion follow the same
/// ported width model as `MonospaceShaper`, while glyph identifiers, per-glyph CoreText
/// positions/advances, fallback-face metadata, and vertical metrics come from the resolved
/// CoreText font. Non-ASCII clusters emit every CTRun glyph (some clusters expand to multiple
/// glyphs); clusters containing fallback-face glyphs are marked `.fallback` so the direct
/// primary-font frame path reports them instead of painting them through the wrong CTFont.
///
/// Every shaped glyph also carries its resolved `GlyphFaceIdentity` (the actual primary or
/// fallback run `CTFont`). The identity is materialized once per shaped line for the primary
/// face (ASCII fast path and shared non-ASCII primary runs) and once per fallback CTRun; it is
/// not cached across non-ASCII fallback clusters yet, so per-line shaping now performs a small
/// amount of CoreText font-metadata work. Benchmark before claiming hot-path budgets; cache
/// fallback identity per line if profiling shows it matters.
public final class CoreTextMonospaceShaper: Shaper, @unchecked Sendable {
    public let tabWidth: Int

    private struct ShapedClusterGlyph {
        var glyphId: UInt32
        var x: Float
        var advance: Float
        var face: GlyphFace
        var faceIdentity: GlyphFaceIdentity
    }

    /// Stable non-zero identity for a resolved CoreText font, used to keep
    /// its cached laid-out lines separate from the scalar-id MonospaceShaper
    /// (and other CTFonts) inside a shared `LayoutCache`. `LayoutCache`
    /// validates CTFont identity with CFEqual on a hit; font variations and
    /// text matrices that compare equal intentionally share entries.
    /// Production cutover follow-up: explicit face identity if the app lets
    /// users select multiple variation/matrix faces with equal descriptors.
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

    /// Shapes one non-ASCII cluster through CoreText and returns every
    /// glyph in CTRun visual order with its line-relative x offset, advance,
    /// and primary/fallback face metadata. Glyph 0 (`.notdef`) is never
    /// emitted. `primaryIdentity` is materialized once per line so primary
    /// runs reuse it; only real fallback runs capture a fresh identity.
    private func shapedGlyphs(
        for cluster: String,
        font: CTFont,
        primaryIdentity: GlyphFaceIdentity
    ) -> [ShapedClusterGlyph] {
        let attributes = [kCTFontAttributeName as String: font] as CFDictionary
        guard
            let attributed = CFAttributedStringCreate(nil, cluster as CFString, attributes)
        else {
            return []
        }
        let line = CTLineCreateWithAttributedString(attributed)
        let rawRuns = CTLineGetGlyphRuns(line)
        let runCount = CFArrayGetCount(rawRuns)
        var out: [ShapedClusterGlyph] = []
        for runIndex in 0..<runCount {
            let rawRun = CFArrayGetValueAtIndex(rawRuns, runIndex)
            let run = unsafeBitCast(rawRun, to: CTRun.self)
            let count = CTRunGetGlyphCount(run)
            guard count > 0 else { continue }
            let range = CFRange(location: 0, length: count)
            var ctGlyphs = [CGGlyph](repeating: 0, count: count)
            var positions = [CGPoint](repeating: .zero, count: count)
            var advances = [CGSize](repeating: .zero, count: count)
            CTRunGetGlyphs(run, range, &ctGlyphs)
            CTRunGetPositions(run, range, &positions)
            CTRunGetAdvances(run, range, &advances)
            let runAttributes = CTRunGetAttributes(run) as NSDictionary
            let runFont = runAttributes[kCTFontAttributeName as String] as! CTFont
            let isPrimary = CFEqual(runFont, font)
            let face: GlyphFace = isPrimary ? .primary : .fallback
            let faceIdentity =
                isPrimary ? primaryIdentity : GlyphFaceIdentity(font: runFont)
            // Zero-advance (and negative-advance) glyphs are retained in
            // visual order; only .notdef/control placeholder ids are skipped.
            for index in 0..<count {
                let glyphId = UInt32(ctGlyphs[index])
                if glyphId == 0 || glyphId == 0xFFFF { continue }
                let rawX = Float(positions[index].x)
                let rawAdvance = Float(advances[index].width)
                out.append(
                    ShapedClusterGlyph(
                        glyphId: glyphId,
                        x: rawX.isFinite ? rawX : 0,
                        advance: rawAdvance.isFinite ? rawAdvance : 0,
                        face: face,
                        faceIdentity: faceIdentity))
            }
        }
        return out
    }

    private func appendPrimaryCluster(
        _ clusters: inout [Cluster],
        _ glyphs: inout [Glyph],
        charRange: Range<Int>,
        byteRange: Range<Int>,
        x: Float,
        advance: Float,
        glyphId: UInt32,
        faceIdentity: GlyphFaceIdentity
    ) {
        let clusterIndex = UInt32(clusters.count)
        clusters.append(
            Cluster(charRange: charRange, byteRange: byteRange, x: x, advance: advance))
        if glyphId != 0 && glyphId != 0xFFFF {
            glyphs.append(
                Glyph(
                    clusterIndex: clusterIndex, glyphId: glyphId, x: x, advance: advance,
                    face: .primary, faceIdentity: faceIdentity))
        }
    }

    private func appendShapedCluster(
        _ clusters: inout [Cluster],
        _ glyphs: inout [Glyph],
        text: String,
        charRange: Range<Int>,
        byteRange: Range<Int>,
        x: Float,
        advance: Float,
        font: CTFont,
        primaryIdentity: GlyphFaceIdentity
    ) {
        let clusterIndex = UInt32(clusters.count)
        clusters.append(
            Cluster(charRange: charRange, byteRange: byteRange, x: x, advance: advance))
        for shaped in shapedGlyphs(
            for: text, font: font, primaryIdentity: primaryIdentity)
        {
            glyphs.append(
                Glyph(
                    clusterIndex: clusterIndex, glyphId: shaped.glyphId,
                    x: x + shaped.x, advance: shaped.advance, face: shaped.face,
                    faceIdentity: shaped.faceIdentity))
        }
    }

    private func isControlGrapheme(_ text: String) -> Bool {
        text.unicodeScalars.allSatisfy { $0.properties.generalCategory == .control }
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
        shape(line, resolvedFont: font, advancePerColumn: columnAdvance(for: font))
    }

    /// Shapes a line with an explicit resolved CTFont and a column advance.
    /// The effective advance is validated here and included in the layout
    /// cache key by `LayoutCache.layoutCoreText`; kept internal so callers
    /// cannot bypass the cache-key/advance pairing.
    func shape(
        _ line: String,
        resolvedFont font: CTFont,
        advancePerColumn: Float
    ) -> LaidOutLine {
        let advance: Float
        if advancePerColumn.isFinite, advancePerColumn > 0 {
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
        let primaryIdentity = GlyphFaceIdentity(font: font)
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
                appendPrimaryCluster(
                    &clusters, &glyphs,
                    charRange: i..<(i + 1), byteRange: i..<(i + 1),
                    x: x, advance: advance, glyphId: glyphId,
                    faceIdentity: primaryIdentity
                )
                x += advance
                columns += tabCols
                i += 1
                continue
            }
            if b >= 0x20 && b <= 0x7E {
                appendPrimaryCluster(
                    &clusters, &glyphs,
                    charRange: i..<(i + 1), byteRange: i..<(i + 1),
                    x: x, advance: advancePerColumn, glyphId: glyphId,
                    faceIdentity: primaryIdentity
                )
                x += advancePerColumn
                columns += 1
                i += 1
                continue
            }
            // Remaining ASCII controls (including DEL) are zero-width: fold into
            // the previous cluster, or keep a leading zero-width cluster with no
            // glyph so NUL/control never emits glyph 0 (`.notdef`).
            if !clusters.isEmpty {
                let last = clusters.count - 1
                clusters[last].charRange = clusters[last].charRange.lowerBound..<(i + 1)
                clusters[last].byteRange = clusters[last].byteRange.lowerBound..<(i + 1)
            } else {
                pushEmptyCluster(
                    &clusters,
                    charRange: i..<(i + 1), byteRange: i..<(i + 1),
                    x: x, advance: 0.0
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
        return shape(line, resolvedFont: font)
    }

    private func shapeNonASCII(
        _ line: String,
        font: CTFont,
        advancePerColumn: Float
    ) -> LaidOutLine {
        var clusters: [Cluster] = []
        var glyphs: [Glyph] = []
        let primaryIdentity = GlyphFaceIdentity(font: font)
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
            if grapheme.text == "\t" {
                let tabCols = tabWidth - columns % tabWidth
                let advance = Float(tabCols) * advancePerColumn
                appendShapedCluster(
                    &clusters, &glyphs,
                    text: grapheme.text,
                    charRange: charIdx..<charEnd,
                    byteRange: grapheme.byteStart..<grapheme.byteEnd,
                    x: x, advance: advance, font: font,
                    primaryIdentity: primaryIdentity
                )
                x += advance
                columns += tabCols
            } else {
                let widthCols = graphemeWidth(grapheme.text)
                if widthCols == 0 {
                    if isControlGrapheme(grapheme.text) {
                        if !clusters.isEmpty {
                            let last = clusters.count - 1
                            clusters[last].charRange =
                                clusters[last].charRange.lowerBound..<charEnd
                            clusters[last].byteRange =
                                clusters[last].byteRange.lowerBound..<grapheme.byteEnd
                        } else {
                            pushEmptyCluster(
                                &clusters,
                                charRange: charIdx..<charEnd,
                                byteRange: grapheme.byteStart..<grapheme.byteEnd,
                                x: x, advance: 0.0
                            )
                        }
                    } else if !clusters.isEmpty {
                        let last = clusters.count - 1
                        clusters[last].charRange = clusters[last].charRange.lowerBound..<charEnd
                        clusters[last].byteRange =
                            clusters[last].byteRange.lowerBound..<grapheme.byteEnd
                    } else {
                        appendShapedCluster(
                            &clusters, &glyphs,
                            text: grapheme.text,
                            charRange: charIdx..<charEnd,
                            byteRange: grapheme.byteStart..<grapheme.byteEnd,
                            x: x, advance: 0.0, font: font,
                            primaryIdentity: primaryIdentity
                        )
                    }
                } else {
                    let advance = Float(widthCols) * advancePerColumn
                    appendShapedCluster(
                        &clusters, &glyphs,
                        text: grapheme.text,
                        charRange: charIdx..<charEnd,
                        byteRange: grapheme.byteStart..<grapheme.byteEnd,
                        x: x, advance: advance, font: font,
                        primaryIdentity: primaryIdentity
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
