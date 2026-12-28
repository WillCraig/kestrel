// Ported from core/crates/buffer/src/load.rs
import Foundation
import KestrelBufferBlood

public let DEFAULT_CHUNK_SIZE = 64 * 1024
public let DEFAULT_LARGE_FILE_THRESHOLD_BYTES: UInt64 = 8 * 1024 * 1024
private let SAMPLE_SIZE = 2048
private let MAX_CHUNK_SIZE = 1024 * 1024

public enum Encoding: Sendable, Hashable {
    case utf8, utf16Le, utf16Be, utf32Le, utf32Be

    public var bom: [UInt8] {
        var out = [UInt8](repeating: 0, count: 4)
        let n = Int(out.withUnsafeMutableBufferPointer {
            kestrel_buffer_encoding_bom(bloodCode, $0.baseAddress, $0.count)
        })
        return Array(out[0..<n])
    }

    /// Blood-side encoding code (see KestrelBufferBlood load.blood).
    var bloodCode: UInt32 {
        switch self {
        case .utf8: return 0
        case .utf16Le: return 1
        case .utf16Be: return 2
        case .utf32Le: return 3
        case .utf32Be: return 4
        }
    }

    init(bloodCode: UInt32) {
        switch bloodCode {
        case 1: self = .utf16Le
        case 2: self = .utf16Be
        case 3: self = .utf32Le
        case 4: self = .utf32Be
        default: self = .utf8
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
        var c: [UInt64] = [counts.lf, counts.crlf, counts.cr]
        let pending: UInt32 = c.withUnsafeMutableBufferPointer { cp in
            text.utf8.withContiguousStorageIfAvailable { buf in
                kestrel_buffer_count_line_endings_chunk(
                    buf.baseAddress, buf.count, cp.baseAddress, cp.count, pendingCR ? 1 : 0)
            } ?? UInt32.max
        }
        if pending == UInt32.max {
            // Non-contiguous UTF-8 view (not expected for String storage):
            // fall back to a copied byte array, still counted in Blood.
            let bytes = Array(text.utf8)
            pendingCR = bytes.withUnsafeBufferPointer { bp in
                c.withUnsafeMutableBufferPointer { cp in
                    kestrel_buffer_count_line_endings_chunk(
                        bp.baseAddress, bp.count, cp.baseAddress, cp.count, pendingCR ? 1 : 0)
                }
            } != 0
        } else {
            pendingCR = pending != 0
        }
        counts.lf = c[0]
        counts.crlf = c[1]
        counts.cr = c[2]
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
    // Packed: encoding | bomLen << 8 | lowConfidence << 16 (Blood detection,
    // including the UTF-16 zero-byte heuristic).
    let packed = sample.withUnsafeBufferPointer {
        kestrel_buffer_detect_encoding($0.baseAddress, $0.count)
    }
    return (
        Encoding(bloodCode: UInt32(packed & 0xFF)),
        Int((packed >> 8) & 0xFF),
        ((packed >> 16) & 1) != 0
    )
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
        let packed = bytes.withUnsafeBufferPointer {
            kestrel_buffer_utf8_validate($0.baseAddress, $0.count, UInt64(max(0, start)))
        }
        let errField = Int(packed >> 32)
        return (Int(packed & 0xFFFF_FFFF), errField == 0 ? nil : errField - 1)
    }

    mutating func decode(_ bytes: [UInt8], out: inout [UInt8], replacements: inout Int, eof: Bool) {
        let input: [UInt8] = carry.isEmpty ? bytes : carry + bytes
        carry.removeAll(keepingCapacity: true)
        var cap = max(16, input.count * 3 + 3)
        while true {
            var buf = [UInt8](repeating: 0, count: cap)
            var meta = [UInt64](repeating: 0, count: 3)
            let needed = Int(input.withUnsafeBufferPointer { ip in
                buf.withUnsafeMutableBufferPointer { op in
                    meta.withUnsafeMutableBufferPointer { mp in
                        kestrel_buffer_decode_utf8(
                            ip.baseAddress, ip.count, op.baseAddress, op.count, eof ? 1 : 0,
                            mp.baseAddress, mp.count)
                    }
                }
            })
            if needed <= cap {
                out.append(contentsOf: buf[0..<needed])
                replacements += Int(meta[2])
                let consumed = Int(meta[0])
                if consumed < input.count { carry.append(contentsOf: input[consumed...]) }
                break
            }
            cap = needed
        }
    }
}

internal struct UTF16Decoder {
    let bigEndian: Bool
    var carryByte: UInt8?
    var pendingHigh: UInt16?

    init(bigEndian: Bool) { self.bigEndian = bigEndian }

    mutating func decode(_ bytes: [UInt8], out: inout String, replacements: inout Int, eof: Bool) {
        // state = [pendingHigh(-1), carryByte(-1), replacements, neededOut]
        var state: [Int64] = [
            pendingHigh.map { Int64($0) } ?? -1,
            carryByte.map { Int64($0) } ?? -1,
            0, 0,
        ]
        var cap = max(16, bytes.count * 3 / 2 + 4)
        while true {
            var buf = [UInt8](repeating: 0, count: cap)
            let savedState = state
            let needed = Int(bytes.withUnsafeBufferPointer { bp in
                buf.withUnsafeMutableBufferPointer { op in
                    state.withUnsafeMutableBufferPointer { sp in
                        kestrel_buffer_decode_utf16(
                            bp.baseAddress, bp.count, bigEndian ? 1 : 0,
                            sp.baseAddress, sp.count, op.baseAddress, op.count, eof ? 1 : 0)
                    }
                }
            })
            if needed <= cap {
                out.append(String(decoding: buf[0..<needed], as: UTF8.self))
                replacements += Int(state[2])
                pendingHigh = state[0] >= 0 ? UInt16(state[0]) : nil
                carryByte = state[1] >= 0 ? UInt8(state[1]) : nil
                break
            }
            state = savedState
            cap = needed
        }
    }
}

internal struct UTF32Decoder {
    let bigEndian: Bool
    var carry: [UInt8] = []

    init(bigEndian: Bool) { self.bigEndian = bigEndian }

    mutating func decode(_ bytes: [UInt8], out: inout String, replacements: inout Int, eof: Bool) {
        let input: [UInt8] = carry.isEmpty ? bytes : carry + bytes
        carry.removeAll(keepingCapacity: true)
        var cap = max(16, input.count + 3)
        while true {
            var buf = [UInt8](repeating: 0, count: cap)
            var meta = [UInt64](repeating: 0, count: 3)
            let needed = Int(input.withUnsafeBufferPointer { ip in
                buf.withUnsafeMutableBufferPointer { op in
                    meta.withUnsafeMutableBufferPointer { mp in
                        kestrel_buffer_decode_utf32(
                            ip.baseAddress, ip.count, bigEndian ? 1 : 0,
                            op.baseAddress, op.count, mp.baseAddress, mp.count, eof ? 1 : 0)
                    }
                }
            })
            if needed <= cap {
                out.append(String(decoding: buf[0..<needed], as: UTF8.self))
                replacements += Int(meta[2])
                let consumed = Int(meta[0])
                if consumed < input.count { carry.append(contentsOf: input[consumed...]) }
                break
            }
            cap = needed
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
            try writeEncoded(isUTF16: true, bigEndian: meta.encoding == .utf16Be, write)
        case .utf32Le, .utf32Be:
            try writeEncoded(isUTF16: false, bigEndian: meta.encoding == .utf32Be, write)
        }
    }

    /// UTF-16/UTF-32 write-back through the Blood encoders. Mirrors the
    /// original 8 KiB scratch contract: encoded bytes accumulate in a
    /// scratch buffer flushed once it reaches 8192 bytes, and flushes never
    /// split a scalar (surrogate pairs stay whole) because the Blood
    /// encoder stops at scalar boundaries within the flush budget.
    private func writeEncoded(
        isUTF16: Bool, bigEndian: Bool, _ write: ([UInt8]) throws -> Void
    ) throws {
        var scratch: [UInt8] = []
        scratch.reserveCapacity(8192 + 8)
        for chunk in storage.chunks {
            var offset = 0
            while offset < chunk.bytes.count {
                if scratch.count >= 8192 {
                    try write(scratch)
                    scratch.removeAll(keepingCapacity: true)
                }
                let (consumed, written) = encodeChunk(
                    chunk.bytes, from: offset, isUTF16: isUTF16, bigEndian: bigEndian,
                    scratch: &scratch)
                offset += consumed
                if consumed == 0 && written == 0 { break }
            }
        }
        if !scratch.isEmpty { try write(scratch) }
    }

    /// Encodes a prefix of `bytes[from...]` into the scratch spare capacity
    /// (at most `8196 - scratch.count` bytes, never splitting a scalar).
    /// Returns (consumed input bytes, written output bytes).
    private func encodeChunk(
        _ bytes: [UInt8], from offset: Int, isUTF16: Bool, bigEndian: Bool,
        scratch: inout [UInt8]
    ) -> (consumed: Int, written: Int) {
        let budget = 8196 - scratch.count
        let oldCount = scratch.count
        let cap = oldCount + budget
        if scratch.capacity < cap { scratch.reserveCapacity(cap) }
        while scratch.count < cap { scratch.append(0) }
        var meta = [UInt64](repeating: 0, count: 2)
        let written = bytes.withUnsafeBufferPointer { bp in
            scratch.withUnsafeMutableBufferPointer { sp in
                meta.withUnsafeMutableBufferPointer { mp in
                    let ptr = bp.baseAddress!.advanced(by: offset)
                    let remaining = bp.count - offset
                    let spare = sp.baseAddress!.advanced(by: oldCount)
                    if isUTF16 {
                        return Int(kestrel_buffer_encode_utf16(
                            ptr, remaining, bigEndian ? 1 : 0, spare, budget,
                            mp.baseAddress, mp.count))
                    }
                    return Int(kestrel_buffer_encode_utf32(
                        ptr, remaining, bigEndian ? 1 : 0, spare, budget,
                        mp.baseAddress, mp.count))
                }
            }
        }
        if written < budget { scratch.removeLast(budget - written) }
        return (Int(meta[0]), written)
    }
}
