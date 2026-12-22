// Shared syntax fold range type (used by KestrelEditor fold model and KestrelSyntax).
import Foundation

public struct FoldRange: Equatable, Hashable, Sendable {
    public var startByte: Int
    public var endByte: Int
    public var startRow: Int
    public var endRow: Int
    public init(startByte: Int, endByte: Int, startRow: Int, endRow: Int) {
        self.startByte = startByte
        self.endByte = endByte
        self.startRow = startRow
        self.endRow = endRow
    }
}
