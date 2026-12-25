// Daemon session dispatcher: token gate, protocol/capability gates, stateful
// manager routing (PTY/Exec/LSP/Fs/Search) and stateless fallback, plus
// bounded shutdown. Shared by the kestrel-remote binary and daemon tests.
// Ported from core/crates/remote/src/main.rs.
import Foundation

#if os(macOS)
import Darwin
import KestrelRemoteProto

public final class DaemonServer: @unchecked Sendable {
    public let rootSet: RootSet?
    public let fs: DaemonFs
    public let exec: ExecManager
    public let pty: PtyManager
    public let lsp: LspManager
    public let dap: DapManager
    private let sink: ResponseSink
    private let requiredToken: String?
    private let stateLock = NSLock()
    private var negotiatedCapabilities = Capabilities.empty()
    private var negotiatedProtocol: UInt32 = 0

    /// Creates a daemon session. `roots` nil/empty means unrestricted
    /// process cwds with Fs/Search confined to the working directory.
    public init(
        roots: [String]?, requiredToken: String? = nil, sink: ResponseSink,
        ptyConfig: PtyConfig = .default, lspConfig: LspConfig = .default,
        dapConfig: DapConfig = .default
    ) throws {
        ignoreSIGPIPE()
        let rootSet: RootSet?
        if let roots, !roots.isEmpty {
            rootSet = try RootSet(roots: roots)
        } else {
            rootSet = nil
        }
        self.rootSet = rootSet
        self.sink = sink
        self.requiredToken = requiredToken
        let fsRoots = rootSet?.roots ?? [FileManager.default.currentDirectoryPath]
        self.fs = try DaemonFs(roots: fsRoots)
        self.exec = ExecManager(sink: sink, roots: rootSet)
        self.pty = PtyManager(sink: sink, config: ptyConfig, roots: rootSet)
        self.lsp = LspManager(sink: sink, config: lspConfig, roots: rootSet)
        self.dap = DapManager(sink: sink, config: dapConfig, roots: rootSet)
    }

    /// Handles one decoded request. Returns `false` when the session must
    /// close immediately (a failed token gate on Hello); all other failures
    /// are reported as terminal Error frames and return `true`.
    public func handle(_ req: Request) -> Bool {
        // Auth-token gate (`--require-token`): checked on every Hello before
        // protocol negotiation, capability gate or any dispatch. A missing
        // or wrong token answers Forbidden and closes the session.
        if let expected = requiredToken, case .hello(let helloID, _, _, _, let authToken) = req {
            if !tokenMatches(provided: authToken, expected: expected) {
                sink.send(
                    .error(
                        id: helloID, code: .forbidden,
                        message:
                            "authentication required: missing or incorrect daemon token"))
                return false
            }
        }

        let isHandshakeOrCancel: Bool
        switch req {
        case .hello, .cancel: isHandshakeOrCancel = true
        default: isHandshakeOrCancel = false
        }

        stateLock.lock()
        let protocolMajor = negotiatedProtocol
        let capabilities = negotiatedCapabilities
        stateLock.unlock()

        // Protocol-major gate: v2 mutation frames on a v1-negotiated
        // session are refused before anything sees them.
        if !isHandshakeOrCancel, protocolMajor >= 1 {
            let minimum = req.minimumProtocol
            if minimum > protocolMajor {
                sink.send(
                    .error(
                        id: req.id, code: .unsupportedProtocol,
                        message:
                            "request requires protocol \(minimum); this session negotiated protocol \(protocolMajor) (reconnect with a protocol \(minimum) client or use the protocol \(protocolMajor) operations)"
                    ))
                return true
            }
        }

        // Capability gate for every family; pre-Hello requests are refused
        // because the negotiated set is still empty.
        if let capability = req.requiredCapability, !capability.enabled(in: capabilities) {
            sink.send(
                .error(
                    id: req.id, code: .forbidden,
                    message:
                        "\(capabilityDebugName(capability)) capability was not negotiated in the Hello handshake"
                ))
            return true
        }

        // Abort a running PTY/Exec/LSP target first, then let the Ack flow
        // through the Cancel arm below (fs watches/searches cancel inside
        // DaemonFs itself before it falls through to the Ack).
        if case .cancel(_, let target) = req {
            _ = pty.cancel(target)
            _ = exec.kill(target)
            _ = lsp.cancel(target)
            _ = dap.cancel(target)
        }

        if pty.handle(req) { return true }
        if exec.handle(req) { return true }
        if lsp.handle(req) { return true }
        if dap.handle(req) { return true }
        if fs.handle(req, sink: sink) { return true }

        let replies = handleWithRoots(req, roots: rootSet)
        for response in replies {
            if case .pong(_, let protocolMajor, _, let caps) = response {
                stateLock.lock()
                negotiatedProtocol = protocolMajor
                negotiatedCapabilities = caps
                stateLock.unlock()
            }
            sink.send(response)
        }
        return true
    }

    /// Stops every session and waits (bounded by 5 s) for children to be
    /// killed and their terminal frames to be reported.
    public func shutdown() {
        fs.shutdown(sink: sink)
        pty.shutdown()
        exec.shutdown()
        lsp.shutdown()
        dap.shutdown()
        let deadline = Date(timeIntervalSinceNow: 5.0)
        while Date() < deadline {
            if pty.runningCount == 0 && exec.runningCount == 0 && lsp.runningCount == 0
                && dap.runningCount == 0
            {
                break
            }
            Thread.sleep(forTimeInterval: 0.01)
        }
        // Allow removed sessions to finish flushing their terminal frames.
        Thread.sleep(forTimeInterval: 0.05)
    }
}

private func capabilityDebugName(_ capability: Capability) -> String {
    switch capability {
    case .exec: return "Exec"
    case .pty: return "Pty"
    case .lsp: return "Lsp"
    case .dap: return "Dap"
    case .fsRead: return "FsRead"
    case .fsWrite: return "FsWrite"
    case .fsWatch: return "FsWatch"
    case .search: return "Search"
    case .fsMutate: return "FsMutate"
    }
}

#endif
