import XCTest
import KestrelTheme

func hex(_ s: String, file: StaticString = #filePath, line: UInt = #line) -> Rgba {
    guard let color = parseHex(s) else {
        XCTFail("invalid hex in test: \(s)", file: file, line: line)
        return Rgba(0, 0, 0, 0)
    }
    return color
}

/// Deterministic SplitMix64 generator used in place of the Rust property tests
/// so test runs are reproducible with no external dependencies.
struct DeterministicRng {
    private var state: UInt64

    init(seed: UInt64) {
        self.state = seed
    }

    mutating func next() -> UInt64 {
        state &+= 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }

    mutating func int(upperBound: Int) -> Int {
        precondition(upperBound > 0)
        return Int(next() % UInt64(upperBound))
    }

    /// Generates a string of up to `maxLength` scalars including ASCII,
    /// JSON punctuation, whitespace and non-ASCII scalars.
    mutating func string(maxLength: Int) -> String {
        let length = int(upperBound: maxLength + 1)
        var scalars = String.UnicodeScalarView()
        for _ in 0..<length {
            let kind = int(upperBound: 10)
            switch kind {
            case 0...4:
                // Printable ASCII including JSON syntax and scope punctuation.
                let pool = Array("{}[]\",:.#*-, \t\n\\abcXYZ0123456789_é".unicodeScalars)
                scalars.append(pool[int(upperBound: pool.count)])
            case 5:
                scalars.append(Unicode.Scalar(0x20)!) // space
            case 6:
                scalars.append(Unicode.Scalar(0x09)!) // tab
            case 7:
                scalars.append(Unicode.Scalar(0x0A)!) // newline
            case 8:
                // Latin-1 supplement / Greek.
                let value = 0x00A0 + UInt32(int(upperBound: 0x0400))
                scalars.append(Unicode.Scalar(value)!)
            default:
                // Random BMP scalar excluding surrogates and controls.
                var value = UInt32(int(upperBound: 0xD7FF))
                if value < 0x20 { value = 0x41 }
                // Avoid lone surrogate range (0xD800...0xDFFF not generated).
                scalars.append(Unicode.Scalar(value)!)
            }
        }
        return String(scalars)
    }

    mutating func bytes(maxLength: Int) -> [UInt8] {
        let length = int(upperBound: maxLength + 1)
        var out = [UInt8]()
        out.reserveCapacity(length)
        for _ in 0..<length {
            out.append(UInt8(next() & 0xFF))
        }
        return out
    }
}
