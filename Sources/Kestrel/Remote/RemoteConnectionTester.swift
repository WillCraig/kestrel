import Foundation

/// Outcome of testing a remote host from the settings UI.
enum ConnectionTestResult: Equatable {
    /// Settings are locally valid; the live test arrives when the host
    /// connects through kestrel-core (russh client).
    case validPendingWire(detail: String)
    /// Live handshake succeeded against the host's daemon endpoint.
    case connected(detail: String)
    /// The daemon endpoint could not be reached or refused the session.
    case unreachable(detail: String)
    /// Settings failed local validation; nothing was contacted.
    case invalid([String])

    var isValid: Bool {
        switch self {
        case .validPendingWire, .connected: return true
        case .unreachable, .invalid: return false
        }
    }

    /// One-line headline for the host row / result banner.
    var headline: String {
        switch self {
        case .validPendingWire:
            return "Settings valid — live test coming with core"
        case .connected:
            return "Connected to kestrel-remote"
        case .unreachable:
            return "Couldn't reach the daemon"
        case .invalid(let messages):
            return messages.first ?? "Check the host settings."
        }
    }

    var detail: String? {
        switch self {
        case .validPendingWire(let detail), .connected(let detail), .unreachable(let detail):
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

/// Live tester: dials the host's daemon endpoint over TCP and completes
/// the real protocol handshake (`Hello` → `Pong`) through the core
/// remote workspace, reporting the daemon version and negotiated
/// capabilities. This is the test behind the Remote Hosts "Test"
/// button; an SSH-carried channel drops in behind the same
/// `RemoteFrameChannel` seam without changing the handshake.
struct LiveRemoteConnectionTester: RemoteConnectionTesting {
    /// Builds the frame channel for one host. Injected in tests with
    /// a scripted fake daemon channel.
    var channelFactory: (RemoteHost) -> RemoteFrameChannel =
        { TCPRemoteFrameChannel(host: $0.host, port: $0.effectiveDaemonPort) }

    func test(host: RemoteHost, key: SSHKeyMetadata?) async -> ConnectionTestResult {
        // Field validation only: the live wire test needs no key (a
        // forwarded daemon channel is already authenticated by whoever
        // forwarded it), so `key` is intentionally unused here.
        _ = key
        let errors = RemoteHostValidation.errors(
            host: host.host, port: host.port, username: host.username, roots: host.roots)
        guard errors.isEmpty else { return .invalid(errors) }
        let client = RemoteDaemonClient()
        do {
            try await client.connect(channel: channelFactory(host))
            let version = await client.daemonVersion ?? "unknown version"
            let capabilities = await client.negotiatedCapabilities
            await client.disconnect()
            return .connected(detail: """
                kestrel-remote \(version) at \(host.host):\(host.effectiveDaemonPort). \
                Enabled: \(Self.capabilitySummary(capabilities)).
                """)
        } catch {
            return .unreachable(detail: """
                Nothing answered at \(host.host):\(host.effectiveDaemonPort). \
                On the host, expose the daemon (for example: \
                socat TCP-LISTEN:\(host.effectiveDaemonPort),fork EXEC:"kestrel-remote --stdio --root <folder>"), \
                or forward its stdio through SSH. \
                \(error.localizedDescription)
                """)
        }
    }

    static func capabilitySummary(_ capabilities: RemoteCapabilities?) -> String {
        guard let capabilities else { return "none negotiated" }
        let enabled = RemoteCapability.allCases
            .filter { capabilities.isEnabled($0) }
            .map(\.displayName)
        return enabled.isEmpty ? "none" : enabled.joined(separator: ", ")
    }
}
