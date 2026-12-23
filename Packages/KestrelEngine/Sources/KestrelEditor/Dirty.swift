// Ported from core/crates/editor/src/dirty.rs
import Foundation
import KestrelBuffer

public enum ExternalChange: Equatable, Sendable {
    case unchanged, externalOnly, localOnly, conflict, deleted
}

public struct SavedFingerprint: Equatable, Hashable, Sendable {
    public var hash: UInt64
    public var byteLen: Int
    public var bufferVersion: UInt64
    public init(hash: UInt64, byteLen: Int, bufferVersion: UInt64) {
        self.hash = hash; self.byteLen = byteLen; self.bufferVersion = bufferVersion
    }
    /// Fingerprints disk bytes in `Buffer.load`'s decoded text space.
    /// `Buffer.load` is total/infallible today, so the `try!` cannot trap;
    /// keep this in sync with `Editor.adoptSavedBaseline(bytes:)` if the
    /// loader ever gains a real rejection path.
    public static func fromDiskBytes(_ bytes: [UInt8]) -> SavedFingerprint {
        let buffer = try! Buffer.load(bytes: bytes)
        let (h, len) = fingerprintBuffer(buffer)
        return SavedFingerprint(hash: h, byteLen: len, bufferVersion: 0)
    }
    public func matchesContent(_ other: SavedFingerprint) -> Bool {
        hash == other.hash && byteLen == other.byteLen
    }
}

private let FNV_OFFSET_BASIS: UInt64 = 0xcbf2_9ce4_8422_2325
private let FNV_PRIME: UInt64 = 0x0000_0100_0000_01b3

private struct HashWriter {
    var hash: UInt64 = FNV_OFFSET_BASIS
    var byteLen: Int = 0
    mutating func write(_ bytes: [UInt8]) {
        for b in bytes {
            hash ^= UInt64(b)
            hash = hash &* FNV_PRIME
        }
        byteLen += bytes.count
    }
    mutating func finish() -> (UInt64, Int) {
        var len = UInt64(byteLen)
        while len > 0 {
            hash ^= len & 0xff
            hash = hash &* FNV_PRIME
            len >>= 8
        }
        return (hash, byteLen)
    }
}

public func fingerprintBuffer(_ buffer: Buffer) -> (UInt64, Int) {
    let window = 32_768
    var writer = HashWriter()
    let len = buffer.lenChars
    var start = 0
    while start < len {
        let end = min(start + window, len)
        writer.write(Array(buffer.slice(start..<end).utf8))
        start = end
    }
    return writer.finish()
}
