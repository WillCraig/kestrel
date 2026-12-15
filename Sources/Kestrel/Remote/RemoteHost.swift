import Foundation

/// A configured remote build host (Mac or Linux) running `kestrel-remote`.
///
/// Mirrors the kestrel-core client `ConnectionConfig` (`host`, `port`,
/// `username`, identity) plus the daemon's allowed filesystem roots.
/// Holds no secret material: `keyID` references an identity whose private
/// key lives in the Keychain.
struct RemoteHost: Codable, Identifiable, Hashable {
    let id: UUID
    var name: String
    /// Hostname or IP literal of the Mac/Linux host.
    var host: String
    /// SSH port (default 22, matching kestrel-core `DEFAULT_PORT`).
    var port: Int
    /// Remote username to authenticate as.
    var username: String
    /// Allowed remote workspace roots, e.g. `~/projects`.
    var roots: [String]
    /// TCP port of a directly reachable `kestrel-remote` daemon
    /// endpoint on this host. Nil means the default
    /// (``RemoteDaemonClient/defaultPort``). Only load-bearing for
    /// hosts configured WITHOUT an SSH key (plaintext TCP, wave
    /// 2B): SSH-carried sessions dial `port` instead and ignore it.
    var daemonPort: Int?
    /// Identity used for public-key authentication, if chosen.
    var keyID: UUID?
    var createdAt: Date

    init(
        id: UUID = UUID(),
        name: String,
        host: String,
        port: Int = 22,
        username: String,
        roots: [String] = [],
        daemonPort: Int? = nil,
        keyID: UUID? = nil,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.host = host
        self.port = port
        self.username = username
        self.roots = roots
        self.daemonPort = daemonPort
        self.keyID = keyID
        self.createdAt = createdAt
    }

    /// Display name, falling back to `user@host` when unnamed.
    var displayName: String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? sshTarget : trimmed
    }

    /// Daemon endpoint port, falling back to the client default.
    var effectiveDaemonPort: Int { daemonPort ?? RemoteDaemonClient.defaultPort }

    /// `user@host`, or `user@host:port` for a non-default port.
    var sshTarget: String {
        let user = username.trimmingCharacters(in: .whitespacesAndNewlines)
        let base = user.isEmpty ? host : "\(user)@\(host)"
        return port == 22 ? base : "\(base):\(port)"
    }
}

/// Local validation for host settings (the Swift-side mirror of what the
/// core client requires). Returns human-readable errors for display.
enum RemoteHostValidation {
    static let defaultPort = 22

    /// Validates host fields. `name` is optional and never errors.
    static func errors(host: String, port: Int, username: String, roots: [String]) -> [String] {
        var errors: [String] = []
        let cleanHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleanHost.isEmpty {
            errors.append("Enter the host name or IP address (for example `macbook.local`).")
        } else if cleanHost.contains(where: { $0.isWhitespace || $0 == "@" || $0 == "/" }) {
            errors.append("Host should be a plain hostname or IP address, without spaces, `@`, or `/`.")
        }
        let cleanUser = username.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleanUser.isEmpty {
            errors.append("Enter the username on the remote Mac or Linux host.")
        } else if cleanUser.contains(where: { $0.isWhitespace || $0 == "@" || $0 == ":" }) {
            errors.append("Username should not contain spaces, `@`, or `:` (use just the account name).")
        }
        if !(1 ... 65_535).contains(port) {
            errors.append("Port must be between 1 and 65535.")
        }
        for root in roots where !isAbsoluteRoot(root) {
            errors.append("Workspace root `\(root)` must be an absolute path starting with `/` or `~/`.")
        }
        return errors
    }

    /// Convenience validation over a built ``RemoteHost``.
    ///
    /// Wave 2B transport derivation (design §4.1): `keyID != nil`
    /// connects over SSH; `keyID == nil` is the explicit plaintext
    /// TCP configuration (daemon endpoint + token floor). A key is
    /// therefore no longer required to save a host — leaving it
    /// unset is the visible, deliberate legacy-TCP choice, and the
    /// settings UI labels it as such. (Wave 2A required a key while
    /// SSH was not yet wired.)
    static func errors(for host: RemoteHost) -> [String] {
        errors(host: host.host, port: host.port, username: host.username, roots: host.roots)
    }

    static func isAbsoluteRoot(_ root: String) -> Bool {
        root.hasPrefix("/") || root == "~" || root.hasPrefix("~/")
    }

    /// Parses a roots text field: comma- or newline-separated entries,
    /// trimmed, empties dropped, duplicates removed (order preserved).
    static func parseRoots(_ text: String) -> [String] {
        let parts = text
            .components(separatedBy: CharacterSet(charactersIn: ",\n;"))
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        var seen = Set<String>()
        return parts.filter { seen.insert($0).inserted }
    }

    /// Inverse of ``parseRoots(_:)`` for pre-filling the edit form.
    static func rootsText(_ roots: [String]) -> String {
        roots.joined(separator: "\n")
    }
}
