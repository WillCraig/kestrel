// Exec daemon pure pieces: incremental lossy UTF-8 decoding and exit-code
// mapping. Process spawning/kill/wait machinery is a separate slice.
// Ported from core/crates/remote/src/exec.rs (and the shared decoder in
// core/crates/remote/src/pty.rs).
import Foundation

/// Incremental UTF-8 decoder for child output, which may contain arbitrary
/// bytes and may split a multi-byte character across reads. The
/// concatenation of every `push` result plus `finish` equals
/// `String(decoding: wholeInput, as: UTF8.self)` (Rust's
/// `String::from_utf8_lossy`): valid text passes through, invalid
/// sequences become U+FFFD, and an incomplete trailing sequence is held
/// until the next chunk (or flushed as one U+FFFD at end of input).
public struct LossyUtf8Decoder: Sendable {
    /// Bytes of an incomplete multi-byte sequence at the end of input seen
    /// so far. Always a strict prefix of some valid character.
    private var pending: [UInt8] = []

    public init() {}

    /// Decodes the next chunk of bytes. Returns an empty string when the
    /// chunk only completes (so far) the pending incomplete sequence.
    public mutating func push(_ chunk: [UInt8]) -> String {
        var rest: [UInt8]
        if pending.isEmpty {
            rest = chunk
        } else {
            rest = pending
            pending.removeAll(keepingCapacity: true)
            rest.append(contentsOf: chunk)
        }
        var out = ""
        var i = 0
        let n = rest.count
        while i < n {
            let b = rest[i]
            if b < 0x80 {
                out.unicodeScalars.append(UnicodeScalar(b))
                i += 1
                continue
            }
            // Determine expected sequence length and valid second-byte
            // range from the leading byte (Rust UTF-8 table).
            var needed = 0
            var secondMin: UInt8 = 0x80
            var secondMax: UInt8 = 0xBF
            switch b {
            case 0xC2...0xDF:
                needed = 1
            case 0xE0:
                needed = 2
                secondMin = 0xA0
            case 0xE1...0xEC, 0xEE...0xEF:
                needed = 2
            case 0xED:
                needed = 2
                secondMax = 0x9F
            case 0xF0:
                needed = 3
                secondMin = 0x90
            case 0xF1...0xF3:
                needed = 3
            case 0xF4:
                needed = 3
                secondMax = 0x8F
            default:
                // Standalone continuation, overlong lead (C0/C1) or > U+10FFFF.
                out.unicodeScalars.append(UnicodeScalar(0xFFFD)!)
                i += 1
                continue
            }
            // Consume as many valid continuation bytes as available.
            var consumed = 1
            var valid = true
            while consumed <= needed && i + consumed < n {
                let next = rest[i + consumed]
                if consumed == 1 {
                    if next < secondMin || next > secondMax {
                        valid = false
                        break
                    }
                } else if next < 0x80 || next > 0xBF {
                    valid = false
                    break
                }
                consumed += 1
            }
            if valid && consumed <= needed {
                // Ran out of input inside a still-valid prefix: hold it.
                pending.append(contentsOf: rest[i..<n])
                i = n
                break
            }
            if valid && consumed == needed + 1 {
                // Complete sequence.
                let scalarValue = decodeScalar(rest, i, total: needed + 1)
                if let scalar = UnicodeScalar(scalarValue) {
                    out.unicodeScalars.append(scalar)
                    i += needed + 1
                    continue
                }
            }
            // Definitely invalid: emit one replacement and resume after the
            // maximal invalid prefix consumed so far (at least the lead).
            out.unicodeScalars.append(UnicodeScalar(0xFFFD)!)
            i += consumed
        }
        return out
    }

    private func decodeScalar(_ bytes: [UInt8], _ start: Int, total: Int) -> UInt32 {
        switch total {
        case 2:
            return (UInt32(bytes[start] & 0x1F) << 6) | UInt32(bytes[start + 1] & 0x3F)
        case 3:
            return (UInt32(bytes[start] & 0x0F) << 12)
                | (UInt32(bytes[start + 1] & 0x3F) << 6)
                | UInt32(bytes[start + 2] & 0x3F)
        default:
            return (UInt32(bytes[start] & 0x07) << 18)
                | (UInt32(bytes[start + 1] & 0x3F) << 12)
                | (UInt32(bytes[start + 2] & 0x3F) << 6)
                | UInt32(bytes[start + 3] & 0x3F)
        }
    }

    /// Flushes any pending incomplete sequence at end of input. A truncated
    /// character becomes U+FFFD, matching lossy UTF-8 decoding.
    public mutating func finish() -> String {
        guard !pending.isEmpty else { return "" }
        pending.removeAll(keepingCapacity: true)
        return "\u{FFFD}"
    }
}

/// The wire `Exit.code` for a finished child: its exit code, or
/// `128 + signal` when terminated by a signal (the shell convention, needed
/// because protocol v1's `Exit` has no separate signal field).
public func remoteExitCode(exitCode: Int32?, signal: Int32?) -> Int32 {
    if let exitCode { return exitCode }
    if let signal { return 128 + signal }
    return -1
}
