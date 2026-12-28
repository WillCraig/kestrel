// Ported from core/crates/buffer/src/anchor.rs
// Edit transform and anchor resolution delegate to KestrelBufferBlood
// (anchor.blood). The Blood functions are stateless pure scans, so no
// state or lock crosses FFI; EditLog storage stays here.
import Foundation
import KestrelBufferBlood

/// Which side of an insertion at the anchor's exact position the anchor sticks to.
public enum Bias: UInt8, Hashable, Sendable {
    case left = 0
    case right = 1
}

internal enum Edit: Equatable {
    case insert(at: Int, len: Int)
    case delete(start: Int, end: Int)

    func transform(_ offset: Int, _ bias: Bias) -> Int {
        let (kind, a, b): (UInt32, Int64, Int64)
        switch self {
        case let .insert(at, len):
            kind = 0
            a = Int64(at)
            b = Int64(len)
        case let .delete(start, end):
            kind = 1
            a = Int64(start)
            b = Int64(end)
        }
        return Int(kestrel_buffer_edit_transform(kind, a, b, Int64(offset), bias == .right ? 1 : 0))
    }
}

internal struct EditLog {
    var baseVersion: UInt64 = 0
    var edits: [Edit] = []

    init() {}
    init(emptyAt version: UInt64) { baseVersion = version }
    mutating func record(_ edit: Edit) { edits.append(edit) }
    var len: Int { edits.count }
    mutating func prune(beforeVersion: UInt64, currentVersion: UInt64) {
        let target = min(beforeVersion, currentVersion)
        if target <= baseVersion { return }
        let drop = min(Int(target - baseVersion), edits.count)
        edits.removeFirst(drop)
        baseVersion += UInt64(drop)
    }
    func editsSince(_ version: UInt64) -> ArraySlice<Edit> {
        let start = Int(min(version.saturatingSub(baseVersion), UInt64(edits.count)))
        return edits[start...]
    }

    /// Flat (kind, a, b) triples for the Blood batch resolver: inserts use
    /// (at, len), deletes use (start, end).
    var flatArrays: (kinds: [UInt8], starts: [Int64], ends: [Int64]) {
        var kinds: [UInt8] = []
        var starts: [Int64] = []
        var ends: [Int64] = []
        kinds.reserveCapacity(edits.count)
        starts.reserveCapacity(edits.count)
        ends.reserveCapacity(edits.count)
        for edit in edits {
            switch edit {
            case let .insert(at, len):
                kinds.append(0)
                starts.append(Int64(at))
                ends.append(Int64(len))
            case let .delete(start, end):
                kinds.append(1)
                starts.append(Int64(start))
                ends.append(Int64(end))
            }
        }
        return (kinds, starts, ends)
    }
}

private extension UInt64 {
    func saturatingSub(_ other: UInt64) -> UInt64 { self > other ? self - other : 0 }
}

/// A position in a buffer that stays valid across edits.
public struct Anchor: Hashable, Sendable {
    public let offset: Int
    public let bias: Bias
    public let version: UInt64

    /// Creates an anchor at `offset` in version 0.
    public init(offset: Int, bias: Bias) {
        self.offset = offset
        self.bias = bias
        self.version = 0
    }

    internal init(offset: Int, bias: Bias, version: UInt64) {
        self.offset = offset
        self.bias = bias
        self.version = version
    }

    /// Resolves this anchor to a char offset in `buffer`'s current text.
    public func resolve(_ buffer: Buffer) -> Int {
        buffer.resolveAnchors([self])[0]
    }
}

extension Buffer {
    /// Creates an anchor at a char offset in the current version of this buffer.
    public func anchorAt(_ offset: Int, bias: Bias) -> Anchor {
        Anchor(offset: min(max(offset, 0), lenChars), bias: bias, version: version)
    }

    /// Resolves many anchors in one batch, identical to per-anchor resolution.
    public func resolveAnchors(_ anchors: [Anchor]) -> [Int] {
        if anchors.isEmpty { return [] }
        let flat = editLog.flatArrays
        let offsets = anchors.map { Int64($0.offset) }
        let versions = anchors.map { $0.version }
        let biases = anchors.map { $0.bias == .right ? UInt8(1) : UInt8(0) }
        var out = [Int64](repeating: 0, count: anchors.count)
        let baseVersion = editLog.baseVersion
        let currentVersion = version
        let totalChars = lenChars
        flat.kinds.withUnsafeBufferPointer { kp in
            flat.starts.withUnsafeBufferPointer { sp in
                flat.ends.withUnsafeBufferPointer { ep in
                    offsets.withUnsafeBufferPointer { op in
                        versions.withUnsafeBufferPointer { vp in
                            biases.withUnsafeBufferPointer { bp in
                                out.withUnsafeMutableBufferPointer { outp in
                                    _ = kestrel_buffer_resolve_anchors(
                                        kp.baseAddress, kp.count,
                                        sp.baseAddress, sp.count,
                                        ep.baseAddress, ep.count,
                                        baseVersion,
                                        op.baseAddress, op.count,
                                        vp.baseAddress, vp.count,
                                        bp.baseAddress, bp.count,
                                        currentVersion,
                                        UInt64(totalChars),
                                        outp.baseAddress, outp.count
                                    )
                                }
                            }
                        }
                    }
                }
            }
        }
        return out.map { Int($0) }
    }
}
