import Foundation

/// Outcome of testing a remote host from the settings UI.
enum ConnectionTestResult: Equatable {
    /// Settings are locally valid; the live SSH test arrives when the
    /// host connects through kestrel-core (russh client, wave R2).
    case validPendingWire(detail: String)
    /// Settings failed local validation; nothing was contacted.
    case invalid([String])

    var isValid: Bool {
        if case .validPendingWire = self { return true }
        return false
    }

    /// One-line headline for the host row / result banner.
    var headline: String {
        switch self {
        case .validPendingWire:
            return "Settings valid — live test coming with core"
        case .invalid(let messages):
            return messages.first ?? "Check the host settings."
        }
    }

    var detail: String? {
        switch self {
        case .validPendingWire(let detail):
            return detail
        case .invalid(let messages):
            return messages.count > 1 ? messages.joined(separator: "\n") : nil
        }
    }
}

/// Tests reachability/SSH against a configured host.
///
/// This is the seam the real implementation plugs into: kestrel-core's
/// russh client (`SshConnection::connect` + daemon `Hello`) via the C
/// ABI once issue #1 links the engine. Keeping it a protocol means the
/// settings UI does not change when the wire arrives, and preview/test
/// doubles need no network.
protocol RemoteConnectionTesting {
    func test(host: RemoteHost, key: SSHKeyMetadata?) async -> ConnectionTestResult
}

/// Placeholder tester used until the core SSH client is linked.
///
/// Performs real local validation of the stored settings (host, port,
/// username, roots, key selection) and explains, honestly, that no
/// network traffic happened yet — it never reports a fake "connected".
/// The detail includes the manual `ssh` command and where to paste the
/// public key, so the host can be made ready for the real test today.
struct PlaceholderRemoteConnectionTester: RemoteConnectionTesting {
    func test(host: RemoteHost, key: SSHKeyMetadata?) async -> ConnectionTestResult {
        var errors = RemoteHostValidation.errors(
            host: host.host, port: host.port, username: host.username, roots: host.roots)
        if host.keyID == nil || key == nil {
            errors.append("Choose an SSH key for this host.")
        }
        guard errors.isEmpty else { return .invalid(errors) }
        let portFlag = host.port == 22 ? "" : "-p \(host.port) "
        let fingerprint = key.map { "SHA256:\($0.fingerprint)" } ?? "unknown"
        let detail = """
        No network traffic yet: the live SSH test runs through \
        kestrel-core once the engine is linked. To prepare this host \
        now, add this iPad's public key (\(fingerprint)) to \
        ~/.ssh/authorized_keys on \(host.displayName), then you will be \
        able to check it with: ssh \(portFlag)\(host.sshTarget)
        """
        return .validPendingWire(detail: detail)
    }
}
