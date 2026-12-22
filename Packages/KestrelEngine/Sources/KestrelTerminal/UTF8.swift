// Ported from the UTF-8 handling used by core/crates/terminal/src/vt.rs (vte)
// and core/crates/remote/src/{pty,exec}.rs.

internal enum UTF8Step {
    case scalar(Unicode.Scalar, Int)
    case invalid(Int)
    case incomplete
}

/// Decodes one UTF-8 scalar starting at `index` in `bytes`, bounded by `end`.
/// Returns `.incomplete` when the remaining bytes are a strict prefix of a
/// valid sequence, otherwise `.scalar(scalar, byteLength)` or
/// `.invalid(byteLength)` with Rust `from_utf8` error lengths.
@inline(__always)
internal func decodeUTF8(_ bytes: [UInt8], at index: Int, end: Int) -> UTF8Step {
    let b0 = bytes[index]
    if b0 < 0x80 {
        guard let scalar = Unicode.Scalar(UInt32(b0)) else { return .invalid(1) }
        return .scalar(scalar, 1)
    }
    if b0 >= 0xC2 && b0 <= 0xDF {
        if index + 1 >= end { return .incomplete }
        let b1 = bytes[index + 1]
        if b1 & 0xC0 != 0x80 { return .invalid(1) }
        let value = (UInt32(b0 & 0x1F) << 6) | UInt32(b1 & 0x3F)
        return scalarStep(value, 2)
    }
    if b0 >= 0xE0 && b0 <= 0xEF {
        if index + 1 >= end { return .incomplete }
        let b1 = bytes[index + 1]
        if b0 == 0xE0 {
            if b1 < 0xA0 || b1 > 0xBF { return .invalid(1) }
        } else if b0 == 0xED {
            if b1 < 0x80 || b1 > 0x9F { return .invalid(1) }
        } else if b1 & 0xC0 != 0x80 {
            return .invalid(1)
        }
        if index + 2 >= end { return .incomplete }
        let b2 = bytes[index + 2]
        if b2 & 0xC0 != 0x80 { return .invalid(2) }
        let value = (UInt32(b0 & 0x0F) << 12) | (UInt32(b1 & 0x3F) << 6) | UInt32(b2 & 0x3F)
        return scalarStep(value, 3)
    }
    if b0 >= 0xF0 && b0 <= 0xF4 {
        if index + 1 >= end { return .incomplete }
        let b1 = bytes[index + 1]
        if b0 == 0xF0 {
            if b1 < 0x90 || b1 > 0xBF { return .invalid(1) }
        } else if b0 == 0xF4 {
            if b1 < 0x80 || b1 > 0x8F { return .invalid(1) }
        } else if b1 & 0xC0 != 0x80 {
            return .invalid(1)
        }
        if index + 2 >= end { return .incomplete }
        let b2 = bytes[index + 2]
        if b2 & 0xC0 != 0x80 { return .invalid(2) }
        if index + 3 >= end { return .incomplete }
        let b3 = bytes[index + 3]
        if b3 & 0xC0 != 0x80 { return .invalid(3) }
        let value = (UInt32(b0 & 0x07) << 18)
            | (UInt32(b1 & 0x3F) << 12)
            | (UInt32(b2 & 0x3F) << 6)
            | UInt32(b3 & 0x3F)
        return scalarStep(value, 4)
    }
    return .invalid(1)
}

@inline(__always)
private func scalarStep(_ value: UInt32, _ length: Int) -> UTF8Step {
    guard let scalar = Unicode.Scalar(value) else { return .invalid(1) }
    return .scalar(scalar, length)
}
