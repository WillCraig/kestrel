// Transport selection by remote URL: smart HTTP(S), SSH (ssh:// and
// scp-like), and local paths/file:// URLs. Pure Swift — no process
// spawning. Callers configure credentials and the SSH provider through
// `RemoteOptions`; each concrete transport enforces its own auth and
// fail-closed host-key rules.
import Foundation

public final class RoutingRemoteTransport: GitRemoteTransport, @unchecked Sendable {
    public let httpTransport: GitRemoteTransport
    public let sshTransport: GitRemoteTransport
    public let localTransport: GitRemoteTransport

    public init(
        http: GitRemoteTransport? = nil,
        ssh: GitRemoteTransport? = nil,
        local: GitRemoteTransport? = nil
    ) {
        self.httpTransport = http ?? SmartHTTPRemoteTransport()
        self.sshTransport = ssh ?? SSHRemoteTransport()
        self.localTransport = local ?? LocalRemoteTransport()
    }

    public var isAvailable: Bool {
        httpTransport.isAvailable || sshTransport.isAvailable || localTransport.isAvailable
    }

    private func transport(for url: String) throws -> GitRemoteTransport {
        switch transportForUrl(url) {
        case .https:
            return httpTransport
        case .ssh:
            return sshTransport
        case .local:
            return localTransport
        }
    }

    public func fetch(
        repository: Repository,
        remote: RemoteRef,
        options: RemoteOptions
    ) throws -> FetchOutcome {
        try options.cancel.check()
        let url = try resolveRemoteURL(repository: repository, remote: remote, forPush: false)
        return try transport(for: url).fetch(
            repository: repository, remote: remote, options: options)
    }

    public func pull(
        repository: Repository,
        remote: RemoteRef,
        options: RemoteOptions
    ) throws -> PullOutcome {
        try options.cancel.check()
        let url = try resolveRemoteURL(repository: repository, remote: remote, forPush: false)
        return try transport(for: url).pull(
            repository: repository, remote: remote, options: options)
    }

    public func push(
        repository: Repository,
        remote: RemoteRef,
        refspecs: [String],
        options: RemoteOptions
    ) throws -> PushOutcome {
        try options.cancel.check()
        let url = try resolveRemoteURL(repository: repository, remote: remote, forPush: true)
        return try transport(for: url).push(
            repository: repository, remote: remote, refspecs: refspecs, options: options)
    }
}
