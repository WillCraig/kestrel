// Port of `core/crates/theme/src/color.rs`.
//
// RGBA colors, hex parsing/formatting, and WCAG 2.x contrast math.
// Colors cross the JSON boundary as `"#rrggbb"` (opaque) or `"#rrggbbaa"`
// strings. Contrast uses the WCAG relative-luminance formula over the RGB
// channels; alpha is ignored (composite translucent colors yourself first).

import Foundation

/// Minimum contrast ratio for normal text at WCAG 2.x level AA.
public let MIN_CONTRAST_AA: Double = 4.5
/// Minimum contrast ratio for normal text at WCAG 2.x level AAA.
public let MIN_CONTRAST_AAA: Double = 7.0
/// Minimum contrast ratio for non-text UI components (WCAG 2.x AA, 1.4.11).
public let MIN_NON_TEXT_CONTRAST: Double = 3.0

/// An sRGB color with 8 bits per channel, including alpha.
public struct Rgba: Hashable, Comparable, Codable, CustomStringConvertible, Sendable {
    public let r: UInt8
    public let g: UInt8
    public let b: UInt8
    public let a: UInt8

    public init(_ r: UInt8, _ g: UInt8, _ b: UInt8, _ a: UInt8 = 255) {
        self.r = r
        self.g = g
        self.b = b
        self.a = a
    }

    /// Creates an opaque color.
    public static func rgb(_ r: UInt8, _ g: UInt8, _ b: UInt8) -> Rgba {
        Rgba(r, g, b, 255)
    }

    /// Parses `"#rrggbb"` or `"#rrggbbaa"` (hex digits are case-insensitive).
    public static func parse(_ s: String) -> Rgba? {
        parseHex(s)
    }

    /// Returns this color with a different alpha channel.
    public func withAlpha(_ alpha: UInt8) -> Rgba {
        Rgba(r, g, b, alpha)
    }

    /// Formats as `"#rrggbb"`, or `"#rrggbbaa"` when the color is translucent.
    public func toHex() -> String {
        if a == 255 {
            return String(format: "#%02x%02x%02x", Int(r), Int(g), Int(b))
        }
        return String(format: "#%02x%02x%02x%02x", Int(r), Int(g), Int(b), Int(a))
    }

    /// WCAG relative luminance in `0.0...1.0` (alpha ignored).
    public func luminance() -> Double {
        relativeLuminance(self)
    }

    /// WCAG contrast ratio against `other`, in `1.0...21.0`. Symmetric.
    public func contrastRatio(_ other: Rgba) -> Double {
        KestrelTheme.contrastRatio(self, other)
    }

    public var description: String {
        toHex()
    }

    public static func < (lhs: Rgba, rhs: Rgba) -> Bool {
        if lhs.r != rhs.r { return lhs.r < rhs.r }
        if lhs.g != rhs.g { return lhs.g < rhs.g }
        if lhs.b != rhs.b { return lhs.b < rhs.b }
        return lhs.a < rhs.a
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(toHex())
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let s = try container.decode(String.self)
        guard let value = parseHex(s) else {
            throw DecodingError.dataCorrupted(
                DecodingError.Context(
                    codingPath: decoder.codingPath,
                    debugDescription: "invalid color \(String(reflecting: s)): expected \"#rrggbb\" or \"#rrggbbaa\""
                )
            )
        }
        self = value
    }
}

private func hexNibble(_ byte: UInt8) -> UInt8? {
    switch byte {
    case 0x30...0x39: // '0'...'9'
        return byte - 0x30
    case 0x41...0x46: // 'A'...'F'
        return byte - 0x41 + 10
    case 0x61...0x66: // 'a'...'f'
        return byte - 0x61 + 10
    default:
        return nil
    }
}

/// Parses `"#rrggbb"` or `"#rrggbbaa"`.
///
/// The leading `#` is required and the `#rgb` shorthand is not accepted, so a
/// theme file cannot silently mean two different colors.
public func parseHex(_ s: String) -> Rgba? {
    let bytes = Array(s.utf8)
    guard bytes.first == 0x23 else { return nil } // '#'
    let digits = Array(bytes.dropFirst())
    guard digits.count == 6 || digits.count == 8 else { return nil }
    var values = [UInt8]()
    values.reserveCapacity(4)
    var index = 0
    while index < digits.count {
        guard let hi = hexNibble(digits[index]),
              let lo = hexNibble(digits[index + 1])
        else { return nil }
        values.append((hi << 4) | lo)
        index += 2
    }
    if values.count == 3 {
        return Rgba(values[0], values[1], values[2], 255)
    }
    return Rgba(values[0], values[1], values[2], values[3])
}

/// WCAG 2.x relative luminance of `c` (sRGB linearization, alpha ignored).
public func relativeLuminance(_ c: Rgba) -> Double {
    func linearize(_ channel: UInt8) -> Double {
        let s = Double(channel) / 255.0
        if s <= 0.03928 {
            return s / 12.92
        }
        return pow((s + 0.055) / 1.055, 2.4)
    }
    return 0.2126 * linearize(c.r) + 0.7152 * linearize(c.g) + 0.0722 * linearize(c.b)
}

/// WCAG contrast ratio between `a` and `b`: `(Llighter + 0.05) / (Ldarker + 0.05)`.
///
/// Always in `1.0...21.0`; identical colors give `1.0`, black vs white `21.0`.
public func contrastRatio(_ a: Rgba, _ b: Rgba) -> Double {
    let (la, lb) = (relativeLuminance(a), relativeLuminance(b))
    let (hi, lo) = la >= lb ? (la, lb) : (lb, la)
    return (hi + 0.05) / (lo + 0.05)
}
