import Foundation

/// Outcome of testing a remote host from the settings UI.
enum ConnectionTestResult: Equatable {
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
        case .connected: return true
        case .unreachable, .authFailed, .invalid: return false
        }
    }

    /// One-line headline for the host row / result banner.
    var headline: String {
        switch self {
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
        case .connected(let detail), .unreachable(let detail), .authFailed(let detail):
            return detail
        case .invalid(let messages):
            return messages.count > 1 ? messages.joined(separator: "\n") : nil
        }
    }
}

/// Tests reachability against a configured host.
protocol RemoteConnectionTesting {
    func test(host: RemoteHost) async -> ConnectionTestResult
}

/// Live tester: connects over TCP (`RemoteFrameChannelFactory`) and
/// completes the real protocol handshake (`Hello` → `Pong`) through the
/// remote workspace, reporting the daemon version and negotiated
/// capabilities. This is the test behind the Remote Hosts "Test" button.
struct LiveRemoteConnectionTester: RemoteConnectionTesting {
    /// Resolves a host's daemon token (Keychain) for the handshake.
    /// Declared before `channelFactory` so existing trailing-closure
    /// call sites keep binding the channel factory. Defaults to no
    /// token (tokenless daemon setups keep working unchanged).
    var authTokenProvider: (RemoteHost) -> String? = { _ in nil }

    /// Builds the frame channel for one host. Injected in tests with
    /// a scripted fake daemon channel.
    var channelFactory: (RemoteHost) -> RemoteFrameChannel =
        { RemoteFrameChannelFactory.makeChannel(host: $0) }

    func test(host: RemoteHost) async -> ConnectionTestResult {
        let errors = RemoteHostValidation.errors(
            host: host.host, port: host.port, username: host.username, roots: host.roots)
        guard errors.isEmpty else { return .invalid(errors) }
        let channel = channelFactory(host)
        let client = RemoteDaemonClient()
        do {
            try await client.connect(
                channel: channel,
                authToken: authTokenProvider(host))
            let version = await client.daemonVersion ?? "unknown version"
            let capabilities = await client.negotiatedCapabilities
            await client.disconnect()
            return .connected(
                detail: """
                    kestrel-remote \(version) at \(host.host):\(host.effectiveDaemonPort) over TCP. \
                    Enabled: \(Self.capabilitySummary(capabilities)).
                    """)
        } catch let error as RemoteClientError {
            if case .authenticationFailed = error {
                return .authFailed(
                    detail: """
                        The daemon at \(host.host):\(host.effectiveDaemonPort) answered but refused \
                        this session's token. It is running with --require-token: set this host's \
                        daemon token in Remote Hosts to the same shared secret as \
                        KESTREL_REMOTE_TOKEN on the host. \
                        \(error.localizedDescription)
                        """)
            }
            return .unreachable(detail: Self.unreachableDetail(host: host, error: error))
        } catch {
            return .unreachable(detail: Self.unreachableDetail(host: host, error: error))
        }
    }

    /// Tailnet TCP exposure guidance for a silent endpoint. The
    /// address named is the exact one just dialed; never suggests a
    /// different transport.
    static func unreachableDetail(host: RemoteHost, error: Error) -> String {
        """
        Nothing answered at \(host.host):\(host.effectiveDaemonPort). \
        On the host, expose the daemon bound to its tailnet address \
        (or loopback via a forward you control), for example: \
        socat TCP-LISTEN:\(host.effectiveDaemonPort),bind=<tailnet-ip>,fork,reuseaddr \
        EXEC:"KESTREL_REMOTE_TOKEN=… kestrel-remote --stdio --require-token --root <folder>" \
        — then reach it over the tailnet from this iPad. \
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
