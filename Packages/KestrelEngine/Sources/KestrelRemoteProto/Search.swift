// Payloads for host-side project search (`Search`).
// Ported from core/crates/remote-proto/src/v1/search.rs.
import Foundation

/// One match streamed by a `Search` request.
public struct SearchHit: Equatable, Sendable, WireMessage {
    public var path: String
    /// 1-based line number of the match.
    public var line: UInt64
    /// 1-based character column of the match start, when reported.
    public var column: UInt64?
    /// The full text of the matching line, without its trailing newline.
    public var text: String

    public init(path: String, line: UInt64, column: UInt64? = nil, text: String) {
        self.path = path
        self.line = line
        self.column = column
        self.text = text
    }

    public func toWireJSON() -> JSONValue {
        .object([
            JSONMember(key: "path", value: .string(path)),
            JSONMember(key: "line", value: .uint(line)),
            JSONMember(key: "column", value: column.map { .uint($0) } ?? .null),
            JSONMember(key: "text", value: .string(text)),
        ])
    }

    public static func fromWireJSON(_ value: JSONValue) throws -> SearchHit {
        let object = try WireDecode.object(value, "SearchHit")
        return SearchHit(
            path: try object.requiredString("path"),
            line: try object.requiredUInt64("line"),
            column: try object.optionalUInt64("column"),
            text: try object.requiredString("text")
        )
    }
}
