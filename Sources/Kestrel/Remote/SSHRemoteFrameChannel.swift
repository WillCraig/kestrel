import Foundation
import KestrelRemote
import KestrelSSH

/// Typed terminal-failure classification of an SSH carrier
/// (mirrors core `KestrelRemoteSshFailureKind`; discriminants are the
/// frozen C ABI values). Read from the carrier at close time so the
/// UI never has to string-parse core error text.
enum RemoteSshFailureKind: UInt32 {
    case noFailure = 0
    case authFailed = 1
    case hostKeyChanged = 2
    case hostKeyRejected = 3
    case hostKeyPromptTimeout = 4
    case timeout = 5
    case unreachable = 6
    case daemonExited = 7
    case other = 8

    init(coreRawValue: UInt32) {
        self = RemoteSshFailureKind(rawValue: coreRawValue) ?? .other
    }
}

/// What one `send` into the carrier's bounded queue came back as.
enum RemoteSshSendOutcome {
    case sent
    /// Queue full (core `WouldBlock`): the shim must buffer the
    /// frame and retry later — never drop it.
    case wouldBlock
    /// Carrier closed/closing: the shim reports the SSH failure.
    case closed
}

/// An unknown-host-key question from the carrier, mid-handshake.
/// `fingerprint` is bare base64 (no `SHA256:` prefix/padding — the
/// prompt view adds the prefix for display).
struct RemoteSshHostKeyRequest {
    var requestID: UInt64
    var host: String
    var port: UInt16
    var fingerprint: String
    var keyType: String
}

/// Callbacks the shim installs into a carrier at creation. All four
/// fire on carrier-owned threads (the core runtime thread for the
/// live carrier): implementations must hop, never block, and never
/// call back into the carrier's `close` synchronously.
struct RemoteSshCarrierHandlers {
    var data: (Data) -> Void
    var ready: () -> Void
    /// Terminal close, exactly once. `message` is the core reason
    /// (empty for a clean local close).
    var close: (RemoteSshFailureKind, String) -> Void
    var hostKey: (RemoteSshHostKeyRequest) -> Void
}

/// The byte-carrier seam below `RemoteFrameChannel`: one SSH
/// session channel to the daemon. The live implementation wraps
/// the core `kestrel_remote_ssh_*` C ABI; tests inject a fake
/// through `SSHRemoteFrameChannel`'s factory so the shim's
/// buffering/prompt state machine is exercised without a network
/// (design §6).
protocol RemoteSshCarrier: AnyObject {
    /// Queues whole-frame bytes (copied by the carrier).
    func send(_ data: Data) -> RemoteSshSendOutcome
    /// Answers a pending host-key prompt. Safe from any thread.
    func decide(requestID: UInt64, trusted: Bool)
    var failureKind: RemoteSshFailureKind { get }
    var lastError: String { get }
    /// Retires the carrier. Callable from any thread except a
    /// carrier callback; exactly-once is the carrier's own guard.
    func close()
}

typealias RemoteSshCarrierFactory = (RemoteSshCarrierHandlers) -> RemoteSshCarrier?

/// Dependencies for deriving a frame channel for a host: the pin
/// store, the prompt coordinator of the presenting surface, and
/// the Keychain PEM loader. Production wiring passes one context
/// per surface (picker / Remote Hosts / editor window) because the
/// trust prompt's sheet must attach to a live view hierarchy.
struct RemoteFrameChannelContext {
    var knownHosts: RemoteKnownHostsStore
    var promptCoordinator: RemoteHostKeyPromptCoordinator
    var pemProvider: (RemoteHost) -> String?
}

/// Transport derivation (design §4.1/§4.3): chosen *before*
//  connecting from settings, never renegotiated on failure. A host
/// with an SSH key configured always travels over SSH — an SSH
/// failure is a visible SSH error, never a silent fallback to
/// plaintext TCP. Plaintext TCP remains only for hosts explicitly
/// configured without a key (the daemon-port field and the picker
/// override apply there, and only there); the wave-2A token floor
/// rides in the Hello on both transports.
enum RemoteFrameChannelFactory {
    static func usesSSH(_ host: RemoteHost) -> Bool {
        host.keyID != nil
    }

    static func makeChannel(
        host: RemoteHost,
        daemonPortOverride: Int? = nil,
        context: RemoteFrameChannelContext?
    ) -> RemoteFrameChannel {
        if usesSSH(host) {
            guard let context else {
                // A keyed host with no SSH wiring in this surface:
                // fail visibly over SSH's name, never dial TCP.
                return FailedRemoteFrameChannel(message:
                    "SSH is configured for \(host.displayName) (an identity key is set), but this surface cannot start an SSH connection. No plaintext connection was attempted.")
            }
            return SSHRemoteFrameChannel(
                host: host,
                identityPEM: context.pemProvider(host),
                knownHosts: context.knownHosts,
                promptCoordinator: context.promptCoordinator)
        }
        return TCPRemoteFrameChannel(
            host: host.host,
            port: daemonPortOverride ?? host.effectiveDaemonPort)
    }
}

/// A channel that only ever reports `message` as its close reason.
/// Used where transport selection itself fails before any dialing
/// (keyed host, missing SSH context): the failure must read as the
/// SSH error it is. Consumers install handlers synchronously after
/// creation and send their Hello immediately, so reporting on the
/// first send (plus a short timer backstop) cannot be missed.
final class FailedRemoteFrameChannel: RemoteFrameChannel {
    var onData: ((Data) -> Void)?
    var onClose: ((String?) -> Void)? {
        get {
            closeLock.lock()
            defer { closeLock.unlock() }
            return closeHandler
        }
        set {
            closeLock.lock()
            closeHandler = newValue
            closeLock.unlock()
            queue.async { [weak self] in
                self?.deliverPendingCloseIfNeeded()
            }
        }
    }

    private let message: String
    private let queue: DispatchQueue
    /// Guards `closeHandler` and the pending-close state: `onClose` is
    /// installed from the caller's thread while the channel queue may
    /// report the failure concurrently.
    private let closeLock = NSLock()
    private var closeHandler: ((String?) -> Void)?
    private var hasClosed = false
    private var didDeliverClose = false

    init(message: String, queue: DispatchQueue? = nil) {
        self.message = message
        self.queue = queue ?? DispatchQueue(label: "com.willcraig.kestrel.failedRemoteFrameChannel")
        self.queue.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            self?.reportClose()
        }
    }

    func sendFrame(_ frame: Data) {
        queue.async { [weak self] in
            self?.reportClose()
        }
    }

    func close() {}

    private func reportClose() {
        closeLock.lock()
        guard !hasClosed else {
            closeLock.unlock()
            return
        }
        hasClosed = true
        closeLock.unlock()
        deliverPendingCloseIfNeeded()
    }

    /// A consumer installs `onClose` immediately after the channel is
    /// constructed; the failure may already have been determined on
    /// the channel queue by then. Keep the reason until a handler is
    /// present so an early close is never silently dropped.
    private func deliverPendingCloseIfNeeded() {
        closeLock.lock()
        guard hasClosed, !didDeliverClose, let handler = closeHandler else {
            closeLock.unlock()
            return
        }
        didDeliverClose = true
        closeLock.unlock()
        // Call out of the lock: a handler may re-enter the channel.
        handler(message)
    }
}

/// Live `RemoteFrameChannel` over SSH (wave 2B): framed bytes ride
/// one russh session channel exec'ing `kestrel-remote --stdio` on
/// the host, via the core `kestrel_remote_ssh_*` carrier. Mirrors
/// `TCPRemoteFrameChannel`'s contract exactly (pre-ready buffering,
/// single confinement queue, exactly one `onClose`), plus:
///
/// - host-key pinning: a recorded pin is passed to the carrier and
///   verified in core (changed keys hard-fail untouched — see the
///   mapped message); unknown hosts prompt through the coordinator
///   with the core's 120 s fail-closed timeout behind them;
/// - `WouldBlock` backpressure from the bounded carrier queue is
///   buffered here and flushed in order, never dropped;
/// - `host.port`/`host.username` and the Keychain identity are
///   load-bearing (this channel owns no daemon-port logic).
final class SSHRemoteFrameChannel: RemoteFrameChannel {
    var onData: ((Data) -> Void)? {
        get {
            handlerLock.lock()
            defer { handlerLock.unlock() }
            return dataHandler
        }
        set {
            handlerLock.lock()
            dataHandler = newValue
            handlerLock.unlock()
        }
    }
    var onClose: ((String?) -> Void)? {
        get {
            handlerLock.lock()
            defer { handlerLock.unlock() }
            return closeHandler
        }
        set {
            handlerLock.lock()
            closeHandler = newValue
            handlerLock.unlock()
            queue.async { [weak self] in
                self?.deliverPendingCloseIfNeeded()
            }
        }
    }

    /// Typed classification of the terminal failure, for surfaces
    /// that branch on it (the connection tester distinguishes a
    /// changed host key from generic unreachability).
    private(set) var failureKind: RemoteSshFailureKind = .noFailure

    private let host: RemoteHost
    private let knownHosts: RemoteKnownHostsStore
    private let promptCoordinator: RemoteHostKeyPromptCoordinator
    private let promptChannelID = UUID()
    private let queue: DispatchQueue

    private var carrier: RemoteSshCarrier?
    private var isReady = false
    private var isClosed = false
    /// Guards the callback handlers and pending-close state: handlers
    /// are installed from the caller's thread while the channel queue
    /// can be closing concurrently (the init-time / early-close race).
    private let handlerLock = NSLock()
    private var dataHandler: ((Data) -> Void)?
    private var closeHandler: ((String?) -> Void)?
    private var hasClosed = false
    private var didDeliverClose = false
    private var storedCloseReason: String?
    private var pendingFrames: [Data] = []

    /// - Parameter carrierFactory: injected in tests with a fake
    ///   carrier; nil builds the live core-backed carrier. When the
    ///   factory is nil and `identityPEM` is missing/empty (or the
    ///   live open refuses the key), the channel reports an SSH
    ///   failure through `onClose` — it never falls back to TCP.
    init(
        host: RemoteHost,
        identityPEM: String?,
        knownHosts: RemoteKnownHostsStore,
        promptCoordinator: RemoteHostKeyPromptCoordinator,
        carrierFactory: RemoteSshCarrierFactory? = nil,
        queue: DispatchQueue? = nil
    ) {
        self.host = host
        self.knownHosts = knownHosts
        self.promptCoordinator = promptCoordinator
        self.queue = queue ?? DispatchQueue(label: "com.willcraig.kestrel.sshRemoteFrameChannel")

        let handlers = RemoteSshCarrierHandlers(
            data: { [weak self] data in
                guard let self else { return }
                self.queue.async { [weak self] in
                    guard let self, !self.isClosed else { return }
                    self.onData?(data)
                }
            },
            ready: { [weak self] in
                guard let self else { return }
                self.queue.async { [weak self] in
                    guard let self, !self.isClosed, !self.isReady else { return }
                    self.isReady = true
                    self.flushPendingFrames()
                }
            },
            close: { [weak self] kind, message in
                guard let self else { return }
                self.queue.async { [weak self] in
                    self?.handleCarrierClose(kind: kind, message: message)
                }
            },
            hostKey: { [weak self] request in
                guard let self else { return }
                Task { @MainActor [weak self] in
                    self?.handleHostKeyPrompt(request)
                }
            })

        let factory = carrierFactory ?? Self.liveFactory(
            host: host,
            identityPEM: identityPEM,
            pinnedFingerprint: knownHosts.pin(host: host.host, port: host.port)?.fingerprint)
        if let carrier = factory(handlers) {
            self.carrier = carrier
        } else {
            // Live open refused the arguments (e.g. unparseable
            // identity): surface as an SSH failure, asynchronously
            // so consumers can install their handlers first.
            self.queue.async { [weak self] in
                guard let self else { return }
                self.failureKind = .other
                self.reportClose(Self.missingKeyMessage(host: host))
            }
        }
    }

    deinit {
        // Direct (not via `close()`'s queue hop, whose weak self
        // would already be gone): cancel any prompt sheet for this
        // channel and retire the carrier (itself exactly-once; the
        // live carrier's deinit is the final backstop).
        let coordinator = promptCoordinator
        let channelID = promptChannelID
        Task { @MainActor in
            coordinator.cancelPrompts(for: channelID)
        }
        carrier?.close()
    }

    // MARK: - RemoteFrameChannel (queue-confined)

    func sendFrame(_ frame: Data) {
        queue.async { [weak self] in
            guard let self, !self.isClosed else { return }
            if self.isReady && self.pendingFrames.isEmpty {
                self.sendDirect(frame)
            } else {
                self.pendingFrames.append(frame)
                self.flushPendingFrames()
            }
        }
    }

    func close() {
        queue.async { [weak self] in
            guard let self, !self.isClosed else { return }
            self.isClosed = true
            self.pendingFrames.removeAll(keepingCapacity: false)
            let coordinator = self.promptCoordinator
            let channelID = self.promptChannelID
            Task { @MainActor in
                coordinator.cancelPrompts(for: channelID)
            }
            self.carrier?.close()
        }
    }

    /// Sends one frame now, buffering on backpressure and reporting
    /// closure on carrier failure. Queue-confined.
    private func sendDirect(_ frame: Data) {
        guard let carrier else {
            reportClose(Self.missingKeyMessage(host: host))
            return
        }
        switch carrier.send(frame) {
        case .sent:
            break
        case .wouldBlock:
            pendingFrames.append(frame)
        case .closed:
            failureKind = carrier.failureKind
            reportClose(Self.failureMessage(
                kind: carrier.failureKind,
                coreReason: carrier.lastError,
                host: host))
        }
    }

    /// Flushes buffered frames in order until the carrier would
    /// block or the buffer drains. Queue-confined; only acts once
    /// ready (pre-ready sends stay buffered, like TCP).
    private func flushPendingFrames() {
        guard isReady, let carrier else { return }
        while let frame = pendingFrames.first {
            switch carrier.send(frame) {
            case .sent:
                pendingFrames.removeFirst()
            case .wouldBlock:
                return
            case .closed:
                pendingFrames.removeAll(keepingCapacity: false)
                failureKind = carrier.failureKind
                reportClose(Self.failureMessage(
                    kind: carrier.failureKind,
                    coreReason: carrier.lastError,
                    host: host))
                return
            }
        }
    }

    /// Terminal carrier close. A locally initiated `close()` is
    /// suppressed (mirroring TCP's cancelled-state handling);
    /// anything else surfaces the mapped SSH failure message.
    /// Queue-confined.
    private func handleCarrierClose(kind: RemoteSshFailureKind, message: String) {
        if failureKind == .noFailure {
            failureKind = kind
        }
        let coordinator = promptCoordinator
        let channelID = promptChannelID
        Task { @MainActor in
            coordinator.cancelPrompts(for: channelID)
        }
        guard !isClosed else { return }
        let reason = message.isEmpty ? carrier?.lastError ?? "" : message
        reportClose(Self.failureMessage(kind: failureKind, coreReason: reason, host: host))
    }

    /// Records the terminal close once and delivers it when a handler
    /// exists. A consumer installs `onClose` right after construction
    /// (the factory returns the channel before the caller can assign
    /// handlers), so an init-time or early carrier failure can land
    /// while `onClose` is still nil — never drop that close.
    private func reportClose(_ reason: String?) {
        handlerLock.lock()
        guard !hasClosed else {
            handlerLock.unlock()
            return
        }
        hasClosed = true
        storedCloseReason = reason
        handlerLock.unlock()
        deliverPendingCloseIfNeeded()
    }

    /// Delivers the stored close once a handler is present. Guarded
    /// by `handlerLock`, so it is safe from the channel queue and the
    /// caller's handler-install thread; the handler runs out of lock.
    private func deliverPendingCloseIfNeeded() {
        handlerLock.lock()
        guard hasClosed, !didDeliverClose, let handler = closeHandler else {
            handlerLock.unlock()
            return
        }
        didDeliverClose = true
        let reason = storedCloseReason
        handlerLock.unlock()
        handler(reason)
    }

    // MARK: - Host-key prompting (main actor)

    /// Answers one unknown-host prompt. Runs on the main actor:
    /// first re-checks the pin store (a racing connect may have
    /// pinned this very key since this carrier's handshake began —
    /// design §2.5.4), then presents/coalesces through the
    /// coordinator. The pin is recorded only on trust.
    @MainActor
    private func handleHostKeyPrompt(_ request: RemoteSshHostKeyRequest) {
        guard !isClosed, let carrier else { return }
        let port = Int(request.port)
        if let pin = knownHosts.pin(host: request.host, port: port) {
            let matches = RemoteKnownHostsStore.normalizedFingerprint(pin.fingerprint)
                == RemoteKnownHostsStore.normalizedFingerprint(request.fingerprint)
            carrier.decide(requestID: request.requestID, trusted: matches)
            return
        }
        promptCoordinator.present(
            host: request.host,
            port: port,
            fingerprint: request.fingerprint,
            keyType: request.keyType,
            channelID: promptChannelID
        ) { [weak self] trusted in
            guard let self else { return }
            // Decide first, then persist: the pin must never exist
            // for a key the carrier did not accept.
            carrier.decide(requestID: request.requestID, trusted: trusted)
            if trusted {
                self.knownHosts.record(
                    fingerprint: request.fingerprint,
                    keyType: request.keyType,
                    host: request.host,
                    port: port)
            }
        }
    }

    // MARK: - Failure copy

    static func missingKeyMessage(host: RemoteHost) -> String {
        "SSH connection to \(host.displayName) could not be opened: this host has an SSH key configured, but its private key could not be loaded from the Keychain (or was rejected as invalid). Re-add the key in Remote Hosts. No plaintext connection was attempted."
    }

    /// User-facing SSH failure copy by typed kind. `coreReason`
    /// carries the machine detail (presented/recorded fingerprints
    /// for a changed key, the daemon's stderr tail after an exit).
    static func failureMessage(
        kind: RemoteSshFailureKind,
        coreReason: String,
        host: RemoteHost
    ) -> String {
        let target = host.sshTarget
        let detail = coreReason.trimmingCharacters(in: .whitespacesAndNewlines)
        switch kind {
        case .hostKeyChanged:
            let detailText = detail.isEmpty ? "" : " (\(detail))"
            return "SSH refused: this host's key has changed\(detailText). Kestrel will not connect to a changed host key. If you reinstalled the host or rotated its key, forget the pinned key in Remote Hosts and reconnect."
        case .authFailed:
            return "SSH authentication failed for \(target): the host rejected this iPad's key. Add this host's public key (Remote Hosts → Copy Key) to ~/.ssh/authorized_keys on the host, then reconnect."
        case .hostKeyRejected:
            return "SSH connection cancelled: the host key for \(host.host) was not trusted."
        case .hostKeyPromptTimeout:
            return "SSH connection to \(target) timed out waiting for host-key confirmation (120 s) and was refused. Reconnect and answer the prompt to trust this host."
        case .timeout:
            return "SSH connection to \(target) timed out."
        case .unreachable:
            return detail.isEmpty
                ? "Couldn't reach \(target) over SSH."
                : "Couldn't reach \(target) over SSH: \(detail)"
        case .daemonExited:
            return detail.isEmpty
                ? "kestrel-remote on \(target) closed the SSH connection."
                : "kestrel-remote on \(target) exited over SSH: \(detail)"
        case .noFailure:
            return detail.isEmpty
                ? "The SSH connection to \(target) closed."
                : detail
        case .other:
            return detail.isEmpty
                ? "The SSH connection to \(target) failed."
                : detail
        }
    }

    // MARK: - Live carrier factory

    private static func liveFactory(
        host: RemoteHost,
        identityPEM: String?,
        pinnedFingerprint: String?
    ) -> RemoteSshCarrierFactory {
        { handlers in
            guard let identityPEM, !identityPEM.isEmpty else { return nil }
            return LiveRemoteSshCarrier.open(
                host: host,
                identityPEM: identityPEM,
                pinnedFingerprint: pinnedFingerprint,
                handlers: handlers)
        }
    }
}

// MARK: - Live carrier over KestrelSSH

/// Live SSH byte carrier backed by the native `KestrelSSH` client: connects
/// with public-key auth, resolves the remote daemon path if needed, execs
/// `kestrel-remote --stdio`, fires `ready`, then pumps raw bytes both ways.
/// Daemon stderr is never forwarded as data: the bounded tail is folded into
/// the terminal close reason so "daemon exited at startup" stays diagnosable.
///
/// Unknown host keys pause the handshake on a bounded wait for the shell's
/// trust decision; a pinned key is compared in-process (mismatch is a hard
/// `hostKeyChanged` failure and never prompts). A locally initiated `close()`
/// fires the terminal close with `.noFailure` and an empty message, which the
/// frame-channel shim suppresses.
final class LiveRemoteSshCarrier: RemoteSshCarrier {
    private let shared: LiveCarrierShared
    private let host: RemoteHost
    private let identity: KestrelSSH.Identity
    private let pinnedFingerprint: String?
    private let handlers: RemoteSshCarrierHandlers
    private let workQueue = DispatchQueue(label: "com.willcraig.kestrel.remote-ssh-live")

    private init(
        host: RemoteHost,
        identity: KestrelSSH.Identity,
        pinnedFingerprint: String?,
        handlers: RemoteSshCarrierHandlers
    ) {
        self.host = host
        self.identity = identity
        self.pinnedFingerprint = pinnedFingerprint.map(Self.normalizeFingerprint)
        self.handlers = handlers
        self.shared = LiveCarrierShared()
    }

    /// Opens the carrier (returns immediately; connects on its own queue).
    /// Nil when the identity PEM cannot be parsed — the shim reports that as
    /// an SSH failure, never falling back to plaintext.
    static func open(
        host: RemoteHost,
        identityPEM: String,
        pinnedFingerprint: String?,
        handlers: RemoteSshCarrierHandlers
    ) -> LiveRemoteSshCarrier? {
        guard let identity = try? KestrelSSH.Identity(opensshPEM: identityPEM, passphrase: nil) else {
            return nil
        }
        let carrier = LiveRemoteSshCarrier(
            host: host,
            identity: identity,
            pinnedFingerprint: pinnedFingerprint,
            handlers: handlers)
        carrier.workQueue.async { [weak carrier] in
            carrier?.run()
        }
        return carrier
    }

    private static func normalizeFingerprint(_ raw: String) -> String {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.hasPrefix("SHA256:") {
            value = String(value.dropFirst("SHA256:".count))
        }
        while value.hasSuffix("=") {
            value = String(value.dropLast())
        }
        return value
    }

    // MARK: - RemoteSshCarrier

    func send(_ data: Data) -> RemoteSshSendOutcome {
        shared.enqueueSend(data)
    }

    func decide(requestID: UInt64, trusted: Bool) {
        shared.decidePrompt(requestID: requestID, trusted: trusted)
    }

    var failureKind: RemoteSshFailureKind {
        shared.failureKindValue
    }

    var lastError: String {
        shared.lastErrorValue
    }

    func close() {
        shared.markClosed()
        shared.cancelPrompts()
        shared.abortChannel()
    }

    deinit {
        close()
    }

    // MARK: - Carrier body (work queue)

    private func run() {
        let port = UInt16(clamping: host.port)
        let verifier = LiveCarrierVerifier(
            shared: shared,
            host: host.host,
            port: port,
            pinnedFingerprint: pinnedFingerprint,
            handlers: handlers)
        var config = KestrelSSH.ConnectionConfig(
            host: host.host,
            username: host.username,
            identity: identity,
            verifier: verifier)
        config.port = port
        config.connectTimeout = .seconds(15)
        config.hostKeyPromptTimeout = .seconds(120)

        let connection: KestrelSSH.SshConnection
        do {
            connection = try KestrelSSH.SshConnection.connectSync(config)
        } catch {
            fail(with: error)
            return
        }
        shared.storeConnection(connection)
        if shared.isClosed {
            connection.disconnectSync()
            fireClose(kind: .noFailure, message: "")
            return
        }

        let daemonPath: String
        do {
            let homeOutput = try connection.execCheckedSync(
                "printf %s \"$HOME\"",
                limits: KestrelSSH.ExecLimits(timeout: .seconds(60)))
            let home = try validateRemoteHome(homeOutput.stdoutStr)
            daemonPath = remoteDaemonPath(remoteDir: nil, home: home)
        } catch {
            connection.disconnectSync()
            fail(with: error)
            return
        }

        let command = daemonStartCommand(path: daemonPath, roots: host.roots)
        let channel: KestrelSSH.SSHChannel
        do {
            channel = try connection.openExecChannelSync(command)
        } catch {
            connection.disconnectSync()
            fail(with: error)
            return
        }
        shared.storeChannel(channel)
        if shared.isClosed {
            channel.close(timeout: .milliseconds(250))
            connection.disconnectSync()
            fireClose(kind: .noFailure, message: shared.lastErrorValue)
            return
        }
        handlers.ready()
        pump(connection: connection, channel: channel)
    }

    private func pump(connection: KestrelSSH.SshConnection, channel: KestrelSSH.SSHChannel) {
        pumpLoop: while true {
            if shared.isClosed {
                channel.close(timeout: .milliseconds(250))
                connection.disconnectSync()
                fireClose(kind: .noFailure, message: shared.lastErrorValue)
                return
            }
            let pending = shared.drainSends()
            for frame in pending {
                do {
                    try channel.send([UInt8](frame))
                } catch {
                    break pumpLoop
                }
            }

            do {
                guard let event = try channel.nextEvent(timeout: .milliseconds(10)) else {
                    break pumpLoop
                }
                switch event {
                case .data(let bytes):
                    if !shared.isClosed {
                        handlers.data(Data(bytes))
                    }
                case .closed:
                    if shared.isClosed {
                        connection.disconnectSync()
                        fireClose(kind: .noFailure, message: shared.lastErrorValue)
                        return
                    }
                    break pumpLoop
                default:
                    // stderr stays in the channel's bounded tail; exit status
                    // is read below when the channel ends.
                    continue
                }
            } catch let error as SSHError {
                if case .deadlineExceeded = error { continue }
                break pumpLoop
            } catch {
                break pumpLoop
            }
        }

        if shared.isClosed {
            channel.close(timeout: .milliseconds(250))
            connection.disconnectSync()
            fireClose(kind: .noFailure, message: shared.lastErrorValue)
            return
        }
        let status = channel.exitCode
        let stderrText = channel.stderrTailText.trimmingCharacters(in: .whitespacesAndNewlines)
        var message = "kestrel-remote closed the SSH channel"
        if let status {
            message += " (exit status \(status))"
        }
        if !stderrText.isEmpty {
            message += ": \(stderrText)"
        }
        shared.setFailure(.daemonExited, message: message)
        let kind = shared.failureKindValue
        let reason = shared.lastErrorValue.isEmpty ? message : shared.lastErrorValue
        connection.disconnectSync()
        fireClose(kind: kind, message: reason)
    }

    private func fail(with error: Error) {
        let (kind, detail) = Self.classify(error)
        shared.setFailure(kind, message: detail)
        fireClose(kind: shared.failureKindValue, message: shared.lastErrorValue)
    }

    private func fireClose(kind: RemoteSshFailureKind, message: String) {
        guard shared.markCloseFired() else { return }
        handlers.close(kind, message)
    }

    private static func classify(_ error: Error) -> (RemoteSshFailureKind, String) {
        if let ssh = error as? SSHError {
            switch ssh {
            case .authFailed:
                return (.authFailed, ssh.description)
            case .hostKeyRejected(let fingerprint):
                return (.hostKeyRejected, "unknown host key rejected (SHA256:\(fingerprint))")
            case .hostKeyChanged(let fingerprint, let line):
                return (.hostKeyChanged,
                        "host key changed: presented SHA256:\(fingerprint), line \(line)")
            case .timeout, .deadlineExceeded:
                return (.timeout, ssh.description)
            case .io, .unreachable:
                return (.unreachable, ssh.description)
            case .remoteCommand, .closed:
                return (.daemonExited, ssh.description)
            default:
                return (.other, ssh.description)
            }
        }
        return (.other, String(describing: error))
    }
}

/// Shared thread-safe state for one live carrier: terminal failure (first
/// wins), bounded send queue, host-key prompt slots, and the live channel.
private final class LiveCarrierShared: @unchecked Sendable {
    private static let sendCapacity = 64

    private let stateLock = NSLock()
    private let promptCondition = NSCondition()
    private var closed = false
    private var closeFired = false
    private var failureKind: RemoteSshFailureKind = .noFailure
    private var errorText = ""
    private var sends: [Data] = []
    private var connection: KestrelSSH.SshConnection?
    private var channel: KestrelSSH.SSHChannel?

    private var nextPromptID: UInt64 = 1
    private var waitingPromptIDs: Set<UInt64> = []
    private var promptAnswers: [UInt64: Bool] = [:]
    private var promptsCancelled = false

    var isClosed: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return closed
    }

    var failureKindValue: RemoteSshFailureKind {
        stateLock.lock()
        defer { stateLock.unlock() }
        return failureKind
    }

    var lastErrorValue: String {
        stateLock.lock()
        defer { stateLock.unlock() }
        return errorText
    }

    func markClosed() {
        stateLock.lock()
        closed = true
        sends.removeAll(keepingCapacity: false)
        stateLock.unlock()
    }

    func markCloseFired() -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        if closeFired { return false }
        closeFired = true
        return true
    }

    /// First-wins terminal failure classification (mirrors the core's
    /// compare-exchange so a verifier-recorded kind/message survives).
    func setFailure(_ kind: RemoteSshFailureKind, message: String) {
        stateLock.lock()
        defer { stateLock.unlock() }
        if failureKind == .noFailure {
            failureKind = kind
            errorText = message
        }
    }

    func storeConnection(_ connection: KestrelSSH.SshConnection) {
        stateLock.lock()
        self.connection = connection
        stateLock.unlock()
    }

    func storeChannel(_ channel: KestrelSSH.SSHChannel) {
        stateLock.lock()
        self.channel = channel
        stateLock.unlock()
    }

    func abortChannel() {
        stateLock.lock()
        let channel = self.channel
        stateLock.unlock()
        channel?.close(timeout: .milliseconds(250))
    }

    // MARK: - Send queue

    func enqueueSend(_ data: Data) -> RemoteSshSendOutcome {
        stateLock.lock()
        defer { stateLock.unlock() }
        if closed || closeFired { return .closed }
        if sends.count >= Self.sendCapacity { return .wouldBlock }
        sends.append(data)
        return .sent
    }

    func drainSends() -> [Data] {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard !sends.isEmpty else { return [] }
        let drained = sends
        sends.removeAll(keepingCapacity: true)
        return drained
    }

    // MARK: - Host-key prompt slots

    func nextPromptIDValue() -> UInt64 {
        promptCondition.lock()
        defer { promptCondition.unlock() }
        let id = nextPromptID
        nextPromptID &+= 1
        if nextPromptID == 0 { nextPromptID = 1 }
        return id
    }

    func beginPrompt(id: UInt64) -> Bool {
        promptCondition.lock()
        defer { promptCondition.unlock() }
        if promptsCancelled { return false }
        waitingPromptIDs.insert(id)
        return true
    }

    /// Waits for `decide(requestID:)` up to `timeout` seconds.
    /// `.some(true)` trusted, `.some(false)` rejected, `.none(timeout:)`
    /// timeout, `.none(cancelled:)` local close/cancel.
    func waitForPrompt(
        id: UInt64, timeout: TimeInterval
    ) -> (trusted: Bool?, reason: PromptWaitEnd) {
        promptCondition.lock()
        defer { promptCondition.unlock() }
        let deadline = Date().addingTimeInterval(timeout)
        while promptAnswers[id] == nil && waitingPromptIDs.contains(id) && !promptsCancelled {
            if !promptCondition.wait(until: deadline) { break }
            if Date() >= deadline { break }
        }
        let answer = promptAnswers.removeValue(forKey: id)
        let wasWaiting = waitingPromptIDs.remove(id) != nil
        let cancelled = promptsCancelled
        if let answer {
            return (answer, .answered)
        }
        if cancelled || !wasWaiting {
            return (nil, .cancelled)
        }
        return (nil, .timeout)
    }

    enum PromptWaitEnd {
        case answered, timeout, cancelled
    }

    func decidePrompt(requestID: UInt64, trusted: Bool) {
        promptCondition.lock()
        guard waitingPromptIDs.remove(requestID) != nil else {
            promptCondition.unlock()
            return
        }
        promptAnswers[requestID] = trusted
        promptCondition.broadcast()
        promptCondition.unlock()
    }

    func cancelPrompts() {
        promptCondition.lock()
        promptsCancelled = true
        waitingPromptIDs.removeAll()
        promptAnswers.removeAll()
        promptCondition.broadcast()
        promptCondition.unlock()
    }
}

/// Synchronous host-key verifier for the live carrier: compares against a
/// pinned fingerprint when present, otherwise prompts the shell and blocks
/// the handshake thread until the decision or the 120 s prompt timeout.
private final class LiveCarrierVerifier: KestrelSSH.HostKeyVerifier, @unchecked Sendable {
    private let shared: LiveCarrierShared
    private let host: String
    private let port: UInt16
    private let pinnedFingerprint: String?
    private let handlers: RemoteSshCarrierHandlers

    init(
        shared: LiveCarrierShared,
        host: String,
        port: UInt16,
        pinnedFingerprint: String?,
        handlers: RemoteSshCarrierHandlers
    ) {
        self.shared = shared
        self.host = host
        self.port = port
        self.pinnedFingerprint = pinnedFingerprint
        self.handlers = handlers
    }

    func verify(host: String, port: UInt16, key: KestrelSSH.SSHHostKey) throws -> Bool {
        let fingerprint = key.fingerprint
        if let pinned = pinnedFingerprint {
            if fingerprint == pinned {
                return true
            }
            shared.setFailure(
                .hostKeyChanged,
                message: "host key changed: presented SHA256:\(fingerprint), recorded SHA256:\(pinned)")
            throw SSHError.hostKeyChanged(fingerprint: fingerprint, line: 0)
        }
        let requestID = shared.nextPromptIDValue()
        guard shared.beginPrompt(id: requestID) else { return false }
        let keyType: String
        if key.algorithm == "ssh-rsa" || key.algorithm.hasPrefix("rsa-sha2-") {
            keyType = "ssh-rsa"
        } else {
            keyType = key.algorithm
        }
        handlers.hostKey(RemoteSshHostKeyRequest(
            requestID: requestID,
            host: host,
            port: port,
            fingerprint: fingerprint,
            keyType: keyType))
        let (trusted, end) = shared.waitForPrompt(id: requestID, timeout: 120)
        switch end {
        case .answered:
            if trusted == true {
                return true
            }
            shared.setFailure(
                .hostKeyRejected,
                message: "host key rejected (SHA256:\(fingerprint))")
            return false
        case .timeout:
            shared.setFailure(
                .hostKeyPromptTimeout,
                message: "timed out waiting for host-key confirmation (SHA256:\(fingerprint))")
            return false
        case .cancelled:
            return false
        }
    }
}
