// Ported from core/crates/render/src/encode.rs — KDL1 wire format v1.
import Foundation
import KestrelText

public let FORMAT_MAGIC: [UInt8] = Array("KDL1".utf8)
public let FORMAT_VERSION: UInt16 = 1
public let HEADER_SIZE = 24

public struct DamageRect: Equatable , Sendable {
    public var x: Float
    public var y: Float
    public var w: Float
    public var h: Float
    public init(x: Float = 0, y: Float = 0, w: Float = 0, h: Float = 0) {
        self.x = x; self.y = y; self.w = w; self.h = h
    }
}

public struct EncodedGlyph: Equatable , Sendable {
    public var glyphID: UInt32
    public var dx: Float
    public var dy: Float
    /// Resolved per-glyph CoreText face identity. Nil means the primary
    /// frame font (the legacy/primary-only representation); non-nil marks
    /// a fallback glyph whose `glyphID` belongs to that face rather than
    /// the primary CTFont. KDL1 v1 cannot encode non-primary faces and
    /// rejects them explicitly rather than silently dropping identity.
    ///
    /// Equatable includes `faceIdentity`: a face-tagged glyph is not equal
    /// to a hand-built primary glyph with the same id/dx/dy.
    public var faceIdentity: GlyphFaceIdentity?
    public init(
        glyphID: UInt32 = 0, dx: Float = 0, dy: Float = 0,
        faceIdentity: GlyphFaceIdentity? = nil
    ) {
        self.glyphID = glyphID; self.dx = dx; self.dy = dy
        self.faceIdentity = faceIdentity
    }
    public var isPrimaryFace: Bool { faceIdentity == nil }
}

public enum EncodedPrimitive: Equatable {
    case rect(x: Float, y: Float, w: Float, h: Float, rgba: UInt32)
    case glyphRun(x: Float, y: Float, rgba: UInt32, glyphs: [EncodedGlyph])
    case caret(x: Float, y: Float, h: Float, rgba: UInt32)
}

public struct EncodedFrame: Equatable {
    public var damage: [DamageRect]
    public var primitives: [EncodedPrimitive]
    public init(damage: [DamageRect] = [], primitives: [EncodedPrimitive] = []) {
        self.damage = damage; self.primitives = primitives
    }
    public var isFullRedraw: Bool { damage.isEmpty }
}

public protocol GlyphMapper {
    mutating func map(_ ch: Unicode.Scalar) -> (glyphID: UInt32, advance: Float)
}

public enum EncodeError: Error, Equatable {
    case nonFinite(String)
    case negativeSize
    case countOverflow
    case lengthOverflow
    /// A glyph carries a non-primary (fallback) face identity that KDL1
    /// v1 cannot represent. Refused instead of silently losing face data.
    case unsupportedNonPrimaryFace
}

public enum DecodeError: Error, Equatable {
    case badMagic
    case unsupportedVersion(UInt16)
    case unsupportedFlags(UInt16)
    case lengthMismatch(declared: UInt32, actual: Int)
    case truncated(offset: Int, needed: Int)
    case invalidTag(offset: Int, tag: UInt8)
    case invalidValue(offset: Int)
    case trailingBytes(offset: Int)
}

private func checkFinite(_ v: Float, _ field: String) throws {
    if !v.isFinite { throw EncodeError.nonFinite(field) }
}

private func checkSize(_ v: Float, _ field: String) throws {
    try checkFinite(v, field)
    if v < 0 { throw EncodeError.negativeSize }
}

public func frameFromDisplayList(_ list: DisplayList, damage: [DamageRect],
                                 mapper: inout GlyphMapper) -> EncodedFrame {
    var out: [EncodedPrimitive] = []
    out.reserveCapacity(list.items.count)
    for p in list.items {
        switch p {
        case let .rect(x, y, w, h, rgba):
            out.append(.rect(x: x, y: y, w: w, h: h, rgba: rgba))
        case let .glyphRun(x, y, text, rgba):
            var dx: Float = 0
            var glyphs: [EncodedGlyph] = []
            for sc in text.unicodeScalars {
                let (id, adv) = mapper.map(sc)
                glyphs.append(EncodedGlyph(glyphID: id, dx: dx, dy: 0))
                dx += adv
            }
            out.append(.glyphRun(x: x, y: y, rgba: rgba, glyphs: glyphs))
        case let .caret(x, y, h, rgba):
            out.append(.caret(x: x, y: y, h: h, rgba: rgba))
        }
    }
    return EncodedFrame(damage: damage, primitives: out)
}

private func checkedLength(_ frame: EncodedFrame) throws -> Int {
    if frame.primitives.count > Int(UInt32.max) || frame.damage.count > Int(UInt32.max) {
        throw EncodeError.countOverflow
    }
    var total = HEADER_SIZE
    let (damageBytes, o1) = frame.damage.count.multipliedReportingOverflow(by: 16)
    if o1 { throw EncodeError.lengthOverflow }
    let (t1, o2) = total.addingReportingOverflow(damageBytes)
    if o2 { throw EncodeError.lengthOverflow }
    total = t1
    for d in frame.damage {
        try checkFinite(d.x, "damage.x")
        try checkFinite(d.y, "damage.y")
        try checkSize(d.w, "damage.w")
        try checkSize(d.h, "damage.h")
    }
    var glyphTotal = 0
    for p in frame.primitives {
        switch p {
        case let .rect(x, y, w, h, _):
            try checkFinite(x, "rect.x")
            try checkFinite(y, "rect.y")
            try checkSize(w, "rect.w")
            try checkSize(h, "rect.h")
            total = try addOverflow(total, 21)
        case let .glyphRun(x, y, _, glyphs):
            try checkFinite(x, "glyph_run.x")
            try checkFinite(y, "glyph_run.y")
            if glyphs.count > Int(UInt32.max) { throw EncodeError.countOverflow }
            for g in glyphs {
                try checkFinite(g.dx, "glyph.dx")
                try checkFinite(g.dy, "glyph.dy")
                if g.faceIdentity != nil {
                    throw EncodeError.unsupportedNonPrimaryFace
                }
            }
            let (gl, og) = glyphTotal.addingReportingOverflow(glyphs.count)
            if og { throw EncodeError.lengthOverflow }
            glyphTotal = gl
            let (gb, om) = glyphs.count.multipliedReportingOverflow(by: 12)
            if om { throw EncodeError.lengthOverflow }
            total = try addOverflow(total, 17)
            total = try addOverflow(total, gb)
        case let .caret(x, y, h, _):
            try checkFinite(x, "caret.x")
            try checkFinite(y, "caret.y")
            try checkSize(h, "caret.h")
            total = try addOverflow(total, 17)
        }
    }
    if glyphTotal > Int(UInt32.max) { throw EncodeError.countOverflow }
    if total > Int(UInt32.max) { throw EncodeError.lengthOverflow }
    return total
}

private func addOverflow(_ a: Int, _ b: Int) throws -> Int {
    let (r, o) = a.addingReportingOverflow(b)
    if o { throw EncodeError.lengthOverflow }
    return r
}

public func encodedLen(_ frame: EncodedFrame) throws -> Int {
    try checkedLength(frame)
}

public func encode(_ frame: EncodedFrame) throws -> [UInt8] {
    var out: [UInt8] = []
    try encodeInto(frame, &out)
    return out
}

public func encodeInto(_ frame: EncodedFrame, _ out: inout [UInt8]) throws {
    let len = try checkedLength(frame)
    out.removeAll(keepingCapacity: true)
    out.reserveCapacity(len)
    func put(_ bytes: [UInt8]) { out.append(contentsOf: bytes) }
    func u16(_ v: UInt16) { put([UInt8(v & 0xFF), UInt8(v >> 8)]) }
    func u32(_ v: UInt32) { put([UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF), UInt8((v >> 16) & 0xFF), UInt8(v >> 24)]) }
    func f32(_ v: Float) { u32(v.bitPattern) }
    func rect(_ x: Float, _ y: Float, _ w: Float, _ h: Float) { f32(x); f32(y); f32(w); f32(h) }

    put(FORMAT_MAGIC)
    u16(FORMAT_VERSION)
    u16(0)
    u32(UInt32(frame.primitives.count))
    u32(UInt32(frame.damage.count))
    let glyphTotal = frame.primitives.reduce(0) { acc, p in
        if case let .glyphRun(_, _, _, glyphs) = p { return acc + glyphs.count }
        return acc
    }
    u32(UInt32(glyphTotal))
    u32(UInt32(len))
    for d in frame.damage { rect(d.x, d.y, d.w, d.h) }
    for p in frame.primitives {
        switch p {
        case let .rect(x, y, w, h, rgba):
            put([0x01]); rect(x, y, w, h); u32(rgba)
        case let .glyphRun(x, y, rgba, glyphs):
            put([0x02]); f32(x); f32(y); u32(rgba); u32(UInt32(glyphs.count))
            for g in glyphs { u32(g.glyphID); f32(g.dx); f32(g.dy) }
        case let .caret(x, y, h, rgba):
            put([0x03]); f32(x); f32(y); f32(h); u32(rgba)
        }
    }
}

public func encodeDisplayList(_ list: DisplayList, damage: [DamageRect],
                              mapper: inout GlyphMapper) throws -> [UInt8] {
    try encode(frameFromDisplayList(list, damage: damage, mapper: &mapper))
}

private struct Reader {
    let buf: [UInt8]
    var pos = 0
    mutating func take(_ n: Int) throws -> ArraySlice<UInt8> {
        let (end, overflow) = pos.addingReportingOverflow(n)
        if overflow || end > buf.count {
            throw DecodeError.truncated(offset: pos, needed: n)
        }
        let slice = buf[pos..<end]
        pos = end
        return slice
    }
    mutating func u16() throws -> UInt16 {
        let b = try take(2)
        return UInt16(b[b.startIndex]) | (UInt16(b[b.startIndex + 1]) << 8)
    }
    mutating func u32() throws -> UInt32 {
        let b = try take(4)
        let i = b.startIndex
        return UInt32(b[i]) | (UInt32(b[i + 1]) << 8) | (UInt32(b[i + 2]) << 16) | (UInt32(b[i + 3]) << 24)
    }
    mutating func f32() throws -> (Float, Int) {
        let offset = pos
        let bits = try u32()
        return (Float(bitPattern: bits), offset)
    }
    mutating func coord() throws -> Float {
        let (v, off) = try f32()
        if !v.isFinite { throw DecodeError.invalidValue(offset: off) }
        return v
    }
    mutating func size() throws -> Float {
        let off = pos
        let v = try coord()
        if v < 0 { throw DecodeError.invalidValue(offset: off) }
        return v
    }
    mutating func rect() throws -> DamageRect {
        let x = try coord(); let y = try coord(); let w = try size(); let h = try size()
        return DamageRect(x: x, y: y, w: w, h: h)
    }
}

public func decode(_ bytes: [UInt8]) throws -> EncodedFrame {
    var r = Reader(buf: bytes)
    let magic = try r.take(4)
    if Array(magic) != FORMAT_MAGIC { throw DecodeError.badMagic }
    let version = try r.u16()
    if version != FORMAT_VERSION { throw DecodeError.unsupportedVersion(version) }
    let flags = try r.u16()
    if flags != 0 { throw DecodeError.unsupportedFlags(flags) }
    let primitiveCount = Int(try r.u32())
    let damageCount = Int(try r.u32())
    let glyphTotalDeclared = try r.u32()
    let glyphTotalOffset = r.pos - 4
    let declared = try r.u32()
    if declared != UInt32(bytes.count) {
        throw DecodeError.lengthMismatch(declared: declared, actual: bytes.count)
    }
    let (damageBytes, o1) = damageCount.multipliedReportingOverflow(by: 16)
    if o1 || bytes.count - r.pos < damageBytes {
        throw DecodeError.truncated(offset: r.pos, needed: damageCount > Int.max / 16 ? Int.max : damageBytes)
    }
    var damage: [DamageRect] = []
    damage.reserveCapacity(damageCount)
    for _ in 0..<damageCount { damage.append(try r.rect()) }
    let remaining = bytes.count - r.pos
    var primitives: [EncodedPrimitive] = []
    primitives.reserveCapacity(min(primitiveCount, remaining))
    var glyphTotal = 0
    for _ in 0..<primitiveCount {
        let tagOffset = r.pos
        let tag = try r.take(1).first!
        switch tag {
        case 0x01:
            let rect = try r.rect()
            let rgba = try r.u32()
            primitives.append(.rect(x: rect.x, y: rect.y, w: rect.w, h: rect.h, rgba: rgba))
        case 0x02:
            let x = try r.coord()
            let y = try r.coord()
            let rgba = try r.u32()
            let n = Int(try r.u32())
            let (nb, o) = n.multipliedReportingOverflow(by: 12)
            if o || bytes.count - r.pos < nb {
                throw DecodeError.truncated(offset: r.pos, needed: n > Int.max / 12 ? Int.max : nb)
            }
            let (gt, og) = glyphTotal.addingReportingOverflow(n)
            if og { throw DecodeError.invalidValue(offset: glyphTotalOffset) }
            glyphTotal = gt
            var glyphs: [EncodedGlyph] = []
            glyphs.reserveCapacity(n)
            for _ in 0..<n {
                let id = try r.u32()
                let dx = try r.coord()
                let dy = try r.coord()
                glyphs.append(EncodedGlyph(glyphID: id, dx: dx, dy: dy))
            }
            primitives.append(.glyphRun(x: x, y: y, rgba: rgba, glyphs: glyphs))
        case 0x03:
            let x = try r.coord()
            let y = try r.coord()
            let h = try r.size()
            let rgba = try r.u32()
            primitives.append(.caret(x: x, y: y, h: h, rgba: rgba))
        default:
            throw DecodeError.invalidTag(offset: tagOffset, tag: tag)
        }
    }
    if r.pos != bytes.count {
        throw DecodeError.trailingBytes(offset: r.pos)
    }
    if UInt64(glyphTotal) != UInt64(glyphTotalDeclared) {
        throw DecodeError.invalidValue(offset: glyphTotalOffset)
    }
    return EncodedFrame(damage: damage, primitives: primitives)
}
