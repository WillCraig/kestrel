// Handshake: capability advertisement and protocol-version negotiation.
// Ported from core/crates/remote-proto/src/v1/error.rs.
import Foundation

/// Machine-readable reason a request failed.
public enum ErrorCode: String, CaseIterable, Hashable, Sendable, CustomStringConvertible,
    WireMessage
{
    case unsupportedProtocol = "unsupported_protocol"
    case forbidden = "forbidden"
    case notFound = "not_found"
    case invalidInput = "invalid_input"
    case cancelled = "cancelled"
    case timeout = "timeout"
    case io = "io"
    case `internal` = "internal"
    case notImplemented = "not_implemented"
    /// Protocol v2.
    case alreadyExists = "already_exists"
    /// Protocol v2.
    case permissionDenied = "permission_denied"

    /// Default when decoding an older peer's `Error` that predates the code
    /// field.
    public static let defaultCode: ErrorCode = .internal

    /// The stable wire spelling of this code.
    public var asString: String { rawValue }
    public var description: String { rawValue }

    public func toWireJSON() -> JSONValue { .string(rawValue) }

    public static func fromWireJSON(_ value: JSONValue) throws -> ErrorCode {
        try WireDecode.stringEnum(value, "ErrorCode", as: ErrorCode.self)
    }
}
