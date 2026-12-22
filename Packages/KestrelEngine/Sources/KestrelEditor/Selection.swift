// Ported from core/crates/editor/src/lib.rs
import Foundation
import KestrelBuffer

/// A selection in char offsets. `head` is where the cursor is drawn.
public struct Selection: Equatable, Hashable, Sendable {
    public var anchor: Int
    public var head: Int
    public init(anchor: Int, head: Int) { self.anchor = anchor; self.head = head }
    public static func cursor(_ at: Int) -> Selection { Selection(anchor: at, head: at) }
    public var start: Int { min(anchor, head) }
    public var end: Int { max(anchor, head) }
}

/// A sorted, non-overlapping set of selections (multi-cursor).
public struct SelectionSet: Equatable, Sendable {
    public private(set) var selections: [Selection] = []
    public init() {}
    public init(_ selections: [Selection]) {
        self.selections = selections
        normalizeInPlace()
    }

    public mutating func add(_ sel: Selection) {
        selections.append(sel)
        normalizeInPlace()
    }

    private mutating func normalizeInPlace() {
        selections.sort { a, b in
            if a.start != b.start { return a.start < b.start }
            return a.end < b.end
        }
        var merged: [Selection] = []
        merged.reserveCapacity(selections.count)
        for s in selections {
            if let last = merged.last, s.start <= last.end {
                let end = max(last.end, s.end)
                merged[merged.count - 1] = Selection(anchor: last.start, head: end)
            } else {
                merged.append(s)
            }
        }
        selections = merged
    }

    public var asSlice: [Selection] { selections }
    public var len: Int { selections.count }
    public var isEmpty: Bool { selections.isEmpty }
    public subscript(index: Int) -> Selection { selections[index] }
}
