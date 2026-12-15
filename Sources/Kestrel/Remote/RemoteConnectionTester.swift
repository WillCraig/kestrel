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
    /// The daemon answered but refused the session's token
    /// (`--require-token`): the endpoint is reachable, the shared
    /// secret is wrong or missing. Distinct from `unreachable` so
    /// the fix (Remote Hosts token vs host-side exposure) is clear.
    case authFailed(detail: String)
    /// Settings failed local validation; nothing was contacted.
    case invalid([String])

    var isValid: Bool {
        switch self {
        case .validPendingWire, .connected: return true
        case .unreachable, .authFailed, .invalid: return false
        }
    }

    /// One-line headline for the host row / result banner.
    var headline: String {
        switch self {
        case .validPendingWire:
            return "Settings valid — no network test run"
        case .connected:
            return "Connected to kestrel-remote"
        case .authFailed:
            return "Authentication failed — check the daemon token"
        case .unreachable:
            return "Couldn't reach the daemon"
        case .invalid(let messages):
            return messages.first ?? "Check the host settings."
        }
    }

    var detail: String? {
        switch self {
        case .validPendingWire(let detail), .connected(let detail),
             .unreachable(let detail), .authFailed(let detail):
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
        No network traffic yet: this placeholder checks the settings \
        locally only. The live Test button dials the daemon endpoint \
        over TCP and completes the handshake (an SSH-carried test \
        arrives with the SSH channel). To prepare this host now, add \
        this iPad's public key (\(fingerprint)) to \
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
    /// Resolves a host's daemon token (Keychain) for the handshake.
    /// Declared before `channelFactory` so existing trailing-closure
    /// call sites keep binding the channel factory. Defaults to no
    /// token (tokenless daemon setups keep working unchanged).
    var authTokenProvider: (RemoteHost) -> String? = { _ in nil }

    /// Builds the frame channel for one host. Injected in tests with
    /// a scripted fake daemon channel.
    var channelFactory: (RemoteHost) -> RemoteFrameChannel =
        { TCPRemoteFrameChannel(host: $0.host, port: $0.effectiveDaemonPort) }

    func test(host: RemoteHost, key: SSHKeyMetadata?) async -> ConnectionTestResult {
        // Field validation only: the live wire test dials the daemon
        // endpoint over TCP today, so the SSH key is not used on this
        // carrier yet — say so in the UI rather than implying it
        // authenticated anything. The daemon token, when configured,
        // IS sent in the Hello and checked by a `--require-token`
        // daemon before any capability is granted.
        _ = key
        let errors = RemoteHostValidation.errors(
            host: host.host, port: host.port, username: host.username, roots: host.roots)
        guard errors.isEmpty else { return .invalid(errors) }
        let client = RemoteDaemonClient()
        do {
            try await client.connect(
                channel: channelFactory(host),
                authToken: authTokenProvider(host))
            let version = await client.daemonVersion ?? "unknown version"
            let capabilities = await client.negotiatedCapabilities
            await client.disconnect()
            return .connected(detail: """
                kestrel-remote \(version) at \(host.host):\(host.effectiveDaemonPort). \
                Enabled: \(Self.capabilitySummary(capabilities)).
                """)
        } catch let error as RemoteClientError {
            if case .authenticationFailed = error {
                return .authFailed(detail: """
                    The daemon at \(host.host):\(host.effectiveDaemonPort) \
                    answered but refused this session's token. It is \
                    running with --require-token: set this host's daemon \
                    token in Remote Hosts to the same shared secret as \
                    KESTREL_REMOTE_TOKEN on the host. \
                    \(error.localizedDescription)
                    """)
            }
            return .unreachable(detail: Self.unreachableDetail(host: host, error: error))
        } catch {
            return .unreachable(detail: Self.unreachableDetail(host: host, error: error))
        }
    }

    /// Loopback-by-default exposure guidance for a silent endpoint.
    /// The address named is the exact one just dialed.
    static func unreachableDetail(host: RemoteHost, error: Error) -> String {
        """
        Nothing answered at \(host.host):\(host.effectiveDaemonPort). \
        On the host, expose the daemon bound to loopback only, for \
        example: socat TCP-LISTEN:\(host.effectiveDaemonPort),bind=127.0.0.1,fork,reuseaddr \
        EXEC:"KESTREL_REMOTE_TOKEN=… kestrel-remote --stdio --require-token --root <folder>" \
        — then reach that loopback port with an SSH forward run by \
        another Mac you control (ssh -L \(host.effectiveDaemonPort):127.0.0.1:\(host.effectiveDaemonPort) \(host.sshTarget)); \
        this iPad cannot run ssh or forward to itself. Binding a LAN \
        address directly is an explicit opt-in: do it only with \
        --require-token, on a private network. \
        \(error.localizedDescription)
        """
    }

    static func capabilitySummary(_ capabilities: RemoteCapabilities?) -> String {
        guard let capabilities else { return "none negotiated" }
        let enabled = RemoteCapability.allCases
            .filter { capabilities.isEnabled($0) }
            .map(\.displayName)
        return enabled.isEmpty ? "none" : enabled.joined(separator: ", ")
    }
}
