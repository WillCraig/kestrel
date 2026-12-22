// SSH wire-format primitives (RFC 4251): strings, uint32, booleans, name-lists,
// and arbitrary-precision integers (mpint), plus monotonic deadline helpers.
import Foundation

/// Bounds-checked reader over SSH wire data. All failures are typed protocol
/// errors instead of traps, because every byte here is untrusted server input.
struct SSHReader {
    private let bytes: [UInt8]
    private var offset: Int

    init(_ bytes: [UInt8]) {
        self.bytes = bytes
        self.offset = 0
    }

    var remaining: Int { bytes.count - offset }
    var isAtEnd: Bool { offset == bytes.count }

    mutating func readByte() throws -> UInt8 {
        guard offset < bytes.count else {
            throw SSHError.protocolError("truncated SSH wire data")
        }
        defer { offset += 1 }
        return bytes[offset]
    }

    mutating func readUInt32() throws -> UInt32 {
        let start = offset
        guard remaining >= 4 else {
            throw SSHError.protocolError("truncated SSH uint32")
        }
        defer { offset = start + 4 }
        return UInt32(bytes[start]) << 24
            | UInt32(bytes[start + 1]) << 16
            | UInt32(bytes[start + 2]) << 8
            | UInt32(bytes[start + 3])
    }

    mutating func readBoolean() throws -> Bool {
        let value = try readByte()
        switch value {
        case 0: return false
        case 1: return true
        default:
            throw SSHError.protocolError("invalid SSH boolean value \(value)")
        }
    }

    mutating func readBytes(_ count: Int) throws -> [UInt8] {
        guard count >= 0, count <= remaining else {
            throw SSHError.protocolError("truncated SSH byte string")
        }
        let start = offset
        offset = start + count
        return Array(bytes[start..<offset])
    }

    mutating func readString() throws -> [UInt8] {
        let length = Int(try readUInt32())
        // Guard against hostile length claims before touching memory.
        guard length <= remaining else {
            throw SSHError.protocolError("truncated SSH string (declared \(length), \(remaining) left)")
        }
        return try readBytes(length)
    }

    mutating func readStringUTF8() throws -> String {
        let raw = try readString()
        guard let string = String(bytes: raw, encoding: .utf8) else {
            throw SSHError.protocolError("SSH string is not valid UTF-8")
        }
        return string
    }

    /// Reads a name-list: comma-separated US-ASCII names inside a string.
    mutating func readNameList() throws -> [String] {
        let raw = try readString()
        guard !raw.isEmpty else { return [] }
        guard let string = String(bytes: raw, encoding: .utf8) else {
            throw SSHError.protocolError("SSH name-list is not valid UTF-8")
        }
        let parts = string.split(separator: ",", omittingEmptySubsequences: false).map(String.init)
        if parts.contains(where: { $0.isEmpty }) {
            throw SSHError.protocolError("empty name in SSH name-list")
        }
        return parts
    }

    /// Reads an mpint as an unsigned big-endian magnitude (leading zero sign
    /// byte stripped). Negative mpints are rejected: no SSH value we consume
    /// may be negative.
    mutating func readMPInt() throws -> [UInt8] {
        let raw = try readString()
        guard let first = raw.first else { return [] }
        if first & 0x80 != 0 {
            throw SSHError.protocolError("unexpected negative mpint")
        }
        var start = 0
        while start < raw.count && raw[start] == 0 { start += 1 }
        return Array(raw[start...])
    }
}

/// Builds SSH wire data.
struct SSHWriter {
    private(set) var bytes: [UInt8] = []

    init() {}

    mutating func writeByte(_ value: UInt8) {
        bytes.append(value)
    }

    mutating func writeUInt32(_ value: UInt32) {
        bytes.append(UInt8((value >> 24) & 0xFF))
        bytes.append(UInt8((value >> 16) & 0xFF))
        bytes.append(UInt8((value >> 8) & 0xFF))
        bytes.append(UInt8(value & 0xFF))
    }

    mutating func writeBoolean(_ value: Bool) {
        bytes.append(value ? 1 : 0)
    }

    mutating func writeRaw(_ raw: [UInt8]) {
        bytes.append(contentsOf: raw)
    }

    mutating func writeString(_ raw: [UInt8]) {
        writeUInt32(UInt32(raw.count))
        bytes.append(contentsOf: raw)
    }

    mutating func writeString(_ string: String) {
        writeString(Array(string.utf8))
    }

    mutating func writeNameList(_ names: [String]) {
        writeString(names.joined(separator: ","))
    }

    /// Writes an unsigned big-endian magnitude as an SSH mpint.
    mutating func writeMPInt(_ unsignedBigEndian: [UInt8]) {
        writeString(Self.mpintBody(unsignedBigEndian))
    }

    static func mpintBody(_ unsignedBigEndian: [UInt8]) -> [UInt8] {
        var start = 0
        while start < unsignedBigEndian.count && unsignedBigEndian[start] == 0 {
            start += 1
        }
        if start == unsignedBigEndian.count {
            return []
        }
        var magnitude = Array(unsignedBigEndian[start...])
        if magnitude[0] & 0x80 != 0 {
            magnitude.insert(0, at: 0)
        }
        return magnitude
    }

    /// Full mpint encoding (uint32 length + body).
    static func mpintEncoded(_ unsignedBigEndian: [UInt8]) -> [UInt8] {
        var writer = SSHWriter()
        writer.writeMPInt(unsignedBigEndian)
        return writer.bytes
    }
}

/// Left-pads an unsigned big-endian value to a fixed byte width, rejecting
/// values that do not fit.
func sshFixedWidth(_ value: [UInt8], width: Int) throws -> [UInt8] {
    if value.count > width {
        throw SSHError.protocolError("integer too large for field")
    }
    if value.count == width { return value }
    return [UInt8](repeating: 0, count: width - value.count) + value
}

/// Parses a `uint32` seconds/attoseconds `Duration` into nanoseconds with
/// saturation. Negative durations are clamped to zero.
func sshDurationNanoseconds(_ duration: Duration) -> UInt64 {
    let components = duration.components
    if components.seconds < 0 { return 0 }
    let seconds = UInt64(components.seconds)
    let attoseconds = components.attoseconds > 0 ? UInt64(components.attoseconds) : 0
    let extra = attoseconds / 1_000_000_000
    let (product, overflow) = seconds.multipliedReportingOverflow(by: 1_000_000_000)
    if overflow { return UInt64.max }
    let (sum, sumOverflow) = product.addingReportingOverflow(extra)
    return sumOverflow ? UInt64.max : sum
}

/// Absolute monotonic deadline. `nil` means no deadline (or a zero timeout).
struct SSHDeadline {
    let nanoseconds: UInt64
    let timeout: Duration

    init?(timeout: Duration) {
        if timeout <= .zero { return nil }
        let delta = sshDurationNanoseconds(timeout)
        let now = DispatchTime.now().uptimeNanoseconds
        let (sum, overflow) = now.addingReportingOverflow(delta)
        self.nanoseconds = overflow ? UInt64.max : sum
        self.timeout = timeout
    }

    init(absoluteNanoseconds: UInt64, timeout: Duration) {
        self.nanoseconds = absoluteNanoseconds
        self.timeout = timeout
    }

    static func earliest(_ lhs: SSHDeadline?, _ rhs: SSHDeadline?) -> SSHDeadline? {
        switch (lhs, rhs) {
        case (nil, let rhs): return rhs
        case (let lhs, nil): return lhs
        case (let lhs?, let rhs?):
            return lhs.nanoseconds <= rhs.nanoseconds ? lhs : rhs
        }
    }

    var expired: Bool {
        DispatchTime.now().uptimeNanoseconds >= nanoseconds
    }

    var remainingNanoseconds: UInt64 {
        let now = DispatchTime.now().uptimeNanoseconds
        return now >= nanoseconds ? 0 : nanoseconds - now
    }

    /// Milliseconds for `poll(2)`, rounded up and clamped to a positive value.
    var pollMilliseconds: Int32 {
        let remaining = remainingNanoseconds
        if remaining == 0 { return 0 }
        let milliseconds = (remaining + 999_999) / 1_000_000
        if milliseconds > UInt64(Int32.max) { return Int32.max }
        return Int32(max(1, milliseconds))
    }

    /// Remaining seconds for `NSCondition.wait(until: Date)`.
    var waitSeconds: TimeInterval {
        Double(remainingNanoseconds) / 1_000_000_000.0
    }
}
