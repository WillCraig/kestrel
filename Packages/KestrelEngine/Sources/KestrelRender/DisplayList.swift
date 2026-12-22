// Ported from core/crates/render/src/lib.rs
import Foundation

public enum Primitive: Equatable {
    case rect(x: Float, y: Float, w: Float, h: Float, rgba: UInt32)
    case glyphRun(x: Float, y: Float, text: String, rgba: UInt32)
    case caret(x: Float, y: Float, h: Float, rgba: UInt32)
}

/// A frame's worth of draw primitives, in paint order.
public struct DisplayList: Equatable {
    public private(set) var items: [Primitive] = []
    public init() {}
    public mutating func push(_ p: Primitive) { items.append(p) }
    public var len: Int { items.count }
    public var isEmpty: Bool { items.isEmpty }
    public mutating func clear() { items.removeAll(keepingCapacity: true) }
    public var primitives: [Primitive] { items }
}
