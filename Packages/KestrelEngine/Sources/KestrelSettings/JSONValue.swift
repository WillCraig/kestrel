// A lightweight JSON value model used for the settings JSON Schema and
// for the `toJSONValue` conversions of parsed JSONC values. Mirrors the
// subset of `serde_json::Value` behavior the settings crate depends on.

public enum JSONValue: Equatable, Sendable {
    case null
    case bool(Bool)
    case int(Int64)
    case uint(UInt64)
    case double(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    public var isNull: Bool {
        if case .null = self { return true }
        return false
    }

    public var isNumber: Bool {
        switch self {
        case .int, .uint, .double: return true
        default: return false
        }
    }

    /// Mirrors `serde_json::Value::as_f64`.
    public var asDouble: Double? {
        switch self {
        case .int(let v): return Double(v)
        case .uint(let v): return Double(v)
        case .double(let v): return v
        default: return nil
        }
    }

    public var asInt64: Int64? {
        switch self {
        case .int(let v): return v
        case .uint(let v): return v <= UInt64(Int64.max) ? Int64(v) : nil
        default: return nil
        }
    }

    public var asUInt64: UInt64? {
        switch self {
        case .uint(let v): return v
        case .int(let v): return v >= 0 ? UInt64(v) : nil
        default: return nil
        }
    }

    public var asString: String? {
        if case .string(let s) = self { return s }
        return nil
    }

    public var asBool: Bool? {
        if case .bool(let b) = self { return b }
        return nil
    }

    public var asArray: [JSONValue]? {
        if case .array(let a) = self { return a }
        return nil
    }

    public var asObject: [String: JSONValue]? {
        if case .object(let o) = self { return o }
        return nil
    }

    /// Object member access; missing keys read as `null`, like
    /// `serde_json::Value` indexing.
    public subscript(key: String) -> JSONValue {
        if case .object(let members) = self, let value = members[key] {
            return value
        }
        return .null
    }

    /// Array element access; out-of-range indices read as `null`.
    public subscript(index: Int) -> JSONValue {
        if case .array(let items) = self, items.indices.contains(index) {
            return items[index]
        }
        return .null
    }

    /// Serializes the value as compact JSON text (object keys sorted by
    /// UTF-8 bytes, matching `serde_json` without `preserve_order`).
    public func jsonString() -> String {
        switch self {
        case .null:
            return "null"
        case .bool(let b):
            return b ? "true" : "false"
        case .int(let v):
            return String(v)
        case .uint(let v):
            return String(v)
        case .double(let v):
            guard v.isFinite else { return "null" }
            return String(v)
        case .string(let s):
            return JSONValue.escapeString(s)
        case .array(let items):
            return "[" + items.map { $0.jsonString() }.joined(separator: ",") + "]"
        case .object(let members):
            let keys = members.keys.sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }
            let body = keys.map { key -> String in
                "\(JSONValue.escapeString(key)):\(members[key]!.jsonString())"
            }.joined(separator: ",")
            return "{" + body + "}"
        }
    }

    private static func escapeString(_ string: String) -> String {
        var out = "\""
        for scalar in string.unicodeScalars {
            switch scalar.value {
            case 0x22: out += "\\\""
            case 0x5C: out += "\\\\"
            case 0x08: out += "\\b"
            case 0x0C: out += "\\f"
            case 0x0A: out += "\\n"
            case 0x0D: out += "\\r"
            case 0x09: out += "\\t"
            case 0x00...0x1F:
                let hex = String(scalar.value, radix: 16, uppercase: false)
                out += "\\u" + String(repeating: "0", count: 4 - hex.count) + hex
            default:
                out.unicodeScalars.append(scalar)
            }
        }
        out += "\""
        return out
    }
}
