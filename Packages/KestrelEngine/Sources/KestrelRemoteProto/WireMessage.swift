// Wire JSON protocol and serde-compatible typed decode helpers.
// The protocol message enums (Request/Response) use serde's internally tagged
// representation: `{"type":"variant", ...fields}`; unknown fields are ignored
// while unknown enum variants are errors.
import Foundation

/// A type that maps to the protocol's ordered wire JSON.
public protocol WireMessage {
    func toWireJSON() -> JSONValue
    static func fromWireJSON(_ value: JSONValue) throws -> Self
}

/// Serializes a value to compact or pretty JSON matching serde_json output.
public func encodeJSON<T: WireMessage>(_ message: T, pretty: Bool = false) -> String {
    JSONWriter.serialize(message.toWireJSON(), pretty: pretty)
}

/// Parses one JSON document and decodes it as `T`.
public func decodeJSON<T: WireMessage, Bytes: RandomAccessCollection>(
    _ bytes: Bytes
) throws -> T
where Bytes.Element == UInt8, Bytes.Index == Int {
    let value = try parseJSONDocument(bytes, from: bytes.startIndex, to: bytes.endIndex)
    do {
        return try T.fromWireJSON(value)
    } catch let failure as WireDecodeFailure {
        throw DecodeError.json(failure.message)
    }
}

/// Parses one UTF-8 JSON document and decodes it as `T`.
public func decodeJSON<T: WireMessage>(_ string: String) throws -> T {
    try decodeJSON(Array(string.utf8))
}

/// Parses a JSON document from a byte range, surfacing parse failures as
/// `DecodeError.json`.
func parseJSONDocument<Bytes: RandomAccessCollection>(
    _ bytes: Bytes, from start: Int, to end: Int
) throws -> JSONValue
where Bytes.Element == UInt8, Bytes.Index == Int {
    var parser = JSONParser(bytes: bytes, from: start, to: end)
    do {
        return try parser.parseDocument()
    } catch let error as JSONParseError {
        throw DecodeError.json(error.message)
    }
}

// MARK: - Typed decode helpers

enum WireDecode {
    static func string(_ value: JSONValue, _ context: String) throws -> String {
        guard case .string(let string) = value else {
            throw WireDecodeFailure(message: "\(context): expected string")
        }
        return string
    }

    static func bool(_ value: JSONValue, _ context: String) throws -> Bool {
        guard case .bool(let flag) = value else {
            throw WireDecodeFailure(message: "\(context): expected boolean")
        }
        return flag
    }

    static func uint64(_ value: JSONValue, _ context: String) throws -> UInt64 {
        switch value {
        case .uint(let number):
            return number
        case .int(let number) where number >= 0:
            return UInt64(number)
        default:
            throw WireDecodeFailure(message: "\(context): expected unsigned integer")
        }
    }

    static func int64(_ value: JSONValue, _ context: String) throws -> Int64 {
        switch value {
        case .int(let number):
            return number
        case .uint(let number) where number <= UInt64(Int64.max):
            return Int64(number)
        default:
            throw WireDecodeFailure(message: "\(context): expected integer")
        }
    }

    static func uint32(_ value: JSONValue, _ context: String) throws -> UInt32 {
        let number = try uint64(value, context)
        guard number <= UInt64(UInt32.max) else {
            throw WireDecodeFailure(message: "\(context): integer out of range")
        }
        return UInt32(number)
    }

    static func uint16(_ value: JSONValue, _ context: String) throws -> UInt16 {
        let number = try uint64(value, context)
        guard number <= UInt64(UInt16.max) else {
            throw WireDecodeFailure(message: "\(context): integer out of range")
        }
        return UInt16(number)
    }

    static func int32(_ value: JSONValue, _ context: String) throws -> Int32 {
        let number = try int64(value, context)
        guard number >= Int64(Int32.min) && number <= Int64(Int32.max) else {
            throw WireDecodeFailure(message: "\(context): integer out of range")
        }
        return Int32(number)
    }

    static func array(_ value: JSONValue, _ context: String) throws -> [JSONValue] {
        guard case .array(let items) = value else {
            throw WireDecodeFailure(message: "\(context): expected array")
        }
        return items
    }

    static func object(_ value: JSONValue, _ context: String) throws -> WireObject {
        try WireObject(value, context: context)
    }

    static func stringEnum<T: RawRepresentable>(
        _ value: JSONValue, _ context: String, as type: T.Type
    ) throws -> T where T.RawValue == String {
        let raw = try string(value, context)
        guard let decoded = T(rawValue: raw) else {
            throw WireDecodeFailure(message: "\(context): unknown variant `\(raw)`")
        }
        return decoded
    }
}

/// Field accessor over a decoded JSON object. Field lookup errors on duplicate
/// known keys (matching serde's duplicate-field rejection) while unknown keys
/// are ignored; `null` is mapped to `nil` only for optional fields.
struct WireObject {
    private let members: [JSONMember]
    let context: String

    init(_ value: JSONValue, context: String) throws {
        guard case .object(let members) = value else {
            throw WireDecodeFailure(message: "\(context): expected object")
        }
        self.members = members
        self.context = context
    }

    func lookup(_ key: String) throws -> JSONValue? {
        var found: JSONValue?
        for member in members where member.key == key {
            if found != nil {
                throw WireDecodeFailure(message: "\(context): duplicate field `\(key)`")
            }
            found = member.value
        }
        return found
    }

    func required(_ key: String) throws -> JSONValue {
        guard let value = try lookup(key) else {
            throw WireDecodeFailure(message: "\(context): missing field `\(key)`")
        }
        return value
    }

    func requiredString(_ key: String) throws -> String {
        try WireDecode.string(try required(key), "\(context).\(key)")
    }

    func requiredBool(_ key: String) throws -> Bool {
        try WireDecode.bool(try required(key), "\(context).\(key)")
    }

    func requiredUInt64(_ key: String) throws -> UInt64 {
        try WireDecode.uint64(try required(key), "\(context).\(key)")
    }

    func requiredUInt32(_ key: String) throws -> UInt32 {
        try WireDecode.uint32(try required(key), "\(context).\(key)")
    }

    func requiredUInt16(_ key: String) throws -> UInt16 {
        try WireDecode.uint16(try required(key), "\(context).\(key)")
    }

    func requiredInt32(_ key: String) throws -> Int32 {
        try WireDecode.int32(try required(key), "\(context).\(key)")
    }

    func requiredArray<T>(
        _ key: String, _ decode: (JSONValue) throws -> T
    ) throws -> [T] {
        let items = try WireDecode.array(try required(key), "\(context).\(key)")
        return try items.map(decode)
    }

    func requiredObject<T>(_ key: String, _ decode: (JSONValue) throws -> T) throws -> T {
        try decode(try required(key))
    }

    func requiredStringEnum<T: RawRepresentable>(
        _ key: String, as type: T.Type
    ) throws -> T where T.RawValue == String {
        let raw = try requiredString(key)
        guard let value = T(rawValue: raw) else {
            throw WireDecodeFailure(message: "\(context).\(key): unknown variant `\(raw)`")
        }
        return value
    }

    func optionalString(_ key: String) throws -> String? {
        guard let value = try lookup(key) else { return nil }
        if case .null = value { return nil }
        return try WireDecode.string(value, "\(context).\(key)")
    }

    func optionalUInt64(_ key: String) throws -> UInt64? {
        guard let value = try lookup(key) else { return nil }
        if case .null = value { return nil }
        return try WireDecode.uint64(value, "\(context).\(key)")
    }

    func optionalInt64(_ key: String) throws -> Int64? {
        guard let value = try lookup(key) else { return nil }
        if case .null = value { return nil }
        return try WireDecode.int64(value, "\(context).\(key)")
    }

    func optionalObject<T>(_ key: String, _ decode: (JSONValue) throws -> T) throws -> T? {
        guard let value = try lookup(key) else { return nil }
        if case .null = value { return nil }
        return try decode(value)
    }

    func string(_ key: String, missing defaultValue: String) throws -> String {
        guard let value = try lookup(key) else { return defaultValue }
        return try WireDecode.string(value, "\(context).\(key)")
    }

    func bool(_ key: String, missing defaultValue: Bool) throws -> Bool {
        guard let value = try lookup(key) else { return defaultValue }
        return try WireDecode.bool(value, "\(context).\(key)")
    }

    func uint64(_ key: String, missing defaultValue: UInt64) throws -> UInt64 {
        guard let value = try lookup(key) else { return defaultValue }
        return try WireDecode.uint64(value, "\(context).\(key)")
    }

    func object<T>(
        _ key: String, missing defaultValue: T, _ decode: (JSONValue) throws -> T
    ) throws -> T {
        guard let value = try lookup(key) else { return defaultValue }
        return try decode(value)
    }

    func array<T>(
        _ key: String, missing defaultValue: [T], _ decode: (JSONValue) throws -> T
    ) throws -> [T] {
        guard let value = try lookup(key) else { return defaultValue }
        let items = try WireDecode.array(value, "\(context).\(key)")
        return try items.map(decode)
    }
}
