// Ported from core/crates/text/src/layout.rs
// Line layout: Shaper, monospace fallback shaper, LRU line-layout cache, hit-testing.
import CoreText
import Foundation

/// Default number of lines kept in a `LayoutCache`.
public let DEFAULT_LAYOUT_CACHE_CAPACITY = 512

/// Font size substituted when a caller passes a non-finite or non-positive size.
public let DEFAULT_FONT_SIZE: Float = 12.0

/// Default advance of one monospace column as a fraction of the font size.
public let DEFAULT_CHAR_WIDTH_RATIO: Float = 0.6

/// Default tab stop width, in columns, for `MonospaceShaper`.
public let DEFAULT_TAB_WIDTH = 4

/// Returns `size` if it is finite and positive, otherwise `DEFAULT_FONT_SIZE`.
public func sanitizeFontSize(_ size: Float) -> Float {
    if size.isFinite && size > 0.0 { return size }
    return DEFAULT_FONT_SIZE
}

let FNV_OFFSET_BASIS: UInt64 = 0xcbf2_9ce4_8422_2325
let FNV_PRIME: UInt64 = 0x0000_0100_0000_01b3

func fnvHashBytes(_ seed: UInt64, _ bytes: [UInt8]) -> UInt64 {
    var h = seed
    for b in bytes {
        h ^= UInt64(b)
        h = h &* FNV_PRIME
    }
    return h
}

/// FNV-1a-style content hash, mixed with the length and 8-byte chunks plus final avalanche.
func hashContent(_ content: String) -> UInt64 {
    let bytes = Array(content.utf8)
    var lengthLE = UInt64(bytes.count).littleEndian
    let lengthBytes = withUnsafeBytes(of: &lengthLE) { Array($0) }
    var h = fnvHashBytes(FNV_OFFSET_BASIS, lengthBytes)
    var chunkStart = 0
    while chunkStart + 8 <= bytes.count {
        var chunk: UInt64 = 0
        for j in 0..<8 {
            chunk |= UInt64(bytes[chunkStart + j]) << UInt64(8 * j)
        }
        h ^= chunk
        h = h &* FNV_PRIME
        chunkStart += 8
    }
    let tailCount = bytes.count - chunkStart
    if tailCount > 0 {
        var last: UInt64 = 0
        for j in 0..<tailCount {
            last |= UInt64(bytes[chunkStart + j]) << UInt64(8 * j)
        }
        h ^= last ^ (UInt64(tailCount) << 56)
        h = h &* FNV_PRIME
    }
    h ^= h >> 33
    h = h &* 0xff51_afd7_ed55_8ccd
    h ^= h >> 33
    return h
}

/// Identifies a font face (family, weight, slant) independent of size.
public struct FontKey: Hashable, Sendable {
    public let family: String
    public let weight: UInt16
    public let italic: Bool

    public init() {
        self = FontKey.monospace()
    }

    init(family: String, weight: UInt16, italic: Bool) {
        self.family = family
        self.weight = weight
        self.italic = italic
    }

    /// A key for the generic monospace face (`"monospace"`, weight 400, upright).
    public static func monospace() -> FontKey {
        FontKey("monospace")
    }

    /// A key for `family` at CSS-ish weight 400, upright.
    public init(_ family: String) {
        self.family = family
        self.weight = 400
        self.italic = false
    }

    public static func new(_ family: String) -> FontKey {
        FontKey(family)
    }

    /// Sets the weight, clamped to `100...900` (Thin...Black).
    public func withWeight(_ weight: Int) -> FontKey {
        let clamped = min(max(weight, 100), 900)
        return FontKey(family: family, weight: UInt16(clamped), italic: italic)
    }

    /// Sets or clears the italic slant.
    public func withItalic(_ italic: Bool) -> FontKey {
        FontKey(family: family, weight: weight, italic: italic)
    }

    /// Whether this face is italic.
    public var isItalic: Bool { italic }

    /// 64-bit hash of every field, used inside the cache key.
    func hash64() -> UInt64 {
        var h = fnvHashBytes(FNV_OFFSET_BASIS, Array(family.utf8))
        h = fnvHashBytes(h, [0xff])
        h = fnvHashBytes(h, [UInt8(weight & 0xff), UInt8(weight >> 8)])
        h = fnvHashBytes(h, [italic ? 1 : 0])
        h ^= h >> 33
        return h
    }
}

/// Text direction of a glyph run.
public enum Direction: Hashable {
    case ltr
    case rtl
}

/// Vertical font metrics at one size, in points.
public struct FontMetrics: Equatable {
    /// Distance from the baseline to the top of the line box.
    public var ascent: Float
    /// Distance from the baseline to the bottom of the line box.
    public var descent: Float

    public init(ascent: Float, descent: Float) {
        self.ascent = ascent
        self.descent = descent
    }

    /// Metrics for `size` with no platform font to consult: ascent 80%, descent 20%.
    public init(fromSize size: Float) {
        let size = sanitizeFontSize(size)
        self.init(ascent: size * 0.8, descent: size * 0.2)
    }

    /// Total line-box height, `ascent + descent`.
    public var lineHeight: Float { ascent + descent }
}

/// Which face produced a shaped glyph. The direct-frame renderer/atlas is
/// keyed by one primary `CTFont`; fallback-face glyphs must never be painted
/// through that primary font.
public enum GlyphFace: Equatable, Sendable {
    case primary
    case fallback
}

/// Stable, Equatable/Hashable identity of a resolved CoreText font face
/// sufficient to select or recreate the `CTFont` for a glyph during
/// rendering (for example a per-face glyph atlas key).
///
/// Captures the CoreText PostScript name, sanitized point size (via
/// `sanitizeFontSize`), symbolic traits, 2D font matrix, and any variation
/// axis identifiers/values. It intentionally excludes CF/CTFont object
/// identity so independently resolved fonts for the same face and size
/// compare equal across shaping calls; primary and fallback faces differ by
/// `postScriptName` in practice. All fields are immutable and normalized in
/// `init` (finite point size/matrix/variation values, numeric-axis-sorted
/// deduplicated variations) so Equatable/Hashable invariants cannot be
/// broken by later mutation.
///
/// The variation dictionary is captured with numeric NSNumber axis
/// identifiers (the form CoreText returns and `kCTFontVariationAttribute`
/// expects); recreation applies those axes, classic bold/italic traits, and
/// the matrix, then validates the recreated font by capturing its identity
/// and requiring exact equality with `self`. Callers must handle a nil
/// `resolvedFont()` result instead of drawing through a wrong/substituted
/// face.
///
/// Limitation: exotic font descriptors are identified by the captured fields
/// only (PostScript name, sanitized point size, symbolic traits, matrix, and
/// variation axis identifiers/values). Descriptor attributes not represented
/// in those fields (for example feature-settings dictionaries) are not
/// captured, and `resolvedFont()` validation compares only the captured
/// identity fields; callers that rely on such attributes must track them
/// separately.
/// Hidden system UI faces (PostScript names beginning with `.`, for
/// example `.PingFangUITextSC-Regular`, `.AppleColorEmojiUI`,
/// `.AppleSDGothicNeoI-Regular`, `.SFDevanagari-Regular`) cannot be
/// recreated with `CTFontCreateWithName` — CoreText substitutes a
/// fallback face — but can be recreated from the original descriptor.
/// `GlyphFaceIdentity` keeps a small process-wide cache of the exact
/// hidden `CTFont` instances it captures so `resolvedFont()` can return
/// a validated copy instead of dropping CJK/emoji fallback glyphs.
private final class HiddenFontIdentityCache: @unchecked Sendable {
    static let shared = HiddenFontIdentityCache()
    private let lock = NSLock()
    private var fonts: [GlyphFaceIdentity: CTFont] = [:]

    func store(_ identity: GlyphFaceIdentity, font: CTFont) {
        lock.lock()
        defer { lock.unlock() }
        if fonts.count > 512 { fonts.removeAll(keepingCapacity: true) }
        fonts[identity] = font
    }

    func font(for identity: GlyphFaceIdentity) -> CTFont? {
        lock.lock()
        defer { lock.unlock() }
        return fonts[identity]
    }
}

public struct GlyphFaceIdentity: Equatable, Hashable, Sendable {
    /// 2D affine font matrix components (`a b c d tx ty`). Fields are
    /// immutable and normalized in `init` so equality/hashing invariants
    /// cannot be broken by later mutation (for example assigning NaN).
    public struct Matrix: Equatable, Hashable, Sendable {
        public let a: Float
        public let b: Float
        public let c: Float
        public let d: Float
        public let tx: Float
        public let ty: Float

        public static let identity = Matrix()

        public init(
            a: Float = 1, b: Float = 0, c: Float = 0, d: Float = 1,
            tx: Float = 0, ty: Float = 0
        ) {
            self.a = a.isFinite ? a : 1
            self.b = b.isFinite ? b : 0
            self.c = c.isFinite ? c : 0
            self.d = d.isFinite ? d : 1
            self.tx = tx.isFinite ? tx : 0
            self.ty = ty.isFinite ? ty : 0
        }

        public var isIdentity: Bool {
            self == .identity
        }
    }

    /// One CoreText variation axis assignment.
    ///
    /// CoreText identifies variation axes by numeric `NSNumber` four-char
    /// codes (for example `2003265652` = `"wght"`), and
    /// `kCTFontVariationAttribute` requires those numeric keys. The
    /// canonical storage is therefore `axisIdentifier`; `axis`/`axisTag`
    /// are display/convenience views only.
    public struct Variation: Equatable, Hashable, Sendable {
        public let axisIdentifier: UInt32
        public let value: Double

        public init(axisIdentifier: UInt32, value: Double) {
            self.axisIdentifier = axisIdentifier
            self.value = value.isFinite ? value : 0
        }

        /// Convenience initializer accepting a four-character CoreText axis
        /// tag (for example `"wght"`) or a decimal numeric identifier.
        ///
        /// Four-byte input is always interpreted as a tag first, so an
        /// ambiguous four-digit string like `"1234"` is packed as ASCII tag
        /// `0x31323334` rather than parsed as the number 1234. Use the
        /// canonical `init(axisIdentifier:value:)` to avoid that ambiguity.
        public init(axis: String, value: Double) {
            let bytes = Array(axis.utf8)
            let identifier: UInt32
            if bytes.count == 4 {
                identifier = bytes.reduce(UInt32(0)) {
                    ($0 << 8) | UInt32($1)
                }
            } else if let parsed = UInt32(axis) {
                identifier = parsed
            } else {
                preconditionFailure(
                    "variation axis must be a 4-byte tag or numeric identifier")
            }
            self.init(axisIdentifier: identifier, value: value)
        }

        /// Four-character tag when the identifier is printable ASCII
        /// (for example `"wght"`), otherwise nil.
        public var axisTag: String? {
            let bytes: [UInt8] = [
                UInt8((axisIdentifier >> 24) & 0xFF),
                UInt8((axisIdentifier >> 16) & 0xFF),
                UInt8((axisIdentifier >> 8) & 0xFF),
                UInt8(axisIdentifier & 0xFF),
            ]
            guard bytes.allSatisfy({ $0 >= 0x20 && $0 <= 0x7E }) else {
                return nil
            }
            return String(bytes: bytes, encoding: .ascii)
        }

        /// Display form of the axis: its four-character tag when printable,
        /// otherwise its numeric identifier.
        public var axis: String {
            axisTag ?? String(axisIdentifier)
        }
    }

    /// Resolved CoreText PostScript face name (for example `Menlo-Regular`
    /// or `PingFangSC-Regular`). Immutable so normalized equality/hash
    /// invariants hold for the lifetime of the value.
    public let postScriptName: String
    /// Sanitized point size in points.
    public let pointSize: Float
    /// Raw `CTFontSymbolicTraits` value.
    public let symbolicTraits: UInt32
    /// Normalized font matrix.
    public let matrix: Matrix
    /// Unique variation axis assignments sorted by numeric axis identifier;
    /// later duplicate entries to `init` override earlier ones.
    public let variations: [Variation]

    public init(
        postScriptName: String,
        pointSize: Float,
        symbolicTraits: UInt32 = 0,
        matrix: Matrix = .identity,
        variations: [Variation] = []
    ) {
        self.postScriptName = postScriptName
        self.pointSize = sanitizeFontSize(pointSize)
        self.symbolicTraits = symbolicTraits
        self.matrix = matrix
        var byAxis: [UInt32: Double] = [:]
        for variation in variations {
            byAxis[variation.axisIdentifier] = variation.value
        }
        self.variations = byAxis.keys.sorted().map { axisIdentifier in
            Variation(
                axisIdentifier: axisIdentifier,
                value: byAxis[axisIdentifier] ?? 0)
        }
    }

    /// Captures the resolved face identity of a concrete `CTFont`.
    /// CoreText variation dictionaries use numeric `NSNumber` axis keys;
    /// those identifiers are preserved directly and sorted numerically.
    public init(font: CTFont) {
        let name = CTFontCopyPostScriptName(font) as String
        let size = sanitizeFontSize(Float(CTFontGetSize(font)))
        let traits = CTFontGetSymbolicTraits(font).rawValue
        let m = CTFontGetMatrix(font)
        let matrix = Matrix(
            a: Float(m.a), b: Float(m.b), c: Float(m.c),
            d: Float(m.d), tx: Float(m.tx), ty: Float(m.ty))
        var variations: [Variation] = []
        if let raw = CTFontCopyVariation(font) {
            let dict = raw as NSDictionary
            for (rawKey, rawValue) in dict {
                guard let keyNumber = rawKey as? NSNumber,
                    let valueNumber = rawValue as? NSNumber
                else { continue }
                let rawIdentifier = keyNumber.uint64Value
                guard rawIdentifier <= UInt64(UInt32.max) else { continue }
                variations.append(
                    Variation(
                        axisIdentifier: UInt32(rawIdentifier),
                        value: valueNumber.doubleValue))
            }
        }
        self.init(
            postScriptName: name,
            pointSize: size,
            symbolicTraits: traits,
            matrix: matrix,
            variations: variations)
        if name.hasPrefix(".") {
            // Hidden system UI faces carry descriptor state that is not
            // representable by PostScript name alone; retain the exact
            // captured font so `resolvedFont()` can hand it back.
            HiddenFontIdentityCache.shared.store(self, font: font)
        }
    }

    /// Recreates a font validated against the captured identity fields
    /// (PostScript name, sanitized point size, numeric variation axes,
    /// classic bold/italic traits, and matrix), or returns nil when CoreText
    /// cannot reproduce those captured fields.
    ///
    /// Recreation is validated by re-reading the candidate font into a
    /// `GlyphFaceIdentity` and requiring exact equality with `self`
    /// (PostScript name, point size, traits, matrix, and variations). This
    /// prevents silently returning a substituted face (for example
    /// Helvetica for an unresolvable custom PS name) or a wrong variation
    /// instance; attributes outside those captured fields are not checked.
    public func resolvedFont() -> CTFont? {
        if postScriptName.hasPrefix("."),
            let cached = HiddenFontIdentityCache.shared.font(for: self),
            GlyphFaceIdentity(font: cached) == self
        {
            return cached
        }
        let size = CGFloat(pointSize)
        var matrix = CGAffineTransform(
            a: CGFloat(self.matrix.a), b: CGFloat(self.matrix.b),
            c: CGFloat(self.matrix.c), d: CGFloat(self.matrix.d),
            tx: CGFloat(self.matrix.tx), ty: CGFloat(self.matrix.ty))
        var font = CTFontCreateWithName(
            postScriptName as CFString, size, &matrix)
        if !variations.isEmpty {
            let baseDescriptor = CTFontCopyFontDescriptor(font)
            var variationDict: [NSNumber: NSNumber] = [:]
            for variation in variations {
                variationDict[NSNumber(value: variation.axisIdentifier)] =
                    NSNumber(value: variation.value)
            }
            let attributes: [String: Any] = [
                kCTFontVariationAttribute as String: variationDict
            ]
            let descriptor = CTFontDescriptorCreateCopyWithAttributes(
                baseDescriptor, attributes as CFDictionary)
            font = CTFontCreateCopyWithAttributes(
                font, size, &matrix, descriptor)
        }
        let classicMask =
            CTFontSymbolicTraits.boldTrait.rawValue
            | CTFontSymbolicTraits.italicTrait.rawValue
        let classicTraits = symbolicTraits & classicMask
        if classicTraits != 0 {
            guard
                let variant = CTFontCreateCopyWithSymbolicTraits(
                    font, size, &matrix,
                    CTFontSymbolicTraits(rawValue: classicTraits),
                    CTFontSymbolicTraits(rawValue: classicMask))
            else { return nil }
            font = variant
        }
        guard GlyphFaceIdentity(font: font) == self else { return nil }
        return font
    }
}

/// One shaped glyph. Glyphs are stored in CoreText visual order (a cluster
/// may emit multiple glyphs whose x offsets/advances are not monotonic, e.g.
/// negative combining advances).
///
/// Equatable includes `faceIdentity`: a CoreText-shaped glyph carrying a
/// resolved face is not equal to a hand-built legacy glyph with the same
/// `clusterIndex`/`glyphId`/position/advance but nil `faceIdentity`.
public struct Glyph: Equatable {
    /// Index into `LaidOutLine.clusters` of the cluster this glyph belongs to.
    public var clusterIndex: UInt32
    /// Shaper-specific glyph identifier.
    public var glyphId: UInt32
    /// Pen x of the glyph's origin, in points from the line start.
    public var x: Float
    /// Horizontal advance of this glyph, in points.
    public var advance: Float
    /// Face that shaped this glyph (`fallback` glyphs are excluded from the
    /// legacy primary-font frame path and reported as unsupported spans
    /// unless the opt-in per-face frame mode carries their identity).
    public var face: GlyphFace
    /// Resolved CoreText face identity that actually shaped this glyph
    /// (primary or fallback run font). Nil for the deterministic scalar-id
    /// `MonospaceShaper`, which has no CoreText face.
    public var faceIdentity: GlyphFaceIdentity?

    public init(
        clusterIndex: UInt32,
        glyphId: UInt32,
        x: Float,
        advance: Float,
        face: GlyphFace = .primary,
        faceIdentity: GlyphFaceIdentity? = nil
    ) {
        self.clusterIndex = clusterIndex
        self.glyphId = glyphId
        self.x = x
        self.advance = advance
        self.face = face
        self.faceIdentity = faceIdentity
    }
}

/// A maximal run of glyphs sharing font, size, and direction.
public struct GlyphRun: Equatable {
    public var charRange: Range<Int>
    public var byteRange: Range<Int>
    public var glyphRange: Range<Int>
    public var clusterRange: Range<Int>
    public var direction: Direction

    public init(
        charRange: Range<Int>,
        byteRange: Range<Int>,
        glyphRange: Range<Int>,
        clusterRange: Range<Int>,
        direction: Direction
    ) {
        self.charRange = charRange
        self.byteRange = byteRange
        self.glyphRange = glyphRange
        self.clusterRange = clusterRange
        self.direction = direction
    }
}

/// A cluster: source characters that shape together, with their visual extent.
public struct Cluster: Equatable {
    public var charRange: Range<Int>
    public var byteRange: Range<Int>
    public var x: Float
    public var advance: Float

    public init(charRange: Range<Int>, byteRange: Range<Int>, x: Float, advance: Float) {
        self.charRange = charRange
        self.byteRange = byteRange
        self.x = x
        self.advance = advance
    }
}

/// One laid-out line: the shaped result of a single source line at one font/size.
public final class LaidOutLine: Equatable {
    public let text: String
    public let runs: [GlyphRun]
    public let glyphs: [Glyph]
    public let clusters: [Cluster]
    public let width: Float
    public let sourceCharCount: Int

    /// Returns the invariant violation message for candidate parts, or nil when valid.
    /// `fromParts` traps with this message; tests use this to check the contract without crashing.
    static func invariantViolation(
        runs: [GlyphRun],
        glyphs: [Glyph],
        clusters: [Cluster]
    ) -> String? {
        if !glyphs.allSatisfy({ Int($0.clusterIndex) < clusters.count }) {
            return "glyph cluster_index out of bounds"
        }
        if !clusters.allSatisfy({
            $0.charRange.lowerBound < $0.charRange.upperBound
                && $0.byteRange.lowerBound < $0.byteRange.upperBound
        }) {
            return "cluster ranges must be non-empty"
        }
        if !runs.allSatisfy({
            $0.glyphRange.upperBound <= glyphs.count
                && $0.clusterRange.upperBound <= clusters.count
        }) {
            return "run ranges out of bounds"
        }
        return nil
    }

    /// Builds a laid-out line from shaped parts; checks invariants in every profile.
    public static func fromParts(
        text: String,
        runs: [GlyphRun],
        glyphs: [Glyph],
        clusters: [Cluster]
    ) -> LaidOutLine {
        if let violation = invariantViolation(runs: runs, glyphs: glyphs, clusters: clusters) {
            preconditionFailure(violation)
        }
        var width: Float = 0.0
        for cluster in clusters {
            let end = cluster.x + cluster.advance
            if end > width { width = end }
        }
        return LaidOutLine(
            text: text,
            runs: runs,
            glyphs: glyphs,
            clusters: clusters,
            width: width,
            sourceCharCount: text.unicodeScalars.count
        )
    }

    private init(
        text: String,
        runs: [GlyphRun],
        glyphs: [Glyph],
        clusters: [Cluster],
        width: Float,
        sourceCharCount: Int
    ) {
        self.text = text
        self.runs = runs
        self.glyphs = glyphs
        self.clusters = clusters
        self.width = width
        self.sourceCharCount = sourceCharCount
    }

    public static func == (lhs: LaidOutLine, rhs: LaidOutLine) -> Bool {
        lhs === rhs
            || (lhs.text == rhs.text && lhs.runs == rhs.runs && lhs.glyphs == rhs.glyphs
                && lhs.clusters == rhs.clusters && lhs.width == rhs.width
                && lhs.sourceCharCount == rhs.sourceCharCount)
    }

    /// The x coordinate of the caret for char column `column`.
    public func xForColumn(_ column: Int) -> Float {
        guard let last = clusters.last else { return 0.0 }
        if column >= last.charRange.upperBound {
            return width
        }
        var lo = 0
        var hi = clusters.count
        while lo < hi {
            let mid = (lo + hi) >> 1
            if clusters[mid].charRange.lowerBound <= column {
                lo = mid + 1
            } else {
                hi = mid
            }
        }
        if lo == 0 {
            return clusters[0].x
        }
        let cluster = clusters[lo - 1]
        if column >= cluster.charRange.upperBound {
            return cluster.x + cluster.advance
        }
        return cluster.x
    }

    /// The char column nearest to x-coordinate `x`.
    public func columnForX(_ x: Float) -> Int {
        guard let first = clusters.first else { return 0 }
        if !(x > first.x) {
            return first.charRange.lowerBound
        }
        if x >= width {
            return clusters.last!.charRange.upperBound
        }
        var lo = 0
        var hi = clusters.count
        while lo < hi {
            let mid = (lo + hi) >> 1
            let c = clusters[mid]
            if c.x + c.advance <= x {
                lo = mid + 1
            } else {
                hi = mid
            }
        }
        guard lo < clusters.count else {
            return clusters.last!.charRange.upperBound
        }
        let cluster = clusters[lo]
        if cluster.advance <= 0.0 || x < cluster.x + cluster.advance * 0.5 {
            return cluster.charRange.lowerBound
        }
        return cluster.charRange.upperBound
    }

    /// Caret x for char column `column`; alias of `xForColumn`.
    public func caretXForColumn(_ column: Int) -> Float {
        xForColumn(column)
    }

    /// Char column nearest to x; alias of `columnForX`.
    public func columnAtX(_ x: Float) -> Int {
        columnForX(x)
    }
}

/// Turns a source line into a `LaidOutLine`.
public protocol Shaper {
    /// Shapes `line` in `font` at point `size`.
    func shape(_ line: String, font: FontKey, size: Float) -> LaidOutLine

    /// Vertical metrics of `font` at `size`.
    func fontMetrics(_ font: FontKey, size: Float) -> FontMetrics
}

extension Shaper {
    public func fontMetrics(_ font: FontKey, size: Float) -> FontMetrics {
        FontMetrics(fromSize: size)
    }
}

/// A monospace shaper for tests, benches, and non-iOS platforms.
public struct MonospaceShaper: Shaper, Equatable {
    public let charWidthRatio: Float
    public let tabWidth: Int

    /// A shaper with ratio `DEFAULT_CHAR_WIDTH_RATIO` and tab stops every `DEFAULT_TAB_WIDTH`.
    public init() {
        self.charWidthRatio = DEFAULT_CHAR_WIDTH_RATIO
        self.tabWidth = DEFAULT_TAB_WIDTH
    }

    public static func new() -> MonospaceShaper {
        MonospaceShaper()
    }

    private init(charWidthRatio: Float, tabWidth: Int) {
        self.charWidthRatio = charWidthRatio
        self.tabWidth = tabWidth
    }

    /// Sets the per-column advance as a fraction of the font size.
    public func withCharWidthRatio(_ ratio: Float) -> MonospaceShaper {
        let value: Float
        if ratio.isFinite && ratio > 0.0 {
            value = ratio
        } else {
            value = DEFAULT_CHAR_WIDTH_RATIO
        }
        return MonospaceShaper(charWidthRatio: value, tabWidth: tabWidth)
    }

    /// Sets the tab stop width in columns (minimum 1).
    public func withTabWidth(_ tabWidth: Int) -> MonospaceShaper {
        MonospaceShaper(charWidthRatio: charWidthRatio, tabWidth: max(tabWidth, 1))
    }

    /// Advance of one display column at `size`, in points.
    public func charAdvance(size: Float) -> Float {
        sanitizeFontSize(size) * charWidthRatio
    }

    private func shapeASCII(
        _ line: String, _ bytes: UnsafeBufferPointer<UInt8>, _ size: Float
    ) -> LaidOutLine {
        let advancePerColumn = charAdvance(size: size)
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
            if b == 0x09 {
                let tabCols = tabWidth - columns % tabWidth
                let advance = Float(tabCols) * advancePerColumn
                pushCluster(
                    &clusters, &glyphs,
                    charRange: i..<(i + 1), byteRange: i..<(i + 1),
                    x: x, advance: advance, glyphId: UInt32(b)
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
                    x: x, advance: advancePerColumn, glyphId: UInt32(b)
                )
                x += advancePerColumn
                columns += 1
                i += 1
                continue
            }
            // Remaining ASCII controls (including DEL) are zero-width: fold into the
            // previous cluster, or keep a leading zero-width cluster without a glyph
            // so NUL/control never emits glyph 0 (`.notdef`) to the renderer.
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

    public func shape(_ line: String, font _: FontKey, size: Float) -> LaidOutLine {
        if isASCIIString(line) {
            return withUTF8Bytes(line) { bytes in
                shapeASCII(line, bytes, size)
            }
        }
        let advancePerColumn = charAdvance(size: size)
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
            let glyphId = grapheme.text.unicodeScalars.first?.value ?? 0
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
                    let isControl = grapheme.text.unicodeScalars.allSatisfy {
                        $0.properties.generalCategory == .control
                    }
                    if !clusters.isEmpty {
                        let last = clusters.count - 1
                        clusters[last].charRange = clusters[last].charRange.lowerBound..<charEnd
                        clusters[last].byteRange =
                            clusters[last].byteRange.lowerBound..<grapheme.byteEnd
                    } else if isControl {
                        pushEmptyCluster(
                            &clusters,
                            charRange: charIdx..<charEnd,
                            byteRange: grapheme.byteStart..<grapheme.byteEnd,
                            x: x, advance: 0.0
                        )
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
}

func pushCluster(
    _ clusters: inout [Cluster],
    _ glyphs: inout [Glyph],
    charRange: Range<Int>,
    byteRange: Range<Int>,
    x: Float,
    advance: Float,
    glyphId: UInt32
) {
    let clusterIndex = UInt32(clusters.count)
    clusters.append(
        Cluster(charRange: charRange, byteRange: byteRange, x: x, advance: advance)
    )
    glyphs.append(
        Glyph(clusterIndex: clusterIndex, glyphId: glyphId, x: x, advance: advance)
    )
}

func pushEmptyCluster(
    _ clusters: inout [Cluster],
    charRange: Range<Int>,
    byteRange: Range<Int>,
    x: Float,
    advance: Float
) {
    clusters.append(
        Cluster(charRange: charRange, byteRange: byteRange, x: x, advance: advance)
    )
}

/// Lifetime counters for a `LayoutCache`.
public struct CacheStats: Equatable {
    public var hits: UInt64
    public var misses: UInt64
    public var evictions: UInt64

    public init(hits: UInt64 = 0, misses: UInt64 = 0, evictions: UInt64 = 0) {
        self.hits = hits
        self.misses = misses
        self.evictions = evictions
    }

    /// Total lookups (`hits + misses`).
    public var total: UInt64 { hits + misses }

    /// Fraction of lookups that hit, in `0.0...1.0`; 0.0 before any lookup.
    public var hitRate: Double {
        let total = self.total
        if total == 0 { return 0.0 }
        return Double(hits) / Double(total)
    }
}

struct CacheKey: Hashable {
    let contentHash: UInt64
    let fontHash: UInt64
    let sizeBits: UInt32
    /// 0 for the default deterministic MonospaceShaper; non-zero identity
    /// for a resolved CoreText font so the two glyph-id spaces never mix.
    let shaperKey: UInt64
    /// CoreText shaper tab stop width; 0 for the default path.
    let shaperTabWidth: UInt32
    /// Effective CoreText column advance bits; 0 for the default path.
    let advanceBits: UInt32
}

private final class CacheEntry {
    let key: CacheKey
    let font: FontKey
    let line: LaidOutLine
    /// Present only for CoreText-shaped entries; validated with CFEqual on a
    /// hit so a 64-bit shaperKey hash collision can never return wrong glyphs.
    let coreTextFont: CTFont?
    var prev: Int?
    var next: Int?

    init(key: CacheKey, font: FontKey, line: LaidOutLine, coreTextFont: CTFont?) {
        self.key = key
        self.font = font
        self.line = line
        self.coreTextFont = coreTextFont
    }
}

/// Bounded LRU cache of laid-out lines, keyed by (content hash, font, size).
public final class LayoutCache {
    private var map: [CacheKey: Int]
    private var slab: [CacheEntry?]
    private var free: [Int]
    private var head: Int?
    private var tail: Int?
    public private(set) var capacity: Int
    public private(set) var stats: CacheStats

    /// A cache holding up to `DEFAULT_LAYOUT_CACHE_CAPACITY` lines.
    public init() {
        self.map = [:]
        self.slab = []
        self.free = []
        self.head = nil
        self.tail = nil
        self.capacity = DEFAULT_LAYOUT_CACHE_CAPACITY
        self.stats = CacheStats()
    }

    /// A cache holding up to `capacity` lines; 0 disables caching.
    public init(capacity: Int) {
        let cap = max(capacity, 0)
        self.map = [:]
        self.map.reserveCapacity(min(cap, 4096))
        self.slab = []
        self.free = []
        self.head = nil
        self.tail = nil
        self.capacity = cap
        self.stats = CacheStats()
    }

    public static func withCapacity(_ capacity: Int) -> LayoutCache {
        LayoutCache(capacity: capacity)
    }

    public static func new() -> LayoutCache {
        LayoutCache()
    }

    /// Number of lines currently cached.
    public var len: Int { map.count }

    /// Whether the cache holds no lines.
    public var isEmpty: Bool { map.isEmpty }

    /// Zeroes the hit/miss/eviction counters, keeping all entries.
    public func resetStats() {
        stats = CacheStats()
    }

    /// Drops every entry. Stats are preserved.
    public func clear() {
        map.removeAll()
        slab.removeAll()
        free.removeAll()
        head = nil
        tail = nil
    }

    /// Changes the capacity, evicting least-recently-used entries until the cache fits.
    public func resize(_ newCapacity: Int) {
        capacity = max(newCapacity, 0)
        while len > capacity {
            evictLRU()
        }
    }

    /// Lays out `line` in `font` at `size` with `shaper`, reusing a cached line when possible.
    public func layout(
        _ line: String,
        font: FontKey,
        size: Float,
        shaper: any Shaper
    ) -> LaidOutLine {
        let size = sanitizeFontSize(size)
        let key = CacheKey(
            contentHash: hashContent(line),
            fontHash: font.hash64(),
            sizeBits: size.bitPattern,
            shaperKey: 0,
            shaperTabWidth: 0,
            advanceBits: 0
        )
        if let hit = lookup(key, line: line, font: font, coreTextFont: nil) {
            return hit
        }
        stats.misses += 1
        let shaped = shaper.shape(line, font: font, size: size)
        if capacity > 0 {
            insert(key, font: font, line: shaped, coreTextFont: nil)
        }
        return shaped
    }

    /// Concrete CoreText line layout for architecture §4.4/§6.2: no
    /// `any Shaper` existential is created on the line-shaping path, and the
    /// supplied CTFont is used directly (glyph ids and advances belong to it).
    /// The key includes the shaper's tab width and effective column advance so
    /// tab-width/advance changes never reuse stale shaped lines.
    public func layoutCoreText(
        _ line: String,
        font: FontKey,
        size: Float,
        shaper: CoreTextMonospaceShaper,
        ctFont: CTFont,
        advancePerColumn: Float
    ) -> LaidOutLine {
        let size = sanitizeFontSize(size)
        let effectiveAdvance: Float
        if advancePerColumn.isFinite, advancePerColumn > 0 {
            effectiveAdvance = advancePerColumn
        } else {
            effectiveAdvance = shaper.charAdvance(for: ctFont)
        }
        let key = CacheKey(
            contentHash: hashContent(line),
            fontHash: font.hash64(),
            sizeBits: size.bitPattern,
            shaperKey: CoreTextMonospaceShaper.fontIdentity(for: ctFont),
            shaperTabWidth: UInt32(max(1, shaper.tabWidth)),
            advanceBits: effectiveAdvance.bitPattern
        )
        if let hit = lookup(key, line: line, font: font, coreTextFont: ctFont) {
            return hit
        }
        stats.misses += 1
        let shaped = shaper.shape(
            line, resolvedFont: ctFont, advancePerColumn: effectiveAdvance)
        if capacity > 0 {
            insert(key, font: font, line: shaped, coreTextFont: ctFont)
        }
        return shaped
    }

    /// Convenience overload resolving the column advance from the supplied
    /// CTFont. Non-optional and included in the cache key.
    public func layoutCoreText(
        _ line: String,
        font: FontKey,
        size: Float,
        shaper: CoreTextMonospaceShaper,
        ctFont: CTFont
    ) -> LaidOutLine {
        layoutCoreText(
            line, font: font, size: size, shaper: shaper, ctFont: ctFont,
            advancePerColumn: shaper.charAdvance(for: ctFont))
    }

    /// Looks up a cache hit, dropping a stale/colliding slot as a miss.
    private func lookup(
        _ key: CacheKey,
        line: String,
        font: FontKey,
        coreTextFont: CTFont?
    ) -> LaidOutLine? {
        guard capacity > 0, let idx = map[key] else { return nil }
        if let entry = slab[idx], entry.font == font, entry.line.text == line,
            sameFont(entry.coreTextFont, coreTextFont)
        {
            stats.hits += 1
            moveToFront(idx)
            return entry.line
        }
        // Hash collision (or stale slot): drop and shape fresh; counted as a miss.
        removeEntry(idx)
        return nil
    }

    @inline(__always)
    private func sameFont(_ stored: CTFont?, _ requested: CTFont?) -> Bool {
        switch (stored, requested) {
        case (nil, nil):
            return true
        case let (stored?, requested?):
            return CFEqual(stored, requested)
        default:
            return false
        }
    }

    /// Lays out a viewport's worth of lines, in order.
    public func layoutLines(
        _ lines: [String],
        font: FontKey,
        size: Float,
        shaper: any Shaper
    ) -> [LaidOutLine] {
        lines.map { layout($0, font: font, size: size, shaper: shaper) }
    }

    private func allocSlot() -> Int {
        if let idx = free.popLast() {
            return idx
        }
        slab.append(nil)
        return slab.count - 1
    }

    private func unlink(_ idx: Int) {
        let entry = slab[idx]
        let prev = entry?.prev
        let next = entry?.next
        if let p = prev {
            slab[p]?.next = next
        } else {
            head = next
        }
        if let n = next {
            slab[n]?.prev = prev
        } else {
            tail = prev
        }
        entry?.prev = nil
        entry?.next = nil
    }

    private func pushFront(_ idx: Int) {
        let oldHead = head
        let entry = slab[idx]
        entry?.prev = nil
        entry?.next = oldHead
        if let h = oldHead {
            slab[h]?.prev = idx
        } else {
            tail = idx
        }
        head = idx
    }

    private func moveToFront(_ idx: Int) {
        if head == idx { return }
        unlink(idx)
        pushFront(idx)
    }

    private func removeEntry(_ idx: Int) {
        guard let entry = slab[idx] else { return }
        unlink(idx)
        map.removeValue(forKey: entry.key)
        slab[idx] = nil
        free.append(idx)
    }

    private func evictLRU() {
        if let t = tail {
            removeEntry(t)
            stats.evictions += 1
        }
    }

    private func insert(
        _ key: CacheKey,
        font: FontKey,
        line: LaidOutLine,
        coreTextFont: CTFont?
    ) {
        while len >= capacity {
            let before = len
            evictLRU()
            if len == before { break }
        }
        let idx = allocSlot()
        slab[idx] = CacheEntry(
            key: key, font: font, line: line, coreTextFont: coreTextFont)
        map[key] = idx
        pushFront(idx)
    }
}
