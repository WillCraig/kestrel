// Ported from core/crates/buffer/src/anchor.rs
import Foundation

/// Which side of an insertion at the anchor's exact position the anchor sticks to.
public enum Bias: UInt8, Hashable, Sendable {
    case left = 0
    case right = 1
}

internal enum Edit: Equatable {
    case insert(at: Int, len: Int)
    case delete(start: Int, end: Int)

    func transform(_ offset: Int, _ bias: Bias) -> Int {
        switch self {
        case let .insert(at, len):
            if at < offset { return offset.addingReportingOverflow(len).overflow ? Int.max : offset + len }
            if at > offset { return offset }
            switch bias {
            case .left: return offset
            case .right:
                let (r, o) = offset.addingReportingOverflow(len)
                return o ? Int.max : r
            }
        case let .delete(start, end):
            if offset < start { return offset }
            if offset >= end {
                let (d, o) = end.subtractingReportingOverflow(start)
                return o ? 0 : offset.subtractingReportingOverflow(d).partialValue
            }
            return start
        }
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
        var result = offset
        if version <= buffer.version {
            for edit in buffer.editLog.editsSince(version) {
                result = edit.transform(result, bias)
            }
        }
        return min(result, buffer.lenChars)
    }
}

extension Buffer {
    /// Creates an anchor at a char offset in the current version of this buffer.
    public func anchorAt(_ offset: Int, bias: Bias) -> Anchor {
        Anchor(offset: min(max(offset, 0), lenChars), bias: bias, version: version)
    }

    /// Resolves many anchors in one batch, identical to per-anchor resolution.
    public func resolveAnchors(_ anchors: [Anchor]) -> [Int] {
        anchors.map { $0.resolve(self) }
    }
}
