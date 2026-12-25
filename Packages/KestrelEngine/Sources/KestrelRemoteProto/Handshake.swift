// Handshake: capability advertisement and version negotiation.
// Ported from core/crates/remote-proto/src/v1/handshake.rs.
import Foundation

/// Why version negotiation failed.
public enum NegotiationError: Error, Equatable, Sendable, CustomStringConvertible {
    /// The client's protocol major lies outside the supported range.
    case unsupportedProtocol(clientProtocol: UInt32, minSupported: UInt32, maxSupported: UInt32)

    /// The `ErrorCode` a daemon reports for this failure.
    public var errorCode: ErrorCode {
        switch self {
        case .unsupportedProtocol:
            return .unsupportedProtocol
        }
    }

    public var description: String {
        switch self {
        case .unsupportedProtocol(let clientProtocol, let minSupported, let maxSupported):
            return "unsupported protocol \(clientProtocol): daemon supports \(minSupported)..=\(maxSupported)"
        }
    }
}

/// A single negotiable daemon feature.
public enum Capability: String, CaseIterable, Hashable, Sendable {
    case exec
    case pty
    case lsp
    case fsRead = "fs_read"
    case fsWrite = "fs_write"
    case fsWatch = "fs_watch"
    case search
    /// Protocol v2; additionally requires a negotiated major of at least 2.
    case fsMutate = "fs_mutate"
    /// Debug Adapter Protocol session (#194): spawns a debug adapter
    /// process and pipes its DAP stdio through the daemon.
    case dap

    /// Every capability, in declaration order.
    public static let all: [Capability] = [
        .exec, .pty, .lsp, .fsRead, .fsWrite, .fsWatch, .search, .fsMutate, .dap,
    ]

    /// Whether `caps` enables this capability.
    public func enabled(in caps: Capabilities) -> Bool {
        switch self {
        case .exec: return caps.exec
        case .pty: return caps.pty
        case .lsp: return caps.lsp
        case .fsRead: return caps.fsRead
        case .fsWrite: return caps.fsWrite
        case .fsWatch: return caps.fsWatch
        case .search: return caps.search
        case .fsMutate: return caps.fsMutate
        case .dap: return caps.dap
        }
    }
}

/// Features a peer advertises in the handshake.
///
/// Missing `fs_mutate` decodes as `false` (the protocol-v1 wire shape);
/// unknown fields are ignored.
public struct Capabilities: Equatable, Hashable, Sendable, WireMessage {
    public var exec: Bool
    public var pty: Bool
    public var lsp: Bool
    public var fsRead: Bool
    public var fsWrite: Bool
    public var fsWatch: Bool
    public var search: Bool
    public var fsMutate: Bool
    /// Debug Adapter Protocol sessions (issue #194). Missing decodes as
    /// `false` (additive evolution for daemons predating the capability).
    public var dap: Bool

    public init(
        exec: Bool = false,
        pty: Bool = false,
        lsp: Bool = false,
        fsRead: Bool = false,
        fsWrite: Bool = false,
        fsWatch: Bool = false,
        search: Bool = false,
        fsMutate: Bool = false,
        dap: Bool = false
    ) {
        self.exec = exec
        self.pty = pty
        self.lsp = lsp
        self.fsRead = fsRead
        self.fsWrite = fsWrite
        self.fsWatch = fsWatch
        self.search = search
        self.fsMutate = fsMutate
        self.dap = dap
    }

    /// Every capability enabled.
    public static func all() -> Capabilities {
        Capabilities(
            exec: true, pty: true, lsp: true, fsRead: true,
            fsWrite: true, fsWatch: true, search: true, fsMutate: true,
            dap: true
        )
    }

    /// No capability enabled (the default).
    public static func empty() -> Capabilities {
        Capabilities()
    }

    /// The capability set both peers support: field-wise AND.
    public func intersection(_ other: Capabilities) -> Capabilities {
        Capabilities(
            exec: exec && other.exec,
            pty: pty && other.pty,
            lsp: lsp && other.lsp,
            fsRead: fsRead && other.fsRead,
            fsWrite: fsWrite && other.fsWrite,
            fsWatch: fsWatch && other.fsWatch,
            search: search && other.search,
            fsMutate: fsMutate && other.fsMutate,
            dap: dap && other.dap
        )
    }

    public func toWireJSON() -> JSONValue {
        .object([
            JSONMember(key: "exec", value: .bool(exec)),
            JSONMember(key: "pty", value: .bool(pty)),
            JSONMember(key: "lsp", value: .bool(lsp)),
            JSONMember(key: "fs_read", value: .bool(fsRead)),
            JSONMember(key: "fs_write", value: .bool(fsWrite)),
            JSONMember(key: "fs_watch", value: .bool(fsWatch)),
            JSONMember(key: "search", value: .bool(search)),
            JSONMember(key: "fs_mutate", value: .bool(fsMutate)),
            JSONMember(key: "dap", value: .bool(dap)),
        ])
    }

    public static func fromWireJSON(_ value: JSONValue) throws -> Capabilities {
        let object = try WireDecode.object(value, "Capabilities")
        return Capabilities(
            exec: try object.requiredBool("exec"),
            pty: try object.requiredBool("pty"),
            lsp: try object.requiredBool("lsp"),
            fsRead: try object.requiredBool("fs_read"),
            fsWrite: try object.requiredBool("fs_write"),
            fsWatch: try object.requiredBool("fs_watch"),
            search: try object.requiredBool("search"),
            fsMutate: try object.bool("fs_mutate", missing: false),
            dap: try object.bool("dap", missing: false)
        )
    }
}

/// Negotiates the protocol major for a session.
///
/// Returns `clientProtocol` unchanged when it lies in
/// `minSupportedProtocol...maxSupportedProtocol`, otherwise
/// `NegotiationError.unsupportedProtocol`. There is deliberately no silent
/// downgrade or upgrade.
public func negotiateProtocol(_ clientProtocol: UInt32) -> Result<UInt32, NegotiationError> {
    if clientProtocol >= minSupportedProtocol && clientProtocol <= maxSupportedProtocol {
        return .success(clientProtocol)
    }
    return .failure(
        .unsupportedProtocol(
            clientProtocol: clientProtocol,
            minSupported: minSupportedProtocol,
            maxSupported: maxSupportedProtocol
        )
    )
}

/// Negotiates capabilities for a session: the intersection of both sets.
public func negotiateCapabilities(
    _ client: Capabilities, _ server: Capabilities
) -> Capabilities {
    client.intersection(server)
}
