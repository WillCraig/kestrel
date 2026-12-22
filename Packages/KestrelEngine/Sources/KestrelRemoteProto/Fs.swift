// Filesystem payloads shared by the Fs* messages.
// Ported from core/crates/remote-proto/src/v1/fs.rs.
import Foundation

/// What a filesystem entry is.
public enum FsKind: String, CaseIterable, Hashable, Sendable, WireMessage {
    case file
    case directory
    case symlink
    case other

    public func toWireJSON() -> JSONValue { .string(rawValue) }

    public static func fromWireJSON(_ value: JSONValue) throws -> FsKind {
        try WireDecode.stringEnum(value, "FsKind", as: FsKind.self)
    }
}

/// One entry of an `FsList` result.
public struct FsEntry: Equatable, Sendable, WireMessage {
    public var name: String
    public var path: String
    public var kind: FsKind
    public var size: UInt64?
    public var modifiedUnixSecs: Int64?

    public init(
        name: String,
        path: String,
        kind: FsKind,
        size: UInt64? = nil,
        modifiedUnixSecs: Int64? = nil
    ) {
        self.name = name
        self.path = path
        self.kind = kind
        self.size = size
        self.modifiedUnixSecs = modifiedUnixSecs
    }

    public func toWireJSON() -> JSONValue {
        .object([
            JSONMember(key: "name", value: .string(name)),
            JSONMember(key: "path", value: .string(path)),
            JSONMember(key: "kind", value: kind.toWireJSON()),
            JSONMember(key: "size", value: size.map { .uint($0) } ?? .null),
            JSONMember(
                key: "modified_unix_secs",
                value: modifiedUnixSecs.map { .int($0) } ?? .null),
        ])
    }

    public static func fromWireJSON(_ value: JSONValue) throws -> FsEntry {
        let object = try WireDecode.object(value, "FsEntry")
        return FsEntry(
            name: try object.requiredString("name"),
            path: try object.requiredString("path"),
            kind: try object.requiredStringEnum("kind", as: FsKind.self),
            size: try object.optionalUInt64("size"),
            modifiedUnixSecs: try object.optionalInt64("modified_unix_secs")
        )
    }
}

/// Metadata answer to `FsStat`.
public struct FsStat: Equatable, Sendable, WireMessage {
    public var path: String
    public var kind: FsKind
    public var size: UInt64?
    public var modifiedUnixSecs: Int64?
    public var readonly: Bool

    public init(
        path: String,
        kind: FsKind,
        size: UInt64? = nil,
        modifiedUnixSecs: Int64? = nil,
        readonly: Bool = false
    ) {
        self.path = path
        self.kind = kind
        self.size = size
        self.modifiedUnixSecs = modifiedUnixSecs
        self.readonly = readonly
    }

    public func toWireJSON() -> JSONValue {
        .object([
            JSONMember(key: "path", value: .string(path)),
            JSONMember(key: "kind", value: kind.toWireJSON()),
            JSONMember(key: "size", value: size.map { .uint($0) } ?? .null),
            JSONMember(
                key: "modified_unix_secs",
                value: modifiedUnixSecs.map { .int($0) } ?? .null),
            JSONMember(key: "readonly", value: .bool(readonly)),
        ])
    }

    public static func fromWireJSON(_ value: JSONValue) throws -> FsStat {
        let object = try WireDecode.object(value, "FsStat")
        return FsStat(
            path: try object.requiredString("path"),
            kind: try object.requiredStringEnum("kind", as: FsKind.self),
            size: try object.optionalUInt64("size"),
            modifiedUnixSecs: try object.optionalInt64("modified_unix_secs"),
            readonly: try object.bool("readonly", missing: false)
        )
    }
}

/// One change reported by an `FsWatch` subscription.
public enum WatchEvent: Equatable, Sendable, WireMessage {
    case created(path: String)
    case modified(path: String)
    case removed(path: String)
    case renamed(from: String, to: String)

    public func toWireJSON() -> JSONValue {
        switch self {
        case .created(let path):
            return .object([
                JSONMember(key: "type", value: .string("created")),
                JSONMember(key: "path", value: .string(path)),
            ])
        case .modified(let path):
            return .object([
                JSONMember(key: "type", value: .string("modified")),
                JSONMember(key: "path", value: .string(path)),
            ])
        case .removed(let path):
            return .object([
                JSONMember(key: "type", value: .string("removed")),
                JSONMember(key: "path", value: .string(path)),
            ])
        case .renamed(let from, let to):
            return .object([
                JSONMember(key: "type", value: .string("renamed")),
                JSONMember(key: "from", value: .string(from)),
                JSONMember(key: "to", value: .string(to)),
            ])
        }
    }

    public static func fromWireJSON(_ value: JSONValue) throws -> WatchEvent {
        let object = try WireDecode.object(value, "WatchEvent")
        let tag = try object.requiredString("type")
        switch tag {
        case "created":
            return .created(path: try object.requiredString("path"))
        case "modified":
            return .modified(path: try object.requiredString("path"))
        case "removed":
            return .removed(path: try object.requiredString("path"))
        case "renamed":
            return .renamed(
                from: try object.requiredString("from"),
                to: try object.requiredString("to")
            )
        default:
            throw WireDecodeFailure(message: "WatchEvent: unknown variant `\(tag)`")
        }
    }
}
