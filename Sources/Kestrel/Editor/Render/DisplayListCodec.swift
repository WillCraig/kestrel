import Foundation

/// Swift mirror of the kestrel-core display-list wire format v1
/// (`crates/render/src/encode.rs` in WillCraig/kestrel-core — the rustdoc
/// there is canonical). The Metal renderer walks blobs in this format
/// with `DisplayListReader`, and the Swift frame producer encodes into
/// the identical layout, so when the `kestrel_frame` C ABI lands in
/// kestrel-capi the renderer swaps its frame source without changing
/// any drawing code.
///
/// Layout (all little-endian, packed, no padding; payloads are frequently
/// unaligned so readers must use unaligned loads):
///
/// - Header (24 bytes): magic `KDL1`, version `u16` = 1, flags `u16` = 0,
///   primitive count `u32`, damage count `u32`, total glyph count `u32`,
///   total blob length `u32`.
/// - Damage rects: `damageCount` × (`x, y, w, h` as `f32`). An empty list
///   means the whole frame is damaged (full redraw).
/// - Primitives in paint order, each a 1-byte tag plus payload:
///   rect `0x01` (20 bytes), glyph run `0x02` (16 bytes + 12 per glyph),
///   caret `0x03` (16 bytes).
///
/// Colours pack `0xRRGGBBAA` in a little-endian `u32`. Coordinates are
/// points with a top-left origin and y increasing downwards.

/// One damaged (to-be-repainted) rectangle, in points.
public struct DisplayListDamageRect: Equatable {
    public var x: Float
    public var y: Float
    public var w: Float
    public var h: Float

    public init(x: Float, y: Float, w: Float, h: Float) {
        self.x = x
        self.y = y
        self.w = w
        self.h = h
    }
}

/// One positioned glyph within a run. The draw position is
/// `(run.x + dx, run.y + dy)`.
public struct EncodedGlyph: Equatable {
    public var glyphID: UInt32
    public var dx: Float
    public var dy: Float

    public init(glyphID: UInt32, dx: Float, dy: Float) {
        self.glyphID = glyphID
        self.dx = dx
        self.dy = dy
    }
}

/// A draw primitive in wire-canonical form.
public enum DisplayListPrimitive: Equatable {
    case rect(x: Float, y: Float, w: Float, h: Float, rgba: UInt32)
    case glyphRun(x: Float, y: Float, rgba: UInt32, glyphs: [EncodedGlyph])
    case caret(x: Float, y: Float, h: Float, rgba: UInt32)
}

/// One frame: damage regions plus primitives in paint order. An empty
/// `damage` list means the whole frame is damaged (full redraw).
public struct DisplayListFrame: Equatable {
    public var damage: [DisplayListDamageRect]
    public var primitives: [DisplayListPrimitive]

    public init(damage: [DisplayListDamageRect] = [], primitives: [DisplayListPrimitive] = []) {
        self.damage = damage
        self.primitives = primitives
    }

    public var isFullRedraw: Bool { damage.isEmpty }
}

/// Why a blob could not be decoded. Every case is returned, never
/// trapped, for arbitrary input bytes — mirroring core's `DecodeError`.
public enum DisplayListDecodeError: Error, Equatable {
    case badMagic
    case unsupportedVersion(UInt16)
    case unsupportedFlags(UInt16)
    case lengthMismatch(declared: UInt32, actual: Int)
    case truncated(offset: Int, needed: Int)
    case invalidTag(offset: Int, tag: UInt8)
    case invalidValue(offset: Int)
    case trailingBytes(offset: Int)
}

/// Why a frame could not be encoded (mirrors core's `EncodeError`).
public enum DisplayListEncodeError: Error, Equatable {
    case nonFinite(field: String)
    case negativeSize
    case countOverflow
    case lengthOverflow
}

/// Packs `0xRRGGBBAA` for the wire.
public func displayListRGBA(r: UInt8, g: UInt8, b: UInt8, a: UInt8) -> UInt32 {
    (UInt32(r) << 24) | (UInt32(g) << 16) | (UInt32(b) << 8) | UInt32(a)
}

/// Unpacks a wire `0xRRGGBBAA` colour into 0...1 floats.
public func displayListColorComponents(_ rgba: UInt32) -> (r: Float, g: Float, b: Float, a: Float) {
    (
        Float(UInt8((rgba >> 24) & 0xFF)) / 255,
        Float(UInt8((rgba >> 16) & 0xFF)) / 255,
        Float(UInt8((rgba >> 8) & 0xFF)) / 255,
        Float(UInt8(rgba & 0xFF)) / 255
    )
}

/// Encoder/decoder for display-list blobs, plus the zero-allocation
/// validating reader the renderer walks each frame.
public enum DisplayListCodec {
    public static let magic: [UInt8] = Array("KDL1".utf8)
    public static let formatVersion: UInt16 = 1
    public static let headerSize = 24

    static let tagRect: UInt8 = 0x01
    static let tagGlyphRun: UInt8 = 0x02
    static let tagCaret: UInt8 = 0x03

    // MARK: - Encode

    /// Encodes `frame` into a freshly allocated blob.
    ///
    /// - Throws: `DisplayListEncodeError` for non-finite coordinates,
    ///   negative sizes, or counts/lengths overflowing the wire fields.
    public static func encode(_ frame: DisplayListFrame) throws -> [UInt8] {
        for d in frame.damage {
            try requireFinite(d.x, "damage.x")
            try requireFinite(d.y, "damage.y")
            try requireSize(d.w, "damage.w")
            try requireSize(d.h, "damage.h")
        }
        var glyphTotal = 0
        for p in frame.primitives {
            switch p {
            case let .rect(x, y, w, h, _):
                try requireFinite(x, "rect.x")
                try requireFinite(y, "rect.y")
                try requireSize(w, "rect.w")
                try requireSize(h, "rect.h")
            case let .glyphRun(x, y, _, glyphs):
                try requireFinite(x, "glyph_run.x")
                try requireFinite(y, "glyph_run.y")
                for g in glyphs {
                    try requireFinite(g.dx, "glyph.dx")
                    try requireFinite(g.dy, "glyph.dy")
                }
                glyphTotal += glyphs.count
            case let .caret(x, y, h, _):
                try requireFinite(x, "caret.x")
                try requireFinite(y, "caret.y")
                try requireSize(h, "caret.h")
            }
        }
        guard frame.primitives.count <= Int(UInt32.max),
              frame.damage.count <= Int(UInt32.max),
              glyphTotal <= Int(UInt32.max)
        else { throw DisplayListEncodeError.countOverflow }

        let total = headerSize
            + frame.damage.count * 16
            + frame.primitives.reduce(0) { sum, p in
                sum + primitiveByteCount(p)
            }
        guard total <= Int(UInt32.max) else { throw DisplayListEncodeError.lengthOverflow }

        var out = [UInt8]()
        out.reserveCapacity(total)
        out.append(contentsOf: magic)
        appendLE(UInt16(formatVersion), to: &out)
        appendLE(UInt16(0), to: &out)
        appendLE(UInt32(frame.primitives.count), to: &out)
        appendLE(UInt32(frame.damage.count), to: &out)
        appendLE(UInt32(glyphTotal), to: &out)
        appendLE(UInt32(total), to: &out)
        for d in frame.damage {
            appendRect(d.x, d.y, d.w, d.h, to: &out)
        }
        for p in frame.primitives {
            switch p {
            case let .rect(x, y, w, h, rgba):
                out.append(tagRect)
                appendRect(x, y, w, h, to: &out)
                appendLE(rgba, to: &out)
            case let .glyphRun(x, y, rgba, glyphs):
                out.append(tagGlyphRun)
                appendLE(x.bitPattern, to: &out)
                appendLE(y.bitPattern, to: &out)
                appendLE(rgba, to: &out)
                appendLE(UInt32(glyphs.count), to: &out)
                for g in glyphs {
                    appendLE(g.glyphID, to: &out)
                    appendLE(g.dx.bitPattern, to: &out)
                    appendLE(g.dy.bitPattern, to: &out)
                }
            case let .caret(x, y, h, rgba):
                out.append(tagCaret)
                appendLE(x.bitPattern, to: &out)
                appendLE(y.bitPattern, to: &out)
                appendLE(h.bitPattern, to: &out)
                appendLE(rgba, to: &out)
            }
        }
        return out
    }

    // MARK: - Decode (materializing; for tests and tooling)

    /// Decodes a blob back into owned form. The renderer uses
    /// `DisplayListReader` instead so the frame path does not allocate
    /// per-glyph objects.
    public static func decode(_ bytes: [UInt8]) throws -> DisplayListFrame {
        var reader = try DisplayListReader(bytes: bytes)
        var damage: [DisplayListDamageRect] = []
        damage.reserveCapacity(reader.damageCount)
        while let rect = reader.nextDamageRect() {
            damage.append(rect)
        }
        var primitives: [DisplayListPrimitive] = []
        primitives.reserveCapacity(reader.primitiveCount)
        while let view = reader.nextPrimitive() {
            switch view {
            case let .rect(x, y, w, h, rgba):
                primitives.append(.rect(x: x, y: y, w: w, h: h, rgba: rgba))
            case let .glyphRun(x, y, rgba, glyphOffset, glyphCount):
                var glyphs: [EncodedGlyph] = []
                glyphs.reserveCapacity(glyphCount)
                for i in 0..<glyphCount {
                    let g = reader.glyph(atGlyphOffset: glyphOffset, index: i)
                    glyphs.append(EncodedGlyph(glyphID: g.glyphID, dx: g.dx, dy: g.dy))
                }
                primitives.append(.glyphRun(x: x, y: y, rgba: rgba, glyphs: glyphs))
            case let .caret(x, y, h, rgba):
                primitives.append(.caret(x: x, y: y, h: h, rgba: rgba))
            }
        }
        return DisplayListFrame(damage: damage, primitives: primitives)
    }

    // MARK: - Helpers

    private static func primitiveByteCount(_ p: DisplayListPrimitive) -> Int {
        switch p {
        case .rect: return 21
        case let .glyphRun(_, _, _, glyphs): return 17 + glyphs.count * 12
        case .caret: return 17
        }
    }

    private static func requireFinite(_ v: Float, _ field: String) throws {
        if !v.isFinite { throw DisplayListEncodeError.nonFinite(field: field) }
    }

    private static func requireSize(_ v: Float, _ field: String) throws {
        try requireFinite(v, field)
        if v < 0 { throw DisplayListEncodeError.negativeSize }
    }

    static func appendLE(_ v: UInt16, to out: inout [UInt8]) {
        out.append(UInt8(v & 0xFF))
        out.append(UInt8((v >> 8) & 0xFF))
    }

    static func appendLE(_ v: UInt32, to out: inout [UInt8]) {
        out.append(UInt8(v & 0xFF))
        out.append(UInt8((v >> 8) & 0xFF))
        out.append(UInt8((v >> 16) & 0xFF))
        out.append(UInt8((v >> 24) & 0xFF))
    }

    static func appendRect(_ x: Float, _ y: Float, _ w: Float, _ h: Float, to out: inout [UInt8]) {
        appendLE(x.bitPattern, to: &out)
        appendLE(y.bitPattern, to: &out)
        appendLE(w.bitPattern, to: &out)
        appendLE(h.bitPattern, to: &out)
    }
}

/// A primitive as walked from a validated blob. Glyph runs reference
/// their glyphs by byte offset into the blob so walking allocates
/// nothing; use `DisplayListReader.glyph(atGlyphOffset:index:)`.
public enum DisplayListPrimitiveView {
    case rect(x: Float, y: Float, w: Float, h: Float, rgba: UInt32)
    case glyphRun(x: Float, y: Float, rgba: UInt32, glyphOffset: Int, glyphCount: Int)
    case caret(x: Float, y: Float, h: Float, rgba: UInt32)
}

/// Zero-allocation walker over an encoded display-list blob.
///
/// `init` validates the whole blob exactly like core's decoder (magic,
/// version, flags, declared length, every count against the remaining
/// bytes, finite coordinates, non-negative sizes, no trailing bytes,
/// glyph total) and throws `DisplayListDecodeError` instead of ever
/// trapping. After validation, `nextPrimitive()` cannot fail, so the
/// render loop walks with plain unaligned loads and no checks per glyph.
public struct DisplayListReader {
    public let primitiveCount: Int
    public let damageCount: Int
    public let glyphTotal: Int

    private let bytes: [UInt8]
    private var damageCursor: Int
    private var primitiveCursor: Int
    private var primitivesRemaining: Int

    public init(bytes: [UInt8]) throws {
        guard bytes.count >= 4 else {
            throw DisplayListDecodeError.truncated(offset: 0, needed: 4)
        }
        guard bytes[0] == 75, bytes[1] == 68, bytes[2] == 76, bytes[3] == 49 else {
            throw DisplayListDecodeError.badMagic
        }
        let version = try Self.readU16(bytes, at: 4)
        guard version == DisplayListCodec.formatVersion else {
            throw DisplayListDecodeError.unsupportedVersion(version)
        }
        let flags = try Self.readU16(bytes, at: 6)
        guard flags == 0 else {
            throw DisplayListDecodeError.unsupportedFlags(flags)
        }
        let primitiveCount = Int(try Self.readU32(bytes, at: 8))
        let damageCount = Int(try Self.readU32(bytes, at: 12))
        let glyphTotal = Int(try Self.readU32(bytes, at: 16))
        let declared = try Self.readU32(bytes, at: 20)
        guard Int(declared) == bytes.count else {
            throw DisplayListDecodeError.lengthMismatch(declared: declared, actual: bytes.count)
        }
        self.bytes = bytes
        self.primitiveCount = primitiveCount
        self.damageCount = damageCount
        self.glyphTotal = glyphTotal
        self.damageCursor = DisplayListCodec.headerSize
        self.primitiveCursor = DisplayListCodec.headerSize + damageCount * 16
        self.primitivesRemaining = primitiveCount

        try Self.validate(bytes: bytes, damageCount: damageCount,
                          primitiveCount: primitiveCount, glyphTotal: glyphTotal)
    }

    /// Next damage rect, or nil when the damage list is exhausted.
    public mutating func nextDamageRect() -> DisplayListDamageRect? {
        // damageCursor is bounded by validation, so this cannot trap.
        guard damageCursor < DisplayListCodec.headerSize + damageCount * 16 else { return nil }
        let rect = Self.unalignedRect(bytes, at: damageCursor)
        damageCursor += 16
        return rect
    }

    /// Next primitive in paint order, or nil at the end of the blob.
    public mutating func nextPrimitive() -> DisplayListPrimitiveView? {
        guard primitivesRemaining > 0 else { return nil }
        primitivesRemaining -= 1
        let tag = bytes[primitiveCursor]
        switch tag {
        case DisplayListCodec.tagRect:
            let rect = Self.unalignedRect(bytes, at: primitiveCursor + 1)
            let rgba = Self.unalignedU32(bytes, at: primitiveCursor + 17)
            primitiveCursor += 21
            return .rect(x: rect.x, y: rect.y, w: rect.w, h: rect.h, rgba: rgba)
        case DisplayListCodec.tagGlyphRun:
            let base = primitiveCursor
            let x = Self.unalignedF32(bytes, at: base + 1)
            let y = Self.unalignedF32(bytes, at: base + 5)
            let rgba = Self.unalignedU32(bytes, at: base + 9)
            let count = Int(Self.unalignedU32(bytes, at: base + 13))
            let glyphOffset = base + 17
            primitiveCursor = glyphOffset + count * 12
            return .glyphRun(x: x, y: y, rgba: rgba, glyphOffset: glyphOffset, glyphCount: count)
        default: // caret, the only other tag validation admits
            let base = primitiveCursor
            let x = Self.unalignedF32(bytes, at: base + 1)
            let y = Self.unalignedF32(bytes, at: base + 5)
            let h = Self.unalignedF32(bytes, at: base + 9)
            let rgba = Self.unalignedU32(bytes, at: base + 13)
            primitiveCursor += 17
            return .caret(x: x, y: y, h: h, rgba: rgba)
        }
    }

    /// Glyph `index` of the run whose glyphs start at `glyphOffset`
    /// (from a `.glyphRun` view). Bounds are guaranteed by validation.
    public func glyph(atGlyphOffset glyphOffset: Int, index: Int) -> EncodedGlyph {
        let at = glyphOffset + index * 12
        return EncodedGlyph(
            glyphID: Self.unalignedU32(bytes, at: at),
            dx: Self.unalignedF32(bytes, at: at + 4),
            dy: Self.unalignedF32(bytes, at: at + 8)
        )
    }

    // MARK: - Validation (mirrors core's decoder exactly)

    private static func validate(bytes: [UInt8], damageCount: Int,
                                 primitiveCount: Int, glyphTotal: Int) throws {
        var pos = DisplayListCodec.headerSize
        // Damage rects must fit before any count is trusted.
        guard damageCount <= (bytes.count - pos) / 16 else {
            throw DisplayListDecodeError.truncated(offset: pos, needed: damageCount * 16)
        }
        for _ in 0..<damageCount {
            _ = try readRectChecked(bytes, at: pos)
            pos += 16
        }
        var glyphsSeen = 0
        for _ in 0..<primitiveCount {
            guard pos < bytes.count else {
                throw DisplayListDecodeError.truncated(offset: pos, needed: 1)
            }
            let tagOffset = pos
            switch bytes[pos] {
            case DisplayListCodec.tagRect:
                _ = try readRectChecked(bytes, at: pos + 1)
                _ = try readU32(bytes, at: pos + 17)
                pos += 21
            case DisplayListCodec.tagGlyphRun:
                _ = try readCoord(bytes, at: pos + 1)
                _ = try readCoord(bytes, at: pos + 5)
                _ = try readU32(bytes, at: pos + 9)
                let fieldOffset = pos + 13
                let n = Int(try readU32(bytes, at: fieldOffset))
                let glyphsAt = pos + 17
                guard n <= (bytes.count - glyphsAt) / 12 else {
                    throw DisplayListDecodeError.truncated(offset: glyphsAt, needed: n * 12)
                }
                glyphsSeen += n
                for i in 0..<n {
                    _ = try readU32(bytes, at: glyphsAt + i * 12)
                    _ = try readCoord(bytes, at: glyphsAt + i * 12 + 4)
                    _ = try readCoord(bytes, at: glyphsAt + i * 12 + 8)
                }
                pos = glyphsAt + n * 12
            case DisplayListCodec.tagCaret:
                _ = try readCoord(bytes, at: pos + 1)
                _ = try readCoord(bytes, at: pos + 5)
                _ = try readSize(bytes, at: pos + 9)
                _ = try readU32(bytes, at: pos + 13)
                pos += 17
            default:
                throw DisplayListDecodeError.invalidTag(offset: tagOffset, tag: bytes[pos])
            }
        }
        guard pos == bytes.count else {
            throw DisplayListDecodeError.trailingBytes(offset: pos)
        }
        guard glyphsSeen == glyphTotal else {
            throw DisplayListDecodeError.invalidValue(offset: 16)
        }
    }

    private static func readRectChecked(_ bytes: [UInt8], at offset: Int) throws -> (x: Float, y: Float, w: Float, h: Float) {
        let x = try readCoord(bytes, at: offset)
        let y = try readCoord(bytes, at: offset + 4)
        let w = try readSize(bytes, at: offset + 8)
        let h = try readSize(bytes, at: offset + 12)
        return (x, y, w, h)
    }

    private static func readCoord(_ bytes: [UInt8], at offset: Int) throws -> Float {
        let v = try readF32(bytes, at: offset)
        guard v.isFinite else { throw DisplayListDecodeError.invalidValue(offset: offset) }
        return v
    }

    private static func readSize(_ bytes: [UInt8], at offset: Int) throws -> Float {
        let v = try readCoord(bytes, at: offset)
        guard v >= 0 else { throw DisplayListDecodeError.invalidValue(offset: offset) }
        return v
    }

    private static func readF32(_ bytes: [UInt8], at offset: Int) throws -> Float {
        try require(bytes, offset: offset, needed: 4)
        return Float(bitPattern: readU32Unchecked(bytes, at: offset))
    }

    private static func readU16(_ bytes: [UInt8], at offset: Int) throws -> UInt16 {
        try require(bytes, offset: offset, needed: 2)
        return UInt16(bytes[offset]) | (UInt16(bytes[offset + 1]) << 8)
    }

    private static func readU32(_ bytes: [UInt8], at offset: Int) throws -> UInt32 {
        try require(bytes, offset: offset, needed: 4)
        return readU32Unchecked(bytes, at: offset)
    }

    private static func readU32Unchecked(_ bytes: [UInt8], at offset: Int) -> UInt32 {
        UInt32(bytes[offset])
            | (UInt32(bytes[offset + 1]) << 8)
            | (UInt32(bytes[offset + 2]) << 16)
            | (UInt32(bytes[offset + 3]) << 24)
    }

    private static func require(_ bytes: [UInt8], offset: Int, needed: Int) throws {
        guard offset >= 0, offset + needed <= bytes.count else {
            throw DisplayListDecodeError.truncated(offset: offset, needed: needed)
        }
    }

    // Unaligned loads for the validated walk. The blob is little-endian;
    // `loadUnaligned` + `littleEndian` is correct on any host.
    private static func unalignedU32(_ bytes: [UInt8], at offset: Int) -> UInt32 {
        bytes.withUnsafeBufferPointer { buffer in
            let raw = UnsafeRawBufferPointer(start: buffer.baseAddress, count: buffer.count)
            let loaded: UInt32 = raw.loadUnaligned(fromByteOffset: offset, as: UInt32.self)
            return UInt32(littleEndian: loaded)
        }
    }

    private static func unalignedF32(_ bytes: [UInt8], at offset: Int) -> Float {
        Float(bitPattern: unalignedU32(bytes, at: offset))
    }

    private static func unalignedRect(_ bytes: [UInt8], at offset: Int) -> DisplayListDamageRect {
        DisplayListDamageRect(
            x: unalignedF32(bytes, at: offset),
            y: unalignedF32(bytes, at: offset + 4),
            w: unalignedF32(bytes, at: offset + 8),
            h: unalignedF32(bytes, at: offset + 12)
        )
    }
}
