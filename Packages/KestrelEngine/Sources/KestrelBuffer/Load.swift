// Ported from core/crates/buffer/src/load.rs
import Foundation

public let DEFAULT_CHUNK_SIZE = 64 * 1024
public let DEFAULT_LARGE_FILE_THRESHOLD_BYTES: UInt64 = 8 * 1024 * 1024
private let SAMPLE_SIZE = 2048
private let MAX_CHUNK_SIZE = 1024 * 1024
private let REPLACEMENT: Character = "\u{FFFD}"

public enum Encoding: Sendable, Hashable {
    case utf8, utf16Le, utf16Be, utf32Le, utf32Be

    public var bom: [UInt8] {
        switch self {
        case .utf8: return [0xEF, 0xBB, 0xBF]
        case .utf16Le: return [0xFF, 0xFE]
        case .utf16Be: return [0xFE, 0xFF]
        case .utf32Le: return [0xFF, 0xFE, 0x00, 0x00]
        case .utf32Be: return [0x00, 0x00, 0xFE, 0xFF]
        }
    }
}

public enum LineEnding: Sendable, Hashable {
    case lf, crlf, cr, mixed, none
    public var newlineString: String {
        switch self {
        case .crlf: return "\r\n"
        case .cr: return "\r"
        case .lf, .mixed, .none: return "\n"
        }
    }
}

public struct LineEndingCounts: Sendable, Hashable {
    public var lf: UInt64 = 0
    public var crlf: UInt64 = 0
    public var cr: UInt64 = 0
    public init() {}
    public var total: UInt64 { lf + crlf + cr }
    public var classify: LineEnding {
        let styles = (lf > 0 ? 1 : 0) + (crlf > 0 ? 1 : 0) + (cr > 0 ? 1 : 0)
        if styles == 0 { return .none }
        if styles == 1 {
            if crlf > 0 { return .crlf }
            if cr > 0 { return .cr }
            return .lf
        }
        return .mixed
    }
}

public func detectLineEndings(_ text: String) -> LineEnding {
    countLineEndings(text).classify
}

internal struct LineCounter {
    var counts = LineEndingCounts()
    var pendingCR = false
    mutating func observe(_ text: String) {
        for b in text.utf8 {
            switch b {
            case 0x0D:
                if pendingCR { counts.cr += 1 }
                pendingCR = true
            case 0x0A:
                if pendingCR {
                    counts.crlf += 1
                    pendingCR = false
                } else {
                    counts.lf += 1
                }
            default:
                if pendingCR {
                    counts.cr += 1
                    pendingCR = false
                }
            }
        }
    }
    mutating func finish() -> LineEndingCounts {
        if pendingCR {
            counts.cr += 1
            pendingCR = false
        }
        return counts
    }
}

internal func countLineEndings(_ text: String) -> LineEndingCounts {
    var c = LineCounter()
    c.observe(text)
    return c.finish()
}

public func detectEncoding(_ sample: [UInt8]) -> Encoding {
    detectEncodingAndBOM(sample).encoding
}

internal func detectEncodingAndBOM(_ sample: [UInt8]) -> (
    encoding: Encoding, bomLen: Int, lowConfidence: Bool
) {
    func startsWith(_ prefix: [UInt8]) -> Bool {
        sample.count >= prefix.count && Array(sample.prefix(prefix.count)) == prefix
    }
    if startsWith([0xFF, 0xFE, 0x00, 0x00]) { return (.utf32Le, 4, false) }
    if startsWith([0x00, 0x00, 0xFE, 0xFF]) { return (.utf32Be, 4, false) }
    if startsWith([0xFF, 0xFE]) { return (.utf16Le, 2, false) }
    if startsWith([0xFE, 0xFF]) { return (.utf16Be, 2, false) }
    if startsWith([0xEF, 0xBB, 0xBF]) { return (.utf8, 3, false) }
    if let m = heuristicUTF16(sample) {
        return (m.encoding, 0, m.lowConfidence)
    }
    return (.utf8, 0, false)
}

private func heuristicUTF16(_ sample: [UInt8]) -> (encoding: Encoding, lowConfidence: Bool)? {
    let pairs = min(sample.count / 2, 1024)
    if pairs < 2 { return nil }
    var leZeros = 0
    var beZeros = 0
    var leHits = 0
    var beHits = 0
    for i in 0..<pairs {
        let even = sample[2 * i]
        let odd = sample[2 * i + 1]
        if odd == 0 {
            leZeros += 1
            if even != 0 { leHits += 1 }
        }
        if even == 0 {
            beZeros += 1
            if odd != 0 { beHits += 1 }
        }
    }
    func direction(pairs: Int, zeros: Int, oppositeZeros: Int, hits: Int) -> Bool? {
        let perfect = hits == pairs
        if perfect { return pairs < 16 }
        if pairs >= 4 && zeros * 2 >= pairs && zeros > oppositeZeros && hits > 0 { return true }
        return nil
    }
    if let low = direction(pairs: pairs, zeros: leZeros, oppositeZeros: beZeros, hits: leHits) {
        return (.utf16Le, low)
    }
    if let low = direction(pairs: pairs, zeros: beZeros, oppositeZeros: leZeros, hits: beHits) {
        return (.utf16Be, low)
    }
    return nil
}

public enum HighlightScope: Sendable, Hashable { case full, viewportOnly }

public struct FeaturePolicy: Sendable, Hashable {
    public var softWrap: Bool
    public var highlightScope: HighlightScope
    public var lspEnabledByDefault: Bool
}

public struct LargeFileMode: Sendable, Hashable {
    public var thresholdBytes: UInt64
    public static let defaultMode = LargeFileMode(
        thresholdBytes: DEFAULT_LARGE_FILE_THRESHOLD_BYTES)
    public init(thresholdBytes: UInt64 = DEFAULT_LARGE_FILE_THRESHOLD_BYTES) {
        self.thresholdBytes = thresholdBytes
    }
    public func isLarge(_ byteLen: UInt64) -> Bool { byteLen >= thresholdBytes }
    public func policy(_ byteLen: UInt64) -> FeaturePolicy {
        if isLarge(byteLen) {
            return FeaturePolicy(
                softWrap: false, highlightScope: .viewportOnly, lspEnabledByDefault: false)
        }
        return FeaturePolicy(softWrap: true, highlightScope: .full, lspEnabledByDefault: true)
    }
}

public struct LoadOptions: Sendable, Hashable {
    public var chunkSize: Int
    public var largeFileMode: LargeFileMode
    public init(chunkSize: Int = DEFAULT_CHUNK_SIZE, largeFileMode: LargeFileMode = .defaultMode) {
        self.chunkSize = chunkSize
        self.largeFileMode = largeFileMode
    }
    var effectiveChunkSize: Int {
        if chunkSize == 0 { return DEFAULT_CHUNK_SIZE }
        return min(chunkSize, MAX_CHUNK_SIZE)
    }
}

public struct LoadMetadata: Sendable, Hashable {
    public var encoding: Encoding = .utf8
    public var hadBom: Bool = false
    public var encodingLowConfidence: Bool = false
    public var lineEndingCounts = LineEndingCounts()
    public var replacementCount: Int = 0
    public var sourceBytes: UInt64 = 0
    public var largeFileThresholdBytes: UInt64 = DEFAULT_LARGE_FILE_THRESHOLD_BYTES
    public var isLargeFile: Bool = false
    public var isBinary: Bool = false

    public init() {}

    static func forText(_ text: String) -> LoadMetadata {
        var m = LoadMetadata()
        m.lineEndingCounts = countLineEndings(text)
        m.sourceBytes = UInt64(text.utf8.count)
        m.isLargeFile = m.sourceBytes >= m.largeFileThresholdBytes
        m.isBinary = text.utf8.contains(0)
        return m
    }

    public var lineEnding: LineEnding { lineEndingCounts.classify }
    public var hadInvalidBytes: Bool { replacementCount > 0 }
    public func largeFileMode() -> LargeFileMode {
        LargeFileMode(thresholdBytes: largeFileThresholdBytes)
    }
    public func featurePolicy() -> FeaturePolicy { largeFileMode().policy(sourceBytes) }
}

public struct LoadProgress: Sendable, Hashable {
    public var bytesRead: UInt64
    public var charsLoaded: Int
}

public struct LoadError: Error, CustomStringConvertible {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var description: String { "failed to load buffer: \(message)" }
}

// MARK: - Incremental decoders

internal struct UTF8Decoder {
    var carry: [UInt8] = []

    /// Validates input per Rust `std::str::from_utf8`; returns (validUpTo, errorLen).
    /// errorLen == nil means incomplete sequence at end of input.
    static func validate(_ bytes: [UInt8], _ start: Int = 0) -> (validUpTo: Int, errorLen: Int?) {
        var i = start
        let n = bytes.count
        while i < n {
            let b0 = bytes[i]
            if b0 < 0x80 {
                i += 1
                continue
            }
            if b0 < 0xC2 { return (i, 1) }
            if b0 <= 0xDF {
                if i + 1 >= n { return (i, nil) }
                let b1 = bytes[i + 1]
                if b1 & 0xC0 != 0x80 { return (i, 1) }
                i += 2
                continue
            }
            if b0 <= 0xEF {
                if i + 1 >= n { return (i, nil) }
                let b1 = bytes[i + 1]
                let b2 = i + 2 < n ? bytes[i + 2] : 0
                if b0 == 0xE0 {
                    if !(0xA0...0xBF).contains(b1) { return (i, 1) }
                } else if b0 == 0xED {
                    if !(0x80...0x9F).contains(b1) { return (i, 1) }
                } else if b1 & 0xC0 != 0x80 {
                    return (i, 1)
                }
                if i + 2 >= n { return (i, nil) }
                if b2 & 0xC0 != 0x80 { return (i, 2) }
                i += 3
                continue
            }
            if b0 <= 0xF4 {
                if i + 1 >= n { return (i, nil) }
                let b1 = bytes[i + 1]
                if b0 == 0xF0 {
                    if !(0x90...0xBF).contains(b1) { return (i, 1) }
                } else if b0 == 0xF4 {
                    if !(0x80...0x8F).contains(b1) { return (i, 1) }
                } else if b1 & 0xC0 != 0x80 {
                    return (i, 1)
                }
                if i + 2 >= n { return (i, nil) }
                if bytes[i + 2] & 0xC0 != 0x80 { return (i, 2) }
                if i + 3 >= n { return (i, nil) }
                if bytes[i + 3] & 0xC0 != 0x80 { return (i, 3) }
                i += 4
                continue
            }
            return (i, 1)
        }
        return (n, nil)
    }

    mutating func decode(_ bytes: [UInt8], out: inout [UInt8], replacements: inout Int, eof: Bool) {
        var input: [UInt8]
        if carry.isEmpty {
            input = bytes
        } else {
            input = carry
            input.append(contentsOf: bytes)
            carry.removeAll(keepingCapacity: true)
        }
        var start = 0
        while start < input.count {
            let (validUpTo, errorLen) = UTF8Decoder.validate(input, start)
            if validUpTo > start {
                out.append(contentsOf: input[start..<validUpTo])
            }
            if let errLen = errorLen {
                // Replacement for invalid sequence.
                out.append(contentsOf: Array("\u{FFFD}".utf8))
                replacements += 1
                start = validUpTo + max(1, errLen)
                if start >= input.count { return }
            } else {
                if validUpTo < input.count {
                    if eof {
                        out.append(contentsOf: Array("\u{FFFD}".utf8))
                        replacements += 1
                    } else {
                        carry.append(contentsOf: input[validUpTo...])
                    }
                }
                return
            }
        }
    }
}

internal struct UTF16Decoder {
    let bigEndian: Bool
    var carryByte: UInt8?
    var pendingHigh: UInt16?

    init(bigEndian: Bool) { self.bigEndian = bigEndian }

    mutating func decode(_ bytes: [UInt8], out: inout String, replacements: inout Int, eof: Bool) {
        var buf: [UInt8] = []
        if let b = carryByte {
            buf.append(b)
            carryByte = nil
        }
        buf.append(contentsOf: bytes)
        var trailingInvalid = false
        if buf.count % 2 == 1 {
            let last = buf.removeLast()
            if eof { trailingInvalid = true } else { carryByte = last }
        }
        var units: [UInt16] = []
        units.reserveCapacity(buf.count / 2 + 1)
        var i = 0
        while i + 1 < buf.count {
            let a = UInt16(buf[i])
            let b = UInt16(buf[i + 1])
            let u: UInt16 = bigEndian ? (a << 8) | b : a | (b << 8)
            units.append(u)
            i += 2
        }
        if let high = pendingHigh {
            units.insert(high, at: 0)
            pendingHigh = nil
        }
        if !eof, let last = units.last, (0xD800..<0xDC00).contains(last) {
            units.removeLast()
            pendingHigh = last
        }
        var j = 0
        while j < units.count {
            let u = units[j]
            if (0xD800..<0xDC00).contains(u) {
                if j + 1 < units.count {
                    let low = units[j + 1]
                    if (0xDC00..<0xE000).contains(low) {
                        let scalar = 0x10000 + ((UInt32(u - 0xD800) << 10) | UInt32(low - 0xDC00))
                        out.append(Character(UnicodeScalar(scalar)!))
                        j += 2
                        continue
                    }
                }
                out.append(REPLACEMENT)
                replacements += 1
            } else if (0xDC00..<0xE000).contains(u) {
                out.append(REPLACEMENT)
                replacements += 1
            } else if let scalar = UnicodeScalar(UInt32(u)) {
                out.append(Character(scalar))
            }
            j += 1
        }
        if trailingInvalid {
            out.append(REPLACEMENT)
            replacements += 1
        }
    }
}

internal struct UTF32Decoder {
    let bigEndian: Bool
    var carry: [UInt8] = []

    init(bigEndian: Bool) { self.bigEndian = bigEndian }

    mutating func decode(_ bytes: [UInt8], out: inout String, replacements: inout Int, eof: Bool) {
        var buf = carry
        buf.append(contentsOf: bytes)
        carry.removeAll(keepingCapacity: true)
        var i = 0
        while i + 4 <= buf.count {
            let b0 = UInt32(buf[i])
            let b1 = UInt32(buf[i + 1])
            let b2 = UInt32(buf[i + 2])
            let b3 = UInt32(buf[i + 3])
            let cp: UInt32 =
                bigEndian
                ? (b0 << 24) | (b1 << 16) | (b2 << 8) | b3
                : b0 | (b1 << 8) | (b2 << 16) | (b3 << 24)
            if let scalar = UnicodeScalar(cp) {
                out.append(Character(scalar))
            } else {
                out.append(REPLACEMENT)
                replacements += 1
            }
            i += 4
        }
        let rem = buf[i...]
        if !rem.isEmpty {
            if eof {
                out.append(REPLACEMENT)
                replacements += 1
            } else {
                carry = Array(rem)
            }
        }
    }
}

private enum Decoder {
    case utf8(UTF8Decoder)
    case utf16(UTF16Decoder)
    case utf32(UTF32Decoder)

    mutating func decode(
        _ bytes: [UInt8], outBytes: inout [UInt8], outString: inout String,
        replacements: inout Int, eof: Bool
    ) {
        switch self {
        case .utf8(var d):
            d.decode(bytes, out: &outBytes, replacements: &replacements, eof: eof)
            self = .utf8(d)
        case .utf16(var d):
            d.decode(bytes, out: &outString, replacements: &replacements, eof: eof)
            self = .utf16(d)
        case .utf32(var d):
            d.decode(bytes, out: &outString, replacements: &replacements, eof: eof)
            self = .utf32(d)
        }
    }
}

extension Buffer {
    /// Loads bytes into a new buffer, detecting encoding and line endings.
    public static func load(
        _ data: Data, options: LoadOptions = LoadOptions(),
        progress: ((LoadProgress, Buffer) -> Void)? = nil
    ) throws -> Buffer {
        try load(bytes: Array(data), options: options, progress: progress)
    }

    public static func load(
        bytes: [UInt8], options: LoadOptions = LoadOptions(),
        progress: ((LoadProgress, Buffer) -> Void)? = nil
    ) throws -> Buffer {
        let chunkSize = options.effectiveChunkSize
        var buffer = Buffer()
        // Phase 1: sample.
        var sample: [UInt8] = []
        sample.reserveCapacity(SAMPLE_SIZE)
        var eof = false
        var sourceOffset = 0
        while sample.count < SAMPLE_SIZE && !eof {
            let want = min(chunkSize, SAMPLE_SIZE - sample.count)
            let n = min(want, bytes.count - sourceOffset)
            if n == 0 {
                eof = true
            } else {
                sample.append(contentsOf: bytes[sourceOffset..<(sourceOffset + n)])
                sourceOffset += n
            }
        }
        let (encoding, bomLen, lowConfidence) = detectEncodingAndBOM(sample)
        buffer.meta.encoding = encoding
        buffer.meta.hadBom = bomLen > 0
        buffer.meta.encodingLowConfidence = lowConfidence
        var decoder: Decoder
        switch encoding {
        case .utf8: decoder = .utf8(UTF8Decoder())
        case .utf16Le: decoder = .utf16(UTF16Decoder(bigEndian: false))
        case .utf16Be: decoder = .utf16(UTF16Decoder(bigEndian: true))
        case .utf32Le: decoder = .utf32(UTF32Decoder(bigEndian: false))
        case .utf32Be: decoder = .utf32(UTF32Decoder(bigEndian: true))
        }
        var counter = LineCounter()
        var replacements = 0
        var sawNul = false
        var outBytes: [UInt8] = []
        var outString = ""
        var bytesRead: UInt64 = 0

        func appendDecoded() {
            if encoding == .utf8 {
                if !outBytes.isEmpty {
                    if outBytes.contains(0) { sawNul = true }
                    counter.observe(String(decoding: outBytes, as: UTF8.self))
                    appendDecodedBytes(&buffer, outBytes)
                    outBytes.removeAll(keepingCapacity: true)
                }
            } else {
                if !outString.isEmpty {
                    counter.observe(outString)
                    let at = buffer.storage.totalChars
                    let newBytes = Array(outString.utf8)
                    buffer.storage.insert(at: at, bytes: newBytes)
                    outString.removeAll(keepingCapacity: true)
                }
            }
        }

        decoder.decode(
            Array(sample[bomLen...]), outBytes: &outBytes, outString: &outString,
            replacements: &replacements, eof: eof)
        bytesRead += UInt64(sample.count)
        appendDecoded()
        progress?(
            LoadProgress(bytesRead: bytesRead, charsLoaded: buffer.storage.totalChars), buffer)

        while !eof {
            let n = min(chunkSize, bytes.count - sourceOffset)
            if n == 0 {
                outBytes.removeAll(keepingCapacity: true)
                outString.removeAll(keepingCapacity: true)
                decoder.decode(
                    [], outBytes: &outBytes, outString: &outString,
                    replacements: &replacements, eof: true)
                let before = buffer.storage.totalChars
                appendDecoded()
                if buffer.storage.totalChars != before {
                    progress?(
                        LoadProgress(bytesRead: bytesRead, charsLoaded: buffer.storage.totalChars),
                        buffer)
                }
                eof = true
            } else {
                outBytes.removeAll(keepingCapacity: true)
                outString.removeAll(keepingCapacity: true)
                let slice = Array(bytes[sourceOffset..<(sourceOffset + n)])
                sourceOffset += n
                decoder.decode(
                    slice, outBytes: &outBytes, outString: &outString,
                    replacements: &replacements, eof: false)
                if encoding == .utf8 && outBytes.contains(0) { sawNul = true }
                bytesRead += UInt64(n)
                appendDecoded()
                progress?(
                    LoadProgress(bytesRead: bytesRead, charsLoaded: buffer.storage.totalChars),
                    buffer)
            }
        }
        buffer.meta.lineEndingCounts = counter.finish()
        buffer.meta.replacementCount = replacements
        buffer.meta.isBinary = sawNul
        buffer.meta.sourceBytes = bytesRead
        buffer.meta.largeFileThresholdBytes = options.largeFileMode.thresholdBytes
        buffer.meta.isLargeFile = options.largeFileMode.isLarge(bytesRead)
        return buffer
    }

    private static func appendDecodedBytes(_ buffer: inout Buffer, _ bytes: [UInt8]) {
        let at = buffer.storage.totalChars
        buffer.storage.insert(at: at, bytes: bytes)
    }

    /// Serializes the buffer in its detected encoding, restoring BOM and line endings.
    public func toBytes() -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(Int(meta.sourceBytes))
        // The closure above cannot throw; `writeTo` only rethrows writer errors.
        try! writeTo { out.append(contentsOf: $0) }
        return out
    }

    /// Streams the encoded bytes through `write`, preserving BOM, encoding and
    /// line endings exactly as `toBytes()` does.
    ///
    /// UTF-16/UTF-32 output is accumulated into an 8 KiB scratch buffer and
    /// flushed between scalar values (never splitting a surrogate pair),
    /// mirroring the Rust `Buffer::write_to` batching contract. UTF-8 writes
    /// one call per rope chunk after the optional BOM.
    public func writeTo(_ write: ([UInt8]) throws -> Void) throws {
        if meta.hadBom { try write(meta.encoding.bom) }
        switch meta.encoding {
        case .utf8:
            // core/crates/buffer/src/load.rs::utf16_write_to_mixed_scripts_byte_identical_le_and_be
            for chunk in storage.chunks { try write(chunk.bytes) }
        case .utf16Le, .utf16Be:
            let big = meta.encoding == .utf16Be
            var scratch: [UInt8] = []
            scratch.reserveCapacity(8192 + 4)
            for chunk in storage.chunks {
                let allBytes = chunk.bytes
                var i = 0
                while i < allBytes.count {
                    let (len, _) = Chunk.scalarInfo(allBytes, i)
                    let scalar = decodeScalar(allBytes, i, len)
                    if let s = UnicodeScalar(scalar) {
                        for u in Character(s).utf16 {
                            if big {
                                scratch.append(UInt8(u >> 8))
                                scratch.append(UInt8(u & 0xFF))
                            } else {
                                scratch.append(UInt8(u & 0xFF))
                                scratch.append(UInt8(u >> 8))
                            }
                        }
                    }
                    if scratch.count >= 8192 {
                        try write(scratch)
                        scratch.removeAll(keepingCapacity: true)
                    }
                    i += len
                }
            }
            if !scratch.isEmpty { try write(scratch) }
        case .utf32Le, .utf32Be:
            let big = meta.encoding == .utf32Be
            var scratch: [UInt8] = []
            scratch.reserveCapacity(8192 + 4)
            for chunk in storage.chunks {
                let allBytes = chunk.bytes
                var i = 0
                while i < allBytes.count {
                    let (len, _) = Chunk.scalarInfo(allBytes, i)
                    let scalar = decodeScalar(allBytes, i, len)
                    if big {
                        scratch.append(UInt8((scalar >> 24) & 0xFF))
                        scratch.append(UInt8((scalar >> 16) & 0xFF))
                        scratch.append(UInt8((scalar >> 8) & 0xFF))
                        scratch.append(UInt8(scalar & 0xFF))
                    } else {
                        scratch.append(UInt8(scalar & 0xFF))
                        scratch.append(UInt8((scalar >> 8) & 0xFF))
                        scratch.append(UInt8((scalar >> 16) & 0xFF))
                        scratch.append(UInt8((scalar >> 24) & 0xFF))
                    }
                    if scratch.count >= 8192 {
                        try write(scratch)
                        scratch.removeAll(keepingCapacity: true)
                    }
                    i += len
                }
            }
            if !scratch.isEmpty { try write(scratch) }
        }
    }

    private func decodeScalar(_ bytes: [UInt8], _ i: Int, _ len: Int) -> UInt32 {
        switch len {
        case 1: return UInt32(bytes[i])
        case 2: return (UInt32(bytes[i] & 0x1F) << 6) | UInt32(bytes[i + 1] & 0x3F)
        case 3:
            return (UInt32(bytes[i] & 0x0F) << 12) | (UInt32(bytes[i + 1] & 0x3F) << 6)
                | UInt32(bytes[i + 2] & 0x3F)
        default:
            return (UInt32(bytes[i] & 0x07) << 18) | (UInt32(bytes[i + 1] & 0x3F) << 12)
                | (UInt32(bytes[i + 2] & 0x3F) << 6) | UInt32(bytes[i + 3] & 0x3F)
        }
    }
}
