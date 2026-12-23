import CryptoKit
// SSH-2 client connection: version exchange, KEXINIT negotiation,
// curve25519-sha256 key exchange, host-key verification, public-key
// authentication, reader/dispatch thread, channel multiplexing, and the
// public `SshConnection` API used by KestrelRemote.
import Foundation

/// Result of the authenticated SSH handshake.
struct SSHHandshakeResult {
    let serverVersion: String
    let sessionID: [UInt8]
    let serverSignatureAlgorithms: [String]
    let hostKeyBlob: [UInt8]
}

/// Parses SSH_MSG_EXT_INFO and returns extension name -> value strings.
func sshParseExtInfo(_ payload: [UInt8]) throws -> [String: String] {
    var reader = SSHReader(payload)
    guard try reader.readByte() == SSHMessage.extInfo else {
        throw SSHError.protocolError("expected SSH_MSG_EXT_INFO")
    }
    let count = Int(try reader.readUInt32())
    guard count >= 0, count <= 1024 else {
        throw SSHError.protocolError("too many SSH_MSG_EXT_INFO extensions")
    }
    var result: [String: String] = [:]
    for _ in 0..<count {
        let name = try reader.readStringUTF8()
        let valueBytes = try reader.readString()
        result[name] = String(decoding: valueBytes, as: UTF8.self)
    }
    guard reader.isAtEnd else {
        throw SSHError.protocolError("trailing bytes in SSH_MSG_EXT_INFO")
    }
    return result
}

private func sshHostKeyMatchesAlgorithm(
    _ hostKey: SSHHostKey, _ negotiatedAlgorithm: String
) -> Bool {
    switch hostKey.data {
    case .ed25519:
        return negotiatedAlgorithm == "ssh-ed25519"
    case .ecdsa(let curve, _):
        return negotiatedAlgorithm == curve.algorithmName
    case .rsa:
        return negotiatedAlgorithm == "rsa-sha2-512" || negotiatedAlgorithm == "rsa-sha2-256"
    }
}

/// Performs the SSH transport handshake (version exchange through
/// SSH_MSG_USERAUTH_SUCCESS) on `stream`/`codec`. Runs on the connecting
/// thread before the reader thread starts.
func sshPerformHandshake(
    stream: SSHSocketStream,
    codec: SSHPacketCodec,
    config: ConnectionConfig,
    deadline: SSHDeadline?
) throws -> SSHHandshakeResult {
    // 1. Version exchange.
    let clientVersion = SSHDefaults.clientVersion
    try stream.writeAll(Array((clientVersion + "\r\n").utf8), deadline: deadline)
    var serverVersion: String?
    var linesRead = 0
    var totalBannerBytes = 0
    while linesRead < 64 {
        let rawLine = try stream.readLine(maxLength: 1024, deadline: deadline)
        linesRead += 1
        totalBannerBytes += rawLine.count
        guard totalBannerBytes <= 8192 else {
            throw SSHError.protocolError("SSH server banner too large")
        }
        var lineBytes = rawLine
        if lineBytes.last == 0x0A { lineBytes.removeLast() }
        if lineBytes.last == 0x0D { lineBytes.removeLast() }
        guard let line = String(bytes: lineBytes, encoding: .utf8) else {
            throw SSHError.protocolError("SSH identification line is not valid UTF-8")
        }
        if line.hasPrefix("SSH-") {
            guard line.hasPrefix("SSH-2.0-") || line.hasPrefix("SSH-1.99-") else {
                throw SSHError.protocolError("unsupported SSH protocol version: \(line)")
            }
            guard line.utf8.count <= 255 else {
                throw SSHError.protocolError("SSH identification line too long")
            }
            serverVersion = line
            break
        }
    }
    guard let serverVersion else {
        throw SSHError.protocolError("server sent no SSH identification string")
    }

    // 2. KEXINIT exchange and negotiation.
    var cookie = [UInt8](repeating: 0, count: 16)
    var rng = SystemRandomNumberGenerator()
    for index in 0..<cookie.count {
        cookie[index] = UInt8.random(in: 0...255, using: &rng)
    }
    let clientKexInit = SSHKexInit.clientDefault(cookie: cookie)
    let clientKexInitPayload = clientKexInit.payload()
    try codec.writePacket(clientKexInitPayload, to: stream, deadline: deadline)
    let serverKexInitPayload = try codec.readPacket(from: stream, deadline: deadline)
    let serverKexInit = try SSHKexInit.parse(payload: serverKexInitPayload)
    let negotiated = try SSHNegotiatedAlgorithms.negotiate(
        client: clientKexInit, server: serverKexInit)
    var discardFirstKexPacket = false
    if serverKexInit.firstKexPacketFollows {
        let guessedKex = serverKexInit.kexAlgorithms.first
        let guessedHostKey = serverKexInit.hostKeyAlgorithms.first
        if guessedKex != negotiated.kex || guessedHostKey != negotiated.hostKeyAlgorithm {
            discardFirstKexPacket = true
        }
    }

    // 3. curve25519-sha256 KEX.
    let ephemeral = Curve25519.KeyAgreement.PrivateKey()
    let clientEphemeral = Array(ephemeral.publicKey.rawRepresentation)
    var initWriter = SSHWriter()
    initWriter.writeByte(SSHMessage.kexECDHInit)
    initWriter.writeString(clientEphemeral)
    try codec.writePacket(initWriter.bytes, to: stream, deadline: deadline)
    if discardFirstKexPacket {
        _ = try codec.readPacket(from: stream, deadline: deadline)
    }
    let replyPayload = try codec.readPacket(from: stream, deadline: deadline)
    var replyReader = SSHReader(replyPayload)
    let replyType = try replyReader.readByte()
    guard replyType == SSHMessage.kexECDHReply else {
        throw SSHError.protocolError("expected SSH_MSG_KEX_ECDH_REPLY, got \(replyType)")
    }
    let hostKeyBlob = try replyReader.readString()
    let serverEphemeral = try replyReader.readString()
    let signatureBlob = try replyReader.readString()
    guard replyReader.isAtEnd else {
        throw SSHError.protocolError("trailing bytes in SSH_MSG_KEX_ECDH_REPLY")
    }
    guard serverEphemeral.count == 32 else {
        throw SSHError.protocolError("invalid X25519 server ephemeral key length")
    }
    let hostKey = try SSHHostKey(blob: hostKeyBlob)
    guard sshHostKeyMatchesAlgorithm(hostKey, negotiated.hostKeyAlgorithm) else {
        throw SSHError.protocolError("server host key type does not match negotiated algorithm")
    }
    let serverPublicKey: Curve25519.KeyAgreement.PublicKey
    do {
        serverPublicKey = try Curve25519.KeyAgreement.PublicKey(
            rawRepresentation: Data(serverEphemeral))
    } catch {
        throw SSHError.protocolError("invalid X25519 server public key")
    }
    let sharedSecret: SharedSecret
    do {
        sharedSecret = try ephemeral.sharedSecretFromKeyAgreement(with: serverPublicKey)
    } catch {
        throw SSHError.cryptoError("X25519 key agreement failed")
    }
    let sharedSecretRaw = sharedSecret.withUnsafeBytes { Array($0) }
    guard sharedSecretRaw.contains(where: { $0 != 0 }) else {
        throw SSHError.protocolError("all-zero X25519 shared secret")
    }
    let exchangeHash = SSHKeyDerivation.exchangeHash(
        clientVersion: clientVersion,
        serverVersion: serverVersion,
        clientKexInit: clientKexInitPayload,
        serverKexInit: serverKexInitPayload,
        hostKeyBlob: hostKeyBlob,
        clientEphemeral: clientEphemeral,
        serverEphemeral: serverEphemeral,
        sharedSecret: sharedSecretRaw
    )
    let signatureValid = try hostKey.verifySignature(
        signatureBlob: signatureBlob,
        negotiatedAlgorithm: negotiated.hostKeyAlgorithm,
        data: exchangeHash
    )
    guard signatureValid else {
        throw SSHError.cryptoError("server host key signature is invalid")
    }
    let accepted = try config.verifier.verify(
        host: config.host, port: config.port, key: hostKey)
    guard accepted else {
        throw SSHError.hostKeyRejected(fingerprint: hostKey.fingerprint)
    }
    let sessionID = exchangeHash

    // 4. NEWKEYS and key derivation.
    let mpintEncodedSharedSecret = SSHWriter.mpintEncoded(sharedSecretRaw)
    func derive(_ letter: UInt8, _ length: Int) -> [UInt8] {
        SSHKeyDerivation.deriveKey(
            letter: letter,
            length: length,
            mpintEncodedSharedSecret: mpintEncodedSharedSecret,
            exchangeHash: exchangeHash,
            sessionID: sessionID
        )
    }
    let ivClientToServer = derive(UInt8(ascii: "A"), negotiated.cipherClientToServer.ivLength)
    let ivServerToClient = derive(UInt8(ascii: "B"), negotiated.cipherServerToClient.ivLength)
    let keyClientToServer = derive(UInt8(ascii: "C"), negotiated.cipherClientToServer.keyLength)
    let keyServerToClient = derive(UInt8(ascii: "D"), negotiated.cipherServerToClient.keyLength)
    try codec.writePacket([SSHMessage.newKeys], to: stream, deadline: deadline)
    try codec.installSendCipher(
        suite: negotiated.cipherClientToServer, key: keyClientToServer, iv: ivClientToServer)
    let serverNewKeys = try codec.readPacket(from: stream, deadline: deadline)
    guard serverNewKeys == [SSHMessage.newKeys] else {
        throw SSHError.protocolError("expected SSH_MSG_NEWKEYS from server")
    }
    try codec.installReceiveCipher(
        suite: negotiated.cipherServerToClient, key: keyServerToClient, iv: ivServerToClient)

    // 5. Service request (handling EXT_INFO / BANNER / IGNORE / DEBUG).
    var serverSignatureAlgorithms: [String] = []
    func processAuxiliary(_ payload: [UInt8]) throws -> Bool {
        guard let type = payload.first else { return false }
        switch type {
        case SSHMessage.extInfo:
            let extensions = try sshParseExtInfo(payload)
            if let sigAlgs = extensions["server-sig-algs"] {
                serverSignatureAlgorithms = sigAlgs.split(separator: ",").map {
                    $0.trimmingCharacters(in: .whitespaces)
                }.filter { !$0.isEmpty }
            }
            return true
        case SSHMessage.userauthBanner, SSHMessage.ignore, SSHMessage.debug:
            return true
        case SSHMessage.disconnect:
            return false
        default:
            return false
        }
    }
    var serviceRequest = SSHWriter()
    serviceRequest.writeByte(SSHMessage.serviceRequest)
    serviceRequest.writeString("ssh-userauth")
    try codec.writePacket(serviceRequest.bytes, to: stream, deadline: deadline)
    while true {
        let payload = try codec.readPacket(from: stream, deadline: deadline)
        guard let type = payload.first else {
            throw SSHError.protocolError("empty SSH packet during service request")
        }
        if type == SSHMessage.serviceAccept {
            var reader = SSHReader(payload)
            _ = try reader.readByte()
            let service = try reader.readStringUTF8()
            guard service == "ssh-userauth" else {
                throw SSHError.protocolError("server accepted unexpected service \(service)")
            }
            break
        }
        if type == SSHMessage.extInfo || type == SSHMessage.userauthBanner
            || type == SSHMessage.ignore || type == SSHMessage.debug
        {
            guard try processAuxiliary(payload) else {
                throw SSHError.closed
            }
            continue
        }
        if type == SSHMessage.disconnect {
            throw SSHError.closed
        }
        throw SSHError.protocolError("unexpected message \(type) during service request")
    }

    // 6. Public-key authentication.
    let algorithm = try config.identity.resolveAuthAlgorithm(
        serverSignatureAlgorithms: serverSignatureAlgorithms)
    var signedData = SSHWriter()
    signedData.writeString(sessionID)
    signedData.writeByte(SSHMessage.userauthRequest)
    signedData.writeString(config.username)
    signedData.writeString("ssh-connection")
    signedData.writeString("publickey")
    signedData.writeBoolean(true)
    signedData.writeString(algorithm)
    signedData.writeString(config.identity.publicKeyBlob)
    let authSignatureBlob: [UInt8]
    do {
        authSignatureBlob = try config.identity.signatureBlob(
            signedData: signedData.bytes, algorithm: algorithm)
    } catch let error as SSHError {
        throw error
    } catch {
        throw SSHError.cryptoError("failed to sign authentication request")
    }
    var authRequest = SSHWriter()
    authRequest.writeByte(SSHMessage.userauthRequest)
    authRequest.writeString(config.username)
    authRequest.writeString("ssh-connection")
    authRequest.writeString("publickey")
    authRequest.writeBoolean(true)
    authRequest.writeString(algorithm)
    authRequest.writeString(config.identity.publicKeyBlob)
    authRequest.writeString(authSignatureBlob)
    try codec.writePacket(authRequest.bytes, to: stream, deadline: deadline)
    while true {
        let payload = try codec.readPacket(from: stream, deadline: deadline)
        guard let type = payload.first else {
            throw SSHError.protocolError("empty SSH packet during authentication")
        }
        switch type {
        case SSHMessage.userauthSuccess:
            return SSHHandshakeResult(
                serverVersion: serverVersion,
                sessionID: sessionID,
                serverSignatureAlgorithms: serverSignatureAlgorithms,
                hostKeyBlob: hostKeyBlob
            )
        case SSHMessage.userauthFailure:
            throw SSHError.authFailed
        case SSHMessage.extInfo, SSHMessage.userauthBanner, SSHMessage.ignore, SSHMessage.debug:
            guard try processAuxiliary(payload) else {
                throw SSHError.closed
            }
        case SSHMessage.disconnect:
            throw SSHError.closed
        default:
            throw SSHError.protocolError("unexpected message \(type) during authentication")
        }
    }
}

/// Connection core shared between `SshConnection` and its reader thread.
final class SSHConnectionCore: @unchecked Sendable {
    let stream: SSHSocketStream
    let codec: SSHPacketCodec
    let config: ConnectionConfig
    let serverVersion: String
    let sessionID: [UInt8]
    let serverSignatureAlgorithms: [String]
    let hostKeyBlob: [UInt8]

    private let stateLock = NSCondition()
    private enum State {
        case ready
        case closed
    }
    private var state: State = .ready
    private var closeError: SSHError?
    private var channels: [UInt32: SSHChannel] = [:]
    private var nextChannelID: UInt32 = 0
    private var readerFinished = false

    // Outbound wire gate / rekey state. Held across a whole key exchange so
    // no application packet can be written between KEXINIT and NEWKEYS.
    private let sendGate = NSCondition()
    private var rekeyActive = false
    private var pendingOutbound: [[UInt8]] = []
    private var rekeyRequested = false
    private var rekeyGeneration: UInt64 = 0
    private var bytesSinceRekey = 0
    private var lastRekeyNanos: UInt64 = SSHConnectionCore.monotonicNanos()
    private var readerThreadID: pthread_t?
    private var keepalive: SSHKeepaliveTracker

    init(
        stream: SSHSocketStream, codec: SSHPacketCodec, config: ConnectionConfig,
        handshake: SSHHandshakeResult
    ) {
        self.stream = stream
        self.codec = codec
        self.config = config
        self.serverVersion = handshake.serverVersion
        self.sessionID = handshake.sessionID
        self.serverSignatureAlgorithms = handshake.serverSignatureAlgorithms
        self.hostKeyBlob = handshake.hostKeyBlob
        self.keepalive = SSHKeepaliveTracker(
            interval: config.keepaliveInterval, countMax: config.keepaliveCountMax,
            now: SSHConnectionCore.monotonicNanos())
    }

    static func monotonicNanos() -> UInt64 {
        DispatchTime.now().uptimeNanoseconds
    }

    var closeReason: SSHError? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return closeError
    }

    var rekeyCount: UInt64 {
        sendGate.lock()
        defer { sendGate.unlock() }
        return rekeyGeneration
    }

    func startReader() {
        let thread = Thread { [self] in
            self.readLoop()
        }
        thread.name = "KestrelSSHReader"
        thread.start()
    }

    var isClosed: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return state == .closed
    }

    func sendPacket(_ payload: [UInt8], deadline: SSHDeadline?) throws {
        sendGate.lock()
        if rekeyActive {
            // During key re-exchange application packets (channel data,
            // replies, window adjusts) are queued until NEWKEYS completes.
            stateLock.lock()
            let closed = state == .closed
            let error = closeError ?? SSHError.closed
            stateLock.unlock()
            if closed {
                sendGate.unlock()
                throw error
            }
            pendingOutbound.append(payload)
            sendGate.unlock()
            return
        }
        stateLock.lock()
        if state == .closed {
            let error = closeError ?? SSHError.closed
            stateLock.unlock()
            sendGate.unlock()
            throw error
        }
        stateLock.unlock()
        do {
            try codec.writePacket(payload, to: stream, deadline: deadline)
        } catch {
            sendGate.unlock()
            let mapped = sshMapEstablishedError(error)
            failConnection(mapped)
            throw mapped
        }
        bytesSinceRekey += payload.count + 16
        if config.rekeyBytesLimit > 0 && bytesSinceRekey >= config.rekeyBytesLimit {
            rekeyRequested = true
        }
        sendGate.unlock()
    }

    /// Best-effort request for a client-initiated rekey (the reader thread
    /// performs it between packets).
    func requestRekey() {
        sendGate.lock()
        rekeyRequested = true
        sendGate.broadcast()
        sendGate.unlock()
    }

    /// Requests a client-initiated rekey and waits until it completes or the
    /// deadline/connection closes.
    func rekeyAndWait(deadline: SSHDeadline?) throws {
        sendGate.lock()
        stateLock.lock()
        let closed = state == .closed
        let closeError = self.closeError ?? SSHError.closed
        stateLock.unlock()
        if closed {
            sendGate.unlock()
            throw closeError
        }
        rekeyRequested = true
        let target = rekeyGeneration + 1
        sendGate.broadcast()
        while rekeyGeneration < target {
            stateLock.lock()
            let closedNow = state == .closed
            let errorNow = self.closeError ?? SSHError.closed
            stateLock.unlock()
            if closedNow {
                sendGate.unlock()
                throw errorNow
            }
            if let deadline {
                if deadline.expired {
                    sendGate.unlock()
                    throw SSHError.deadlineExceeded(
                        operation: "SshConnection::rekey", timeout: deadline.timeout)
                }
                let wait = deadline.waitSeconds
                if wait <= 0 {
                    sendGate.unlock()
                    throw SSHError.deadlineExceeded(
                        operation: "SshConnection::rekey", timeout: deadline.timeout)
                }
                if !sendGate.wait(until: Date(timeIntervalSinceNow: wait)),
                    rekeyGeneration < target
                {
                    continue
                }
            } else {
                sendGate.wait()
            }
        }
        sendGate.unlock()
    }

    func sendChannelEOF(remoteID: UInt32, deadline: SSHDeadline?) throws {
        var writer = SSHWriter()
        writer.writeByte(SSHMessage.channelEOF)
        writer.writeUInt32(remoteID)
        try sendPacket(writer.bytes, deadline: deadline)
    }

    func sendChannelClose(remoteID: UInt32, deadline: SSHDeadline?) throws {
        var writer = SSHWriter()
        writer.writeByte(SSHMessage.channelClose)
        writer.writeUInt32(remoteID)
        try sendPacket(writer.bytes, deadline: deadline)
    }

    func sendWindowAdjust(remoteID: UInt32, bytes: UInt32) {
        var writer = SSHWriter()
        writer.writeByte(SSHMessage.channelWindowAdjust)
        writer.writeUInt32(remoteID)
        writer.writeUInt32(bytes)
        try? sendPacket(writer.bytes, deadline: nil)
    }

    func openSession(deadline: SSHDeadline?, operation: String) throws -> SSHChannel {
        stateLock.lock()
        guard state == .ready else {
            let error = closeError ?? SSHError.closed
            stateLock.unlock()
            throw error
        }
        let localID = nextChannelID
        nextChannelID &+= 1
        let channel = SSHChannel(
            localID: localID, core: self, initialWindow: SSHDefaults.channelWindow)
        channels[localID] = channel
        stateLock.unlock()
        var writer = SSHWriter()
        writer.writeByte(SSHMessage.channelOpen)
        writer.writeString("session")
        writer.writeUInt32(localID)
        writer.writeUInt32(SSHDefaults.channelWindow)
        writer.writeUInt32(SSHDefaults.channelMaxPacket)
        do {
            try sendPacket(writer.bytes, deadline: deadline)
            try channel.waitUntilOpen(deadline: deadline, operation: operation)
        } catch let error as SSHError {
            removeChannel(localID)
            throw mapDeadline(error, deadline: deadline, operation: operation)
        }
        return channel
    }

    func openExecChannel(
        command: String, deadline: SSHDeadline?, operation: String
    ) throws -> SSHChannel {
        let channel = try openSession(deadline: deadline, operation: operation)
        do {
            try channel.requestExec(
                command: command, deadline: deadline, operation: operation)
        } catch {
            channel.abort()
            throw error
        }
        return channel
    }

    func removeChannel(_ localID: UInt32) {
        stateLock.lock()
        channels.removeValue(forKey: localID)
        stateLock.unlock()
    }

    func close(timeout: Duration) {
        let deadline = SSHDeadline(timeout: timeout)
        stateLock.lock()
        let alreadyClosed = state == .closed
        stateLock.unlock()
        if !alreadyClosed {
            var writer = SSHWriter()
            writer.writeByte(SSHMessage.disconnect)
            writer.writeUInt32(11)  // SSH_DISCONNECT_BY_APPLICATION
            writer.writeString("")
            writer.writeString("")
            try? sendPacket(writer.bytes, deadline: deadline)
            failConnection(.closed)
        } else {
            stream.shutdown()
        }
        stateLock.lock()
        while !readerFinished {
            if let deadline {
                if deadline.expired { break }
                let wait = deadline.waitSeconds
                if wait <= 0 { break }
                if !stateLock.wait(until: Date(timeIntervalSinceNow: wait)) {
                    break
                }
            } else {
                stateLock.wait()
            }
        }
        stateLock.unlock()
        stream.close()
    }

    func shutdown() {
        failConnection(.closed)
    }

    private func failConnection(_ error: SSHError) {
        stateLock.lock()
        if state == .closed {
            stateLock.unlock()
            return
        }
        state = .closed
        closeError = error
        let allChannels = Array(channels.values)
        channels.removeAll()
        stateLock.unlock()
        for channel in allChannels {
            channel.fail(error)
        }
        stream.shutdown()
        sendGate.lock()
        sendGate.broadcast()
        sendGate.unlock()
    }

    private func channelFor(_ id: UInt32) -> SSHChannel? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return channels[id]
    }

    private func pollTimeoutMilliseconds() -> Int64 {
        var milliseconds: Int64 = 50
        if keepalive.isEnabled {
            let intervalMs = Int64(max(1, keepalive.intervalNanos / 1_000_000))
            milliseconds = min(milliseconds, max(1, intervalMs / 2))
        }
        return milliseconds
    }

    private func shouldStartRekey(now: UInt64) -> Bool {
        sendGate.lock()
        defer { sendGate.unlock() }
        if rekeyRequested { return true }
        let timeLimit = sshDurationNanoseconds(config.rekeyTimeLimit)
        if timeLimit > 0 && now >= lastRekeyNanos {
            if now - lastRekeyNanos >= timeLimit { return true }
        }
        return false
    }

    private func readLoop() {
        readerThreadID = pthread_self()
        while true {
            let deadline = SSHDeadline(
                timeout: .milliseconds(pollTimeoutMilliseconds()))
            let payload: [UInt8]
            do {
                payload = try codec.readPacket(from: stream, deadline: deadline)
            } catch let streamError as SSHStreamError {
                if case .timeout = streamError {
                    if !handleIdleTick() { break }
                    continue
                }
                failConnection(sshMapEstablishedError(streamError))
                break
            } catch {
                failConnection(sshMapEstablishedError(error))
                break
            }
            keepalive.noteInbound(now: Self.monotonicNanos())
            if payload.first == SSHMessage.kexInit {
                do {
                    let deferred = try performRekey(serverKexInitPayload: payload)
                    keepalive.noteInbound(now: Self.monotonicNanos())
                    var keepGoing = true
                    for packet in deferred {
                        keepGoing = try handlePacket(packet)
                        if !keepGoing { break }
                    }
                    if !keepGoing {
                        failConnection(.closed)
                        break
                    }
                } catch let error as SSHError {
                    failConnection(error)
                    break
                } catch {
                    failConnection(.io(String(describing: error)))
                    break
                }
                continue
            }
            do {
                let keepGoing = try handlePacket(payload)
                if !keepGoing {
                    failConnection(.closed)
                    break
                }
            } catch let error as SSHError {
                failConnection(error)
                break
            } catch {
                failConnection(.io(String(describing: error)))
                break
            }
            if shouldStartRekey(now: Self.monotonicNanos()) {
                do {
                    let deferred = try performRekey(serverKexInitPayload: nil)
                    keepalive.noteInbound(now: Self.monotonicNanos())
                    var keepGoing = true
                    for packet in deferred {
                        keepGoing = try handlePacket(packet)
                        if !keepGoing { break }
                    }
                    if !keepGoing {
                        failConnection(.closed)
                        break
                    }
                } catch let error as SSHError {
                    failConnection(error)
                    break
                } catch {
                    failConnection(.io(String(describing: error)))
                    break
                }
            }
        }
        stream.close()
        sendGate.lock()
        rekeyActive = false
        sendGate.broadcast()
        sendGate.unlock()
        stateLock.lock()
        readerFinished = true
        stateLock.broadcast()
        stateLock.unlock()
    }

    /// Periodic work while no packet is arriving (poll deadline expired).
    private func handleIdleTick() -> Bool {
        let now = Self.monotonicNanos()
        if keepalive.isEnabled {
            switch keepalive.tick(now: now) {
            case .none:
                break
            case .send:
                do {
                    try sendPacket(sshKeepaliveRequestPayload(), deadline: nil)
                } catch {
                    return false
                }
            case .timeout:
                failConnection(.timeout)
                return false
            }
        }
        if shouldStartRekey(now: now) {
            do {
                let deferred = try performRekey(serverKexInitPayload: nil)
                keepalive.noteInbound(now: Self.monotonicNanos())
                for packet in deferred {
                    if !(try handlePacket(packet)) {
                        failConnection(.closed)
                        return false
                    }
                }
            } catch let error as SSHError {
                failConnection(error)
                return false
            } catch {
                failConnection(.io(String(describing: error)))
                return false
            }
        }
        return true
    }

    private func writeKexPacket(_ payload: [UInt8]) throws {
        sendGate.lock()
        defer { sendGate.unlock() }
        do {
            try codec.writePacket(payload, to: stream, deadline: nil)
        } catch {
            throw sshMapEstablishedError(error)
        }
    }

    private func writePacketGateHeld(_ payload: [UInt8]) throws {
        do {
            try codec.writePacket(payload, to: stream, deadline: nil)
        } catch {
            throw sshMapEstablishedError(error)
        }
    }

    /// Performs a key re-exchange (client- or server-initiated). Runs on the
    /// reader thread and holds `sendGate` for the whole exchange so other
    /// threads' application packets are queued until NEWKEYS. Sequence
    /// numbers are never reset; key derivation uses the original session ID.
    private func performRekey(serverKexInitPayload initialServerKex: [UInt8]?) throws
        -> [[UInt8]]
    {
        sendGate.lock()
        if rekeyActive {
            sendGate.unlock()
            throw SSHError.protocolError("overlapping SSH key exchange")
        }
        rekeyActive = true
        rekeyRequested = false
        sendGate.unlock()
        var completed = false
        defer {
            if !completed {
                sendGate.lock()
                rekeyActive = false
                pendingOutbound.removeAll()
                sendGate.broadcast()
                sendGate.unlock()
            }
        }
        let clientKexInit = SSHKexInit.clientDefault(cookie: sshRandomBytes(16))
        let clientKexInitPayload = clientKexInit.payload()
        let ephemeral = Curve25519.KeyAgreement.PrivateKey()
        let clientEphemeral = Array(ephemeral.publicKey.rawRepresentation)
        try writeKexPacket(clientKexInitPayload)
        var initWriter = SSHWriter()
        initWriter.writeByte(SSHMessage.kexECDHInit)
        initWriter.writeString(clientEphemeral)
        try writeKexPacket(initWriter.bytes)

        var serverKexInitPayload: [UInt8]?
        var serverKexInitParsed: SSHKexInit?
        var negotiated: SSHNegotiatedAlgorithms?
        if let initialServerKex {
            serverKexInitPayload = initialServerKex
            let parsed = try SSHKexInit.parse(payload: initialServerKex)
            serverKexInitParsed = parsed
            negotiated = try SSHNegotiatedAlgorithms.negotiate(
                client: clientKexInit, server: parsed)
        }
        var discardGuessedReply = false
        var deferredPackets: [[UInt8]] = []
        var replyPayload: [UInt8]?
        while replyPayload == nil {
            let packet = try codec.readPacket(from: stream, deadline: nil)
            guard let type = packet.first else {
                throw SSHError.protocolError("empty SSH packet during rekey")
            }
            switch type {
            case SSHMessage.kexInit:
                let parsed = try SSHKexInit.parse(payload: packet)
                if let existingParsed = serverKexInitParsed {
                    // OpenSSH tolerates an exact duplicate KEXINIT (same
                    // cookie and parameters) during re-exchange; conflicting
                    // KEXINIT parameters must fail closed.
                    if parsed == existingParsed { continue }
                    throw SSHError.protocolError(
                        "conflicting SSH_MSG_KEXINIT during key re-exchange")
                }
                serverKexInitPayload = packet
                serverKexInitParsed = parsed
                let negotiatedNow = try SSHNegotiatedAlgorithms.negotiate(
                    client: clientKexInit, server: parsed)
                negotiated = negotiatedNow
                if parsed.firstKexPacketFollows {
                    let guessedKex = parsed.kexAlgorithms.first
                    let guessedHostKey = parsed.hostKeyAlgorithms.first
                    if guessedKex != negotiatedNow.kex
                        || guessedHostKey != negotiatedNow.hostKeyAlgorithm
                    {
                        discardGuessedReply = true
                    }
                }
            case SSHMessage.kexECDHReply:
                if discardGuessedReply {
                    discardGuessedReply = false
                    continue
                }
                replyPayload = packet
            case SSHMessage.ignore, SSHMessage.debug:
                continue
            case SSHMessage.disconnect:
                throw SSHError.closed
            default:
                // In-flight application packets sent before the peer saw
                // our KEXINIT are legal; deliver them after NEWKEYS.
                if serverKexInitPayload == nil {
                    deferredPackets.append(packet)
                    continue
                }
                throw SSHError.protocolError(
                    "unexpected message \(type) during key re-exchange")
            }
        }
        guard let serverKexInitPayload, let negotiated, let replyPayload,
            serverKexInitParsed != nil
        else {
            throw SSHError.protocolError("incomplete key re-exchange")
        }
        var replyReader = SSHReader(replyPayload)
        _ = try replyReader.readByte()
        let hostKeyBlob = try replyReader.readString()
        let serverEphemeral = try replyReader.readString()
        let signatureBlob = try replyReader.readString()
        guard replyReader.isAtEnd else {
            throw SSHError.protocolError("trailing bytes in SSH_MSG_KEX_ECDH_REPLY")
        }
        guard hostKeyBlob == self.hostKeyBlob else {
            throw SSHError.cryptoError("server host key changed during rekey")
        }
        guard serverEphemeral.count == 32 else {
            throw SSHError.protocolError("invalid X25519 server ephemeral key length")
        }
        let hostKey = try SSHHostKey(blob: hostKeyBlob)
        guard sshHostKeyMatchesAlgorithm(hostKey, negotiated.hostKeyAlgorithm) else {
            throw SSHError.protocolError("server host key type does not match negotiated algorithm")
        }
        let serverPublicKey: Curve25519.KeyAgreement.PublicKey
        do {
            serverPublicKey = try Curve25519.KeyAgreement.PublicKey(
                rawRepresentation: Data(serverEphemeral))
        } catch {
            throw SSHError.protocolError("invalid X25519 server public key")
        }
        let sharedSecret: SharedSecret
        do {
            sharedSecret = try ephemeral.sharedSecretFromKeyAgreement(with: serverPublicKey)
        } catch {
            throw SSHError.cryptoError("X25519 key agreement failed during rekey")
        }
        let sharedSecretRaw = sharedSecret.withUnsafeBytes { Array($0) }
        guard sharedSecretRaw.contains(where: { $0 != 0 }) else {
            throw SSHError.protocolError("all-zero X25519 shared secret")
        }
        let exchangeHash = SSHKeyDerivation.exchangeHash(
            clientVersion: SSHDefaults.clientVersion,
            serverVersion: serverVersion,
            clientKexInit: clientKexInitPayload,
            serverKexInit: serverKexInitPayload,
            hostKeyBlob: hostKeyBlob,
            clientEphemeral: clientEphemeral,
            serverEphemeral: serverEphemeral,
            sharedSecret: sharedSecretRaw
        )
        let signatureValid = try hostKey.verifySignature(
            signatureBlob: signatureBlob,
            negotiatedAlgorithm: negotiated.hostKeyAlgorithm,
            data: exchangeHash
        )
        guard signatureValid else {
            throw SSHError.cryptoError("server host key signature is invalid during rekey")
        }
        let mpintEncodedSharedSecret = SSHWriter.mpintEncoded(sharedSecretRaw)
        func derive(_ letter: UInt8, _ length: Int) -> [UInt8] {
            SSHKeyDerivation.deriveKey(
                letter: letter,
                length: length,
                mpintEncodedSharedSecret: mpintEncodedSharedSecret,
                exchangeHash: exchangeHash,
                sessionID: sessionID
            )
        }
        let ivClientToServer = derive(
            UInt8(ascii: "A"), negotiated.cipherClientToServer.ivLength)
        let ivServerToClient = derive(
            UInt8(ascii: "B"), negotiated.cipherServerToClient.ivLength)
        let keyClientToServer = derive(
            UInt8(ascii: "C"), negotiated.cipherClientToServer.keyLength)
        let keyServerToClient = derive(
            UInt8(ascii: "D"), negotiated.cipherServerToClient.keyLength)
        try writeKexPacket([SSHMessage.newKeys])
        try codec.installSendCipher(
            suite: negotiated.cipherClientToServer, key: keyClientToServer, iv: ivClientToServer)
        while true {
            let packet = try codec.readPacket(from: stream, deadline: nil)
            if packet == [SSHMessage.newKeys] { break }
            if let type = packet.first, type == SSHMessage.ignore || type == SSHMessage.debug {
                continue
            }
            throw SSHError.protocolError("expected SSH_MSG_NEWKEYS from server during rekey")
        }
        try codec.installReceiveCipher(
            suite: negotiated.cipherServerToClient, key: keyServerToClient, iv: ivServerToClient)
        // Flush application packets queued during the exchange, in order,
        // under the new send keys, then release the gate.
        sendGate.lock()
        for pending in pendingOutbound {
            do {
                try codec.writePacket(pending, to: stream, deadline: nil)
            } catch {
                sendGate.unlock()
                throw sshMapEstablishedError(error)
            }
        }
        pendingOutbound.removeAll()
        bytesSinceRekey = 0
        lastRekeyNanos = Self.monotonicNanos()
        rekeyGeneration += 1
        rekeyActive = false
        completed = true
        sendGate.broadcast()
        sendGate.unlock()
        return deferredPackets
    }

    /// Returns false when the connection should stop reading (peer
    /// DISCONNECT).
    private func handlePacket(_ payload: [UInt8]) throws -> Bool {
        guard let message = payload.first else {
            throw SSHError.protocolError("empty SSH packet")
        }
        var reader = SSHReader(payload)
        _ = try reader.readByte()
        switch message {
        case SSHMessage.disconnect:
            _ = try? reader.readUInt32()
            _ = try? reader.readStringUTF8()
            _ = try? reader.readStringUTF8()
            return false
        case SSHMessage.ignore, SSHMessage.debug, SSHMessage.unimplemented,
            SSHMessage.extInfo, SSHMessage.requestSuccess, SSHMessage.requestFailure:
            return true
        case SSHMessage.globalRequest:
            _ = try reader.readStringUTF8()
            let wantReply = try reader.readBoolean()
            if wantReply {
                try sendPacket([SSHMessage.requestFailure], deadline: nil)
            }
            return true
        case SSHMessage.channelOpen:
            _ = try reader.readStringUTF8()  // channel type
            let senderChannel = try reader.readUInt32()
            _ = try reader.readUInt32()
            _ = try reader.readUInt32()
            var writer = SSHWriter()
            writer.writeByte(SSHMessage.channelOpenFailure)
            writer.writeUInt32(senderChannel)
            writer.writeUInt32(3)  // unknown channel type
            writer.writeString("server-initiated channels are not supported")
            writer.writeString("")
            try sendPacket(writer.bytes, deadline: nil)
            return true
        case SSHMessage.channelOpenConfirmation:
            let recipient = try reader.readUInt32()
            let sender = try reader.readUInt32()
            let window = try reader.readUInt32()
            let maxPacket = try reader.readUInt32()
            guard reader.isAtEnd else {
                throw SSHError.protocolError("trailing bytes in CHANNEL_OPEN_CONFIRMATION")
            }
            channelFor(recipient)?.confirmOpen(
                remoteID: sender, initialWindow: window, maxPacket: maxPacket)
            return true
        case SSHMessage.channelOpenFailure:
            let recipient = try reader.readUInt32()
            let reason = try reader.readUInt32()
            let description = try reader.readStringUTF8()
            _ = try reader.readStringUTF8()
            channelFor(recipient)?.failOpen(
                .channelOpenFailed(reason: reason, description: description))
            return true
        case SSHMessage.channelWindowAdjust:
            let recipient = try reader.readUInt32()
            let bytes = try reader.readUInt32()
            channelFor(recipient)?.handleWindowAdjust(bytes)
            return true
        case SSHMessage.channelData:
            let recipient = try reader.readUInt32()
            let data = try reader.readString()
            guard reader.isAtEnd else {
                throw SSHError.protocolError("trailing bytes in CHANNEL_DATA")
            }
            if let channel = channelFor(recipient) {
                try channel.handleData(data)
            }
            return true
        case SSHMessage.channelExtendedData:
            let recipient = try reader.readUInt32()
            let type = try reader.readUInt32()
            let data = try reader.readString()
            guard reader.isAtEnd else {
                throw SSHError.protocolError("trailing bytes in CHANNEL_EXTENDED_DATA")
            }
            if let channel = channelFor(recipient) {
                try channel.handleExtendedData(type: type, data: data)
            }
            return true
        case SSHMessage.channelEOF:
            let recipient = try reader.readUInt32()
            channelFor(recipient)?.handleEOF()
            return true
        case SSHMessage.channelClose:
            let recipient = try reader.readUInt32()
            if let channel = channelFor(recipient) {
                if let replyTo = channel.handleCloseReceived() {
                    var writer = SSHWriter()
                    writer.writeByte(SSHMessage.channelClose)
                    writer.writeUInt32(replyTo)
                    try sendPacket(writer.bytes, deadline: nil)
                }
                removeChannel(recipient)
            }
            return true
        case SSHMessage.channelRequest:
            let recipient = try reader.readUInt32()
            let requestType = try reader.readStringUTF8()
            let wantReply = try reader.readBoolean()
            let channel = channelFor(recipient)
            switch requestType {
            case "exit-status":
                let status = try reader.readUInt32()
                channel?.handleExitStatus(status)
            case "exit-signal":
                let name = try reader.readStringUTF8()
                let coreDumped = try reader.readBoolean()
                let message = try reader.readStringUTF8()
                let language = try reader.readStringUTF8()
                channel?.handleExitSignal(
                    name: name, coreDumped: coreDumped, message: message, language: language)
            default:
                if wantReply, let replyTo = channel?.remoteIDForReplies() {
                    var writer = SSHWriter()
                    writer.writeByte(SSHMessage.channelFailure)
                    writer.writeUInt32(replyTo)
                    try sendPacket(writer.bytes, deadline: nil)
                    return true
                }
            }
            if wantReply, let replyTo = channel?.remoteIDForReplies() {
                var writer = SSHWriter()
                writer.writeByte(SSHMessage.channelSuccess)
                writer.writeUInt32(replyTo)
                try sendPacket(writer.bytes, deadline: nil)
            }
            return true
        case SSHMessage.channelSuccess, SSHMessage.channelFailure:
            let recipient = try reader.readUInt32()
            channelFor(recipient)?.handleRequestReply(
                success: message == SSHMessage.channelSuccess)
            return true
        case SSHMessage.kexInit, SSHMessage.newKeys, SSHMessage.kexECDHInit,
            SSHMessage.kexECDHReply:
            throw SSHError.protocolError("unexpected key exchange message after authentication")
        default:
            throw SSHError.protocolError("unexpected SSH message type \(message)")
        }
    }
}

private func sshRandomBytes(_ count: Int) -> [UInt8] {
    var rng = SystemRandomNumberGenerator()
    return (0..<count).map { _ in UInt8.random(in: 0...255, using: &rng) }
}

private func sshMapEstablishedError(_ error: Error) -> SSHError {
    if let error = error as? SSHError { return error }
    if let streamError = error as? SSHStreamError {
        switch streamError {
        case .timeout:
            return .timeout
        case .eof:
            return .closed
        case .io(_, let message):
            return .io(message)
        }
    }
    return .io(String(describing: error))
}

private func sshRunBlocking<T>(_ body: @escaping () throws -> T) async throws -> T {
    try await withCheckedThrowingContinuation { continuation in
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                continuation.resume(returning: try body())
            } catch {
                continuation.resume(throwing: error)
            }
        }
    }
}

/// An authenticated SSH connection to one host.
public final class SshConnection: @unchecked Sendable {
    let core: SSHConnectionCore

    init(core: SSHConnectionCore) {
        self.core = core
    }

    deinit {
        core.shutdown()
    }

    /// Remote SSH identification string after version exchange.
    public var serverVersion: String { core.serverVersion }

    /// Session identifier (first exchange hash).
    public var sessionID: [UInt8] { core.sessionID }

    /// Signature algorithms advertised by the server via `server-sig-algs`.
    public var serverSignatureAlgorithms: [String] { core.serverSignatureAlgorithms }

    /// True once the connection is closed.
    public var isClosed: Bool { core.isClosed }

    /// Typed reason the connection closed, if it has closed (e.g. `.timeout`
    /// after unanswered keepalives).
    public var closeError: SSHError? { core.closeReason }

    /// Number of completed key re-exchanges after the initial handshake.
    public var rekeyCount: UInt64 { core.rekeyCount }

    /// Requests a client-initiated key re-exchange without waiting.
    public func requestRekey() {
        core.requestRekey()
    }

    /// Performs a client-initiated key re-exchange and waits for its
    /// completion (or `timeout` / connection close).
    public func rekeySync(timeout: Duration = .seconds(10)) throws {
        let deadline = SSHDeadline(timeout: timeout)
        try core.rekeyAndWait(deadline: deadline)
    }

    /// Async variant of `rekeySync`.
    public func rekey(timeout: Duration = .seconds(10)) async throws {
        try await sshRunBlocking {
            try self.rekeySync(timeout: timeout)
        }
    }

    /// Connects and authenticates according to `config` without blocking the
    /// caller's cooperative executor.
    public static func connect(_ config: ConnectionConfig) async throws -> SshConnection {
        try await withCheckedThrowingContinuation { continuation in
            Thread.detachNewThread {
                do {
                    continuation.resume(returning: try connectSync(config))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// Synchronous connect: TCP + handshake + public-key auth under one
    /// deadline (`config.connectTimeout`).
    public static func connectSync(_ config: ConnectionConfig) throws -> SshConnection {
        let deadline = SSHDeadline(timeout: config.connectTimeout)
        let stream = try SSHSocketStream.connect(
            host: config.host, port: config.port, deadline: deadline)
        let codec = SSHPacketCodec()
        do {
            let handshake = try sshPerformHandshake(
                stream: stream, codec: codec, config: config, deadline: deadline)
            let core = SSHConnectionCore(
                stream: stream, codec: codec, config: config, handshake: handshake)
            let connection = SshConnection(core: core)
            core.startReader()
            return connection
        } catch {
            stream.close()
            if let error = error as? SSHError {
                throw error
            }
            if let streamError = error as? SSHStreamError {
                switch streamError {
                case .timeout:
                    throw SSHError.timeout
                case .eof:
                    throw SSHError.closed
                case .io(let code, let message):
                    throw SSHError.io("\(message) (errno \(code))")
                }
            }
            throw SSHError.io(String(describing: error))
        }
    }

    /// Opens a new session channel.
    public func openSession(timeout: Duration = .zero) async throws -> SSHChannel {
        try await sshRunBlocking {
            try self.openSessionSync(timeout: timeout)
        }
    }

    public func openSessionSync(timeout: Duration = .zero) throws -> SSHChannel {
        let deadline = SSHDeadline(timeout: timeout)
        return try core.openSession(
            deadline: deadline, operation: "SshConnection::open_session")
    }

    /// Opens a session channel and requests `exec` for `command`.
    public func openExecChannel(
        _ command: String, timeout: Duration = .zero
    ) async throws -> SSHChannel {
        try await sshRunBlocking {
            try self.openExecChannelSync(command, timeout: timeout)
        }
    }

    public func openExecChannelSync(
        _ command: String, timeout: Duration = .zero
    ) throws -> SSHChannel {
        let deadline = SSHDeadline(timeout: timeout)
        return try core.openExecChannel(
            command: command, deadline: deadline, operation: "SshConnection::exec")
    }

    /// Runs `command` and collects stdout/stderr/exit status.
    public func exec(_ command: String, limits: ExecLimits = .default) async throws
        -> CommandOutput
    {
        try await sshRunBlocking {
            try self.execSync(command, limits: limits)
        }
    }

    public func execSync(_ command: String, limits: ExecLimits = .default) throws
        -> CommandOutput
    {
        try execInternal(command: command, limits: limits, collectOutput: true) { _, _ in }
    }

    /// Runs `command` and delivers each chunk to `sink` instead of buffering
    /// stdout/stderr (returned output carries only the exit status).
    public func execStreaming(
        _ command: String, limits: ExecLimits = .default,
        sink: @escaping (ExecStream, [UInt8]) -> Void
    ) async throws -> CommandOutput {
        try await sshRunBlocking {
            try self.execStreamingSync(command, limits: limits) { stream, data in
                sink(stream, data)
            }
        }
    }

    public func execStreamingSync(
        _ command: String, limits: ExecLimits = .default,
        sink: (ExecStream, [UInt8]) throws -> Void
    ) throws -> CommandOutput {
        try execInternal(command: command, limits: limits, collectOutput: false, sink: sink)
    }

    private func execInternal(
        command: String, limits: ExecLimits, collectOutput: Bool,
        sink: (ExecStream, [UInt8]) throws -> Void
    ) throws -> CommandOutput {
        let deadline = SSHDeadline(timeout: limits.timeout)
        let channel = try core.openExecChannel(
            command: command, deadline: deadline, operation: "SshConnection::exec")
        var output = CommandOutput(status: nil, stdout: [], stderr: [])
        var seenStdout = 0
        var seenStderr = 0
        while true {
            let event: SSHChannelEvent?
            do {
                event = try channel.nextEvent(
                    deadline: deadline, operation: "SshConnection::exec")
            } catch {
                channel.abort()
                throw error
            }
            guard let event else { break }
            switch event {
            case .data(let data):
                seenStdout += data.count
                if limits.maxStdoutBytes > 0, seenStdout > limits.maxStdoutBytes {
                    channel.abort()
                    throw SSHError.outputTooLarge(
                        command: command, stream: "stdout", limit: limits.maxStdoutBytes)
                }
                if collectOutput {
                    output.stdout.append(contentsOf: data)
                } else {
                    do {
                        try sink(.stdout, data)
                    } catch {
                        channel.abort()
                        throw error
                    }
                }
            case .extendedData(_, let data):
                seenStderr += data.count
                if limits.maxStderrBytes > 0, seenStderr > limits.maxStderrBytes {
                    channel.abort()
                    throw SSHError.outputTooLarge(
                        command: command, stream: "stderr", limit: limits.maxStderrBytes)
                }
                if collectOutput {
                    output.stderr.append(contentsOf: data)
                } else {
                    do {
                        try sink(.stderr, data)
                    } catch {
                        channel.abort()
                        throw error
                    }
                }
            case .exitStatus(let status):
                output.status = status
            case .closed:
                if output.status == nil, case .timeout? = core.closeReason {
                    throw SSHError.timeout
                }
                return output
            default:
                break
            }
        }
        return output
    }

    /// Runs `command` and converts a non-zero (or missing) exit status into
    /// `SSHError.remoteCommand`.
    public func execChecked(_ command: String, limits: ExecLimits = .default) async throws
        -> CommandOutput
    {
        try await sshRunBlocking {
            try self.execCheckedSync(command, limits: limits)
        }
    }

    public func execCheckedSync(_ command: String, limits: ExecLimits = .default) throws
        -> CommandOutput
    {
        let output = try execSync(command, limits: limits)
        if output.status == 0 {
            return output
        }
        throw SSHError.remoteCommand(
            command: command, status: output.status, stderr: output.stderrStr)
    }

    /// Uploads `bytes` to `remotePath` atomically (tmp file, then chmod 755
    /// and rename) using an exec channel; no SFTP subsystem is required.
    public func upload(
        _ remotePath: String, bytes: [UInt8], limits: ExecLimits = .default
    ) async throws {
        try await sshRunBlocking {
            try self.uploadSync(remotePath, bytes: bytes, limits: limits)
        }
    }

    public func uploadSync(
        _ remotePath: String, bytes: [UInt8], limits: ExecLimits = .default
    ) throws {
        let tmpPath = "\(remotePath).tmp"
        let parent = sshRemoteParentDir(remotePath)
        let writeCommand =
            "mkdir -p \(sshShellQuote(parent)) && cat > \(sshShellQuote(tmpPath))"
        let deadline = SSHDeadline(timeout: limits.timeout)
        let channel = try core.openExecChannel(
            command: writeCommand, deadline: deadline, operation: "SshConnection::upload")
        do {
            if !bytes.isEmpty {
                try channel.sendData(
                    bytes, deadline: deadline, operation: "SshConnection::upload")
            }
            try channel.sendEOF(
                deadline: deadline, operation: "SshConnection::upload")
        } catch {
            channel.abort()
            throw error
        }
        let maxStderr = 64 * 1024
        var status: UInt32?
        var stderrTail: [UInt8] = []
        drain: while true {
            let event: SSHChannelEvent?
            do {
                event = try channel.nextEvent(
                    deadline: deadline, operation: "SshConnection::upload")
            } catch {
                channel.abort()
                throw error
            }
            guard let event else { break }
            switch event {
            case .exitStatus(let exitStatus):
                status = exitStatus
                break drain
            case .extendedData(_, let data):
                if data.count >= maxStderr {
                    stderrTail = Array(data.suffix(maxStderr))
                } else {
                    stderrTail.append(contentsOf: data)
                    if stderrTail.count > maxStderr {
                        stderrTail.removeFirst(stderrTail.count - maxStderr)
                    }
                }
            case .closed:
                break drain
            default:
                break
            }
        }
        // Best-effort teardown, bounded so a wedged peer cannot hang upload.
        channel.close(timeout: .seconds(5))
        if status != 0 {
            throw SSHError.remoteCommand(
                command: writeCommand, status: status,
                stderr: String(decoding: stderrTail, as: UTF8.self))
        }
        let installCommand =
            "chmod 755 \(sshShellQuote(tmpPath)) && mv \(sshShellQuote(tmpPath)) \(sshShellQuote(remotePath))"
        _ = try execCheckedSync(installCommand, limits: limits)
    }

    /// Disconnects gracefully (best effort, bounded by `timeout`).
    public func disconnect(timeout: Duration = SSHDefaults.closeTimeout) async {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                self.core.close(timeout: timeout)
                continuation.resume()
            }
        }
    }

    public func disconnectSync(timeout: Duration = SSHDefaults.closeTimeout) {
        core.close(timeout: timeout)
    }
}
