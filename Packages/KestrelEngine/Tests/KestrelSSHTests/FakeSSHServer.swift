import CryptoKit
// In-process fake SSH-2 server for tests. Implements just enough of a host to
// exercise the client end-to-end over local TCP: version exchange, KEXINIT,
// X25519 KEX, host-key signatures (Ed25519/ECDSA/RSA), AES-GCM packets,
// EXT_INFO, public-key auth verification, channel open/exec/data/EOF/close,
// and a set of probe commands mirroring core/crates/remote/src/client/tests.rs.
import Foundation
import Security

@testable import KestrelSSH

// MARK: - Host keys

enum FakeHostKey {
    case ed25519(Curve25519.Signing.PrivateKey)
    case ecdsaP256(P256.Signing.PrivateKey)
    case ecdsaP384(P384.Signing.PrivateKey)
    case ecdsaP521(P521.Signing.PrivateKey)
    case rsa(SecKey, SSHHostKey)

    static func defaultEd25519() -> FakeHostKey {
        .ed25519(Curve25519.Signing.PrivateKey())
    }

    static func rsa2048() throws -> FakeHostKey {
        let attributes: [CFString: Any] = [
            kSecAttrKeyType: kSecAttrKeyTypeRSA,
            kSecAttrKeySizeInBits: 2048,
        ]
        var error: Unmanaged<CFError>?
        guard
            let privateKey = SecKeyCreateRandomKey(attributes as CFDictionary, &error)
        else {
            throw NSError(
                domain: "FakeSSHServer", code: 1,
                userInfo: [
                    NSLocalizedDescriptionKey:
                        "SecKeyCreateRandomKey failed: \(error?.takeRetainedValue() as Error? as Any)"
                ])
        }
        guard let publicKey = SecKeyCopyPublicKey(privateKey),
            let der = SecKeyCopyExternalRepresentation(publicKey, &error) as Data?
        else {
            throw NSError(
                domain: "FakeSSHServer", code: 2,
                userInfo: [NSLocalizedDescriptionKey: "RSA public key export failed"])
        }
        let (modulus, exponent) = try parseRSAPublicKeyDER(Array(der))
        let hostKey = try SSHHostKey(rsaExponent: exponent, modulus: modulus)
        return .rsa(privateKey, hostKey)
    }

    var algorithm: String {
        switch self {
        case .ed25519: return "ssh-ed25519"
        case .ecdsaP256: return SSHECDSACurve.nistp256.algorithmName
        case .ecdsaP384: return SSHECDSACurve.nistp384.algorithmName
        case .ecdsaP521: return SSHECDSACurve.nistp521.algorithmName
        case .rsa(_, let key):
            return key.canonicalAlgorithm == "ssh-rsa" ? "rsa-sha2-256" : key.algorithm
        }
    }

    var blob: [UInt8] {
        switch self {
        case .ed25519(let key):
            var writer = SSHWriter()
            writer.writeString("ssh-ed25519")
            writer.writeString(Array(key.publicKey.rawRepresentation))
            return writer.bytes
        case .ecdsaP256(let key):
            return ecdsaBlob(
                curve: .nistp256, point: Array(key.publicKey.x963Representation))
        case .ecdsaP384(let key):
            return ecdsaBlob(
                curve: .nistp384, point: Array(key.publicKey.x963Representation))
        case .ecdsaP521(let key):
            return ecdsaBlob(
                curve: .nistp521, point: Array(key.publicKey.x963Representation))
        case .rsa(_, let hostKey):
            return hostKey.blob
        }
    }

    var hostKeyFingerprint: String {
        (try? SSHHostKey(blob: blob).fingerprint) ?? ""
    }

    private func ecdsaBlob(curve: SSHECDSACurve, point: [UInt8]) -> [UInt8] {
        var writer = SSHWriter()
        writer.writeString(curve.algorithmName)
        writer.writeString(curve.rawValue)
        writer.writeString(point)
        return writer.bytes
    }

    /// Produces an SSH signature blob (string algorithm + string signature).
    func sign(_ data: [UInt8]) -> [UInt8] {
        var writer = SSHWriter()
        switch self {
        case .ed25519(let key):
            let sig = try! key.signature(for: Data(data))
            writer.writeString("ssh-ed25519")
            writer.writeString(Array(sig))
        case .ecdsaP256(let key):
            let sig = try! key.signature(for: Data(data)).rawRepresentation
            writer.writeString(SSHECDSACurve.nistp256.algorithmName)
            writer.writeString(ecdsaSignatureBody(Array(sig), width: 32))
        case .ecdsaP384(let key):
            let sig = try! key.signature(for: Data(data)).rawRepresentation
            writer.writeString(SSHECDSACurve.nistp384.algorithmName)
            writer.writeString(ecdsaSignatureBody(Array(sig), width: 48))
        case .ecdsaP521(let key):
            let sig = try! key.signature(for: Data(data)).rawRepresentation
            writer.writeString(SSHECDSACurve.nistp521.algorithmName)
            writer.writeString(ecdsaSignatureBody(Array(sig), width: 66))
        case .rsa(let key, _):
            var error: Unmanaged<CFError>?
            let signature =
                SecKeyCreateSignature(
                    key, .rsaSignatureMessagePKCS1v15SHA256, Data(data) as CFData, &error) as Data?
            writer.writeString("rsa-sha2-256")
            writer.writeString(Array(signature ?? Data()))
        }
        return writer.bytes
    }

    private func ecdsaSignatureBody(_ raw: [UInt8], width: Int) -> [UInt8] {
        var inner = SSHWriter()
        inner.writeMPInt(Array(raw[0..<width]))
        inner.writeMPInt(Array(raw[width...]))
        return inner.bytes
    }
}

private func parseRSAPublicKeyDER(_ der: [UInt8]) throws -> (modulus: [UInt8], exponent: [UInt8]) {
    var offset = 0
    func readByte() throws -> UInt8 {
        guard offset < der.count else {
            throw NSError(domain: "FakeSSHServer", code: 3, userInfo: nil)
        }
        defer { offset += 1 }
        return der[offset]
    }
    func readLength() throws -> Int {
        let first = try readByte()
        if first & 0x80 == 0 { return Int(first) }
        let count = Int(first & 0x7F)
        var value = 0
        for _ in 0..<count {
            value = (value << 8) | Int(try readByte())
        }
        return value
    }
    func readInteger() throws -> [UInt8] {
        guard try readByte() == 0x02 else {
            throw NSError(domain: "FakeSSHServer", code: 4, userInfo: nil)
        }
        let length = try readLength()
        guard offset + length <= der.count else {
            throw NSError(domain: "FakeSSHServer", code: 5, userInfo: nil)
        }
        var value = Array(der[offset..<(offset + length)])
        offset += length
        while value.count > 1 && value.first == 0 { value.removeFirst() }
        return value
    }
    guard try readByte() == 0x30 else {
        throw NSError(domain: "FakeSSHServer", code: 6, userInfo: nil)
    }
    _ = try readLength()
    let modulus = try readInteger()
    let exponent = try readInteger()
    return (modulus, exponent)
}

// MARK: - Shared state

final class FakeSSHState: @unchecked Sendable {
    let condition = NSCondition()
    var acceptAuth = true
    var hangAuth = false
    var uname = "Linux x86_64\n"
    var home = "/home/testuser"
    var installedVersion: String?
    var hangUname = false
    var hangExec = false
    var chattyStdout: [UInt8] = []
    var chattyStderr: [UInt8] = []
    var uploadStderr: [UInt8] = []
    var uploadExitStatus: UInt32 = 0
    var daemonStartupFailure: (stderr: String, status: UInt32)?
    var ignoreChannelClose = false
    var serverVersion = "SSH-2.0-FakeSSH_1.0"
    var serverSignatureAlgorithms: String? =
        "ssh-ed25519,ecdsa-sha2-nistp256,ecdsa-sha2-nistp384,ecdsa-sha2-nistp521,rsa-sha2-512,rsa-sha2-256"
    var uploaded: [UInt8] = []
    var commands: [String] = []
    var lastAuthUsername: String?
    var lastAuthAlgorithm: String?
    var authAttempts = 0
    var keepaliveRequests = 0
    var dropKeepalives = false
    var initiateRekey = false
    var holdRekey = false
    var rekeyHeld = false
    var releaseRekey = false
    var kexCount = 0
    var rekeyDuplicateKexInit: String?
    var derivedClientKeys: [String] = []
    var errors: [String] = []
    var stop = false
    var clientFDs: [Int32] = []

    func snapshot<T>(_ body: (FakeSSHState) -> T) -> T {
        condition.lock()
        defer { condition.unlock() }
        return body(self)
    }

    func update(_ body: (FakeSSHState) -> Void) {
        condition.lock()
        body(self)
        condition.broadcast()
        condition.unlock()
    }

    func recordError(_ message: String) {
        update { $0.errors.append(message) }
    }

    func releaseRekeyHold() {
        condition.lock()
        releaseRekey = true
        condition.broadcast()
        condition.unlock()
    }

    @discardableResult
    func waitUntil(timeout: TimeInterval, _ predicate: (FakeSSHState) -> Bool) -> Bool {
        condition.lock()
        let deadline = Date(timeIntervalSinceNow: timeout)
        var satisfied = false
        while true {
            if predicate(self) {
                satisfied = true
                break
            }
            if Date() >= deadline { break }
            _ = condition.wait(until: deadline)
        }
        condition.unlock()
        return satisfied
    }
}

// MARK: - Server

final class FakeSSHServer: @unchecked Sendable {
    let state: FakeSSHState
    let hostKey: FakeHostKey
    let cipher: SSHCipherSuite
    let port: UInt16
    private var listeningFD: Int32
    private let fdLock = NSLock()

    init(
        hostKey: FakeHostKey = .defaultEd25519(),
        cipher: SSHCipherSuite = .aes128GCM,
        configure: (FakeSSHState) -> Void = { _ in }
    ) throws {
        self.hostKey = hostKey
        self.cipher = cipher
        let state = FakeSSHState()
        configure(state)
        self.state = state

        let descriptor = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else {
            throw NSError(
                domain: "FakeSSHServer", code: Int(errno),
                userInfo: [
                    NSLocalizedDescriptionKey: "socket failed: \(String(cString: strerror(errno)))"
                ])
        }
        var reuse: Int32 = 1
        _ = setsockopt(
            descriptor, SOL_SOCKET, SO_REUSEADDR, &reuse,
            socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0
        address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let bindResult = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0 else {
            let code = errno
            Darwin.close(descriptor)
            throw NSError(
                domain: "FakeSSHServer", code: Int(code),
                userInfo: [
                    NSLocalizedDescriptionKey: "bind failed: \(String(cString: strerror(code)))"
                ])
        }
        guard Darwin.listen(descriptor, 16) == 0 else {
            let code = errno
            Darwin.close(descriptor)
            throw NSError(
                domain: "FakeSSHServer", code: Int(code),
                userInfo: [
                    NSLocalizedDescriptionKey: "listen failed: \(String(cString: strerror(code)))"
                ])
        }
        var bound = sockaddr_in()
        var boundLength = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameResult = withUnsafeMutablePointer(to: &bound) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(descriptor, $0, &boundLength)
            }
        }
        guard nameResult == 0 else {
            Darwin.close(descriptor)
            throw NSError(
                domain: "FakeSSHServer", code: Int(errno),
                userInfo: [NSLocalizedDescriptionKey: "getsockname failed"])
        }
        self.port = UInt16(bigEndian: bound.sin_port)
        self.listeningFD = descriptor
        let thread = Thread { [weak self] in
            self?.acceptLoop(listener: descriptor)
        }
        thread.name = "FakeSSHAccept"
        thread.start()
    }

    deinit {
        stop()
    }

    func stop() {
        state.condition.lock()
        if state.stop {
            state.condition.unlock()
            return
        }
        state.stop = true
        let fds = state.clientFDs
        state.clientFDs.removeAll()
        state.condition.unlock()
        for fd in fds {
            _ = Darwin.shutdown(fd, SHUT_RDWR)
        }
        fdLock.lock()
        if listeningFD >= 0 {
            _ = Darwin.shutdown(listeningFD, SHUT_RDWR)
            _ = Darwin.close(listeningFD)
            listeningFD = -1
        }
        fdLock.unlock()
    }

    private func acceptLoop(listener: Int32) {
        while true {
            var clientAddress = sockaddr_storage()
            var addressLength = socklen_t(MemoryLayout<sockaddr_storage>.size)
            let clientFD = withUnsafeMutablePointer(to: &clientAddress) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.accept(listener, $0, &addressLength)
                }
            }
            if clientFD < 0 {
                let code = errno
                if code == EINTR { continue }
                let stopped = state.snapshot { $0.stop }
                if stopped { return }
                return
            }
            var noSigPipe: Int32 = 1
            _ = setsockopt(
                clientFD, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe,
                socklen_t(MemoryLayout<Int32>.size))
            state.update { $0.clientFDs.append(clientFD) }
            Thread.detachNewThread { [weak self] in
                guard let self else {
                    Darwin.close(clientFD)
                    return
                }
                self.handleClient(fd: clientFD)
            }
        }
    }

    private func handleClient(fd: Int32) {
        let stream = SSHSocketStream(fd: fd)
        defer {
            stream.close()
            state.update { state in
                state.clientFDs.removeAll { $0 == fd }
            }
        }
        let connection = FakeServerConnection(
            stream: stream, state: state, hostKey: hostKey, cipher: cipher)
        connection.run()
    }
}

// MARK: - Per-connection server protocol

private final class FakeServerConnection {
    enum Mode {
        case none
        case upload
        case echo
        case daemon
    }

    final class Channel {
        let clientID: UInt32
        let serverID: UInt32
        var mode: Mode = .none
        var remoteWindow: UInt32
        var remoteMaxPacket: UInt32
        var sentClose = false

        init(clientID: UInt32, serverID: UInt32, remoteWindow: UInt32, remoteMaxPacket: UInt32) {
            self.clientID = clientID
            self.serverID = serverID
            self.remoteWindow = remoteWindow
            self.remoteMaxPacket = remoteMaxPacket
        }
    }

    let stream: SSHSocketStream
    let state: FakeSSHState
    let hostKey: FakeHostKey
    let cipher: SSHCipherSuite
    let codec = SSHPacketCodec()
    let deadline = SSHDeadline(timeout: .seconds(20))
    var sessionID: [UInt8] = []
    var channels: [UInt32: Channel] = [:]
    var nextServerChannelID: UInt32 = 0
    let serverVersion: String
    var clientVersion = ""

    init(
        stream: SSHSocketStream, state: FakeSSHState, hostKey: FakeHostKey,
        cipher: SSHCipherSuite
    ) {
        self.stream = stream
        self.state = state
        self.hostKey = hostKey
        self.cipher = cipher
        self.serverVersion = state.snapshot { $0.serverVersion }
    }

    func run() {
        do {
            try handshake()
            try serveSession()
        } catch {
            state.recordError(String(describing: error))
        }
    }

    private func writePacket(_ payload: [UInt8]) throws {
        try codec.writePacket(payload, to: stream, deadline: deadline)
    }

    private func readPacket() throws -> [UInt8] {
        try codec.readPacket(from: stream, deadline: deadline)
    }

    private static func serverDerive(
        letter: UInt8, length: Int, mpintEncodedK: [UInt8], exchangeHash: [UInt8],
        sessionID: [UInt8]
    ) -> [UInt8] {
        guard length > 0 else { return [] }
        var output: [UInt8] = []
        var block = Array(
            SHA256.hash(
                data: Data(mpintEncodedK + exchangeHash + [letter] + sessionID)))
        output.append(contentsOf: block)
        while output.count < length {
            block = Array(
                SHA256.hash(data: Data(mpintEncodedK + exchangeHash + output)))
            output.append(contentsOf: block)
        }
        return Array(output.prefix(length))
    }

    /// Runs one server-side curve25519 KEX. Handles initial handshake,
    /// client-initiated rekey (`serverInitiated == false` with the already
    /// read client KEXINIT), and server-initiated rekey. Sequence numbers
    /// stay in the single codec and rekey derivations reuse the original
    /// session identifier.
    private func performServerKex(
        serverInitiated: Bool, preloadedClientKex: [UInt8]? = nil
    ) throws {
        let serverKexInit = SSHKexInit(
            cookie: [UInt8](repeating: serverInitiated ? 0x42 : 0x43, count: 16),
            kexAlgorithms: ["curve25519-sha256"],
            hostKeyAlgorithms: [hostKey.algorithm],
            encryptionClientToServer: [cipher.rawValue],
            encryptionServerToClient: [cipher.rawValue],
            macClientToServer: ["hmac-sha2-256"],
            macServerToClient: ["hmac-sha2-256"],
            compressionClientToServer: ["none"],
            compressionServerToClient: ["none"],
            languagesClientToServer: [],
            languagesServerToClient: [],
            firstKexPacketFollows: false,
            reserved: 0
        )
        let serverKexInitPayload = serverKexInit.payload()
        if serverInitiated {
            try writePacket(serverKexInitPayload)
        }
        let clientKexInitPayload: [UInt8]
        if let preloadedClientKex {
            clientKexInitPayload = preloadedClientKex
        } else {
            let payload = try readPacket()
            guard payload.first == SSHMessage.kexInit else {
                throw NSError(domain: "FakeSSHServer", code: 11, userInfo: nil)
            }
            clientKexInitPayload = payload
        }
        if !serverInitiated {
            try writePacket(serverKexInitPayload)
        }
        let clientKexInit = try SSHKexInit.parse(payload: clientKexInitPayload)
        guard clientKexInit.kexAlgorithms.contains("curve25519-sha256") else {
            throw NSError(domain: "FakeSSHServer", code: 11, userInfo: nil)
        }

        let initPayload = try readPacket()
        var initReader = SSHReader(initPayload)
        guard try initReader.readByte() == SSHMessage.kexECDHInit else {
            throw NSError(domain: "FakeSSHServer", code: 12, userInfo: nil)
        }
        let clientEphemeral = try initReader.readString()
        guard clientEphemeral.count == 32 else {
            throw NSError(domain: "FakeSSHServer", code: 13, userInfo: nil)
        }
        if !sessionID.isEmpty && state.snapshot({ $0.holdRekey }) {
            state.condition.lock()
            state.rekeyHeld = true
            state.condition.broadcast()
            let holdDeadline = Date(timeIntervalSinceNow: 15)
            while !state.releaseRekey && Date() < holdDeadline {
                _ = state.condition.wait(until: holdDeadline)
            }
            state.releaseRekey = false
            state.rekeyHeld = false
            state.condition.broadcast()
            state.condition.unlock()
        }
        if !sessionID.isEmpty, let dupMode = state.snapshot({ $0.rekeyDuplicateKexInit }) {
            state.update { $0.rekeyDuplicateKexInit = nil }
            if dupMode == "same" {
                try writePacket(serverKexInitPayload)
            } else if dupMode == "conflict" {
                var conflicting = serverKexInit
                conflicting.cookie = [UInt8](repeating: 0x77, count: 16)
                try writePacket(conflicting.payload())
            }
        }
        let serverEphemeralKey = Curve25519.KeyAgreement.PrivateKey()
        let serverEphemeral = Array(serverEphemeralKey.publicKey.rawRepresentation)
        let clientPublicKey = try Curve25519.KeyAgreement.PublicKey(
            rawRepresentation: Data(clientEphemeral))
        let shared = try serverEphemeralKey.sharedSecretFromKeyAgreement(with: clientPublicKey)
        let sharedRaw = shared.withUnsafeBytes { Array($0) }
        var hashWriter = SSHWriter()
        hashWriter.writeString(clientVersion)
        hashWriter.writeString(serverVersion)
        hashWriter.writeString(clientKexInitPayload)
        hashWriter.writeString(serverKexInitPayload)
        hashWriter.writeString(hostKey.blob)
        hashWriter.writeString(clientEphemeral)
        hashWriter.writeString(serverEphemeral)
        hashWriter.writeMPInt(sharedRaw)
        let exchangeHash = Array(SHA256.hash(data: Data(hashWriter.bytes)))
        if sessionID.isEmpty {
            sessionID = exchangeHash
        }
        let signatureBlob = hostKey.sign(exchangeHash)
        var reply = SSHWriter()
        reply.writeByte(SSHMessage.kexECDHReply)
        reply.writeString(hostKey.blob)
        reply.writeString(serverEphemeral)
        reply.writeString(signatureBlob)
        try writePacket(reply.bytes)

        let mpintEncodedK = SSHWriter.mpintEncoded(sharedRaw)
        let ivC2S = Self.serverDerive(
            letter: UInt8(ascii: "A"), length: cipher.ivLength, mpintEncodedK: mpintEncodedK,
            exchangeHash: exchangeHash, sessionID: sessionID)
        let ivS2C = Self.serverDerive(
            letter: UInt8(ascii: "B"), length: cipher.ivLength, mpintEncodedK: mpintEncodedK,
            exchangeHash: exchangeHash, sessionID: sessionID)
        let keyC2S = Self.serverDerive(
            letter: UInt8(ascii: "C"), length: cipher.keyLength, mpintEncodedK: mpintEncodedK,
            exchangeHash: exchangeHash, sessionID: sessionID)
        let keyS2C = Self.serverDerive(
            letter: UInt8(ascii: "D"), length: cipher.keyLength, mpintEncodedK: mpintEncodedK,
            exchangeHash: exchangeHash, sessionID: sessionID)
        try writePacket([SSHMessage.newKeys])
        try codec.installSendCipher(suite: cipher, key: keyS2C, iv: ivS2C)
        let clientNewKeys = try readPacket()
        guard clientNewKeys == [SSHMessage.newKeys] else {
            throw NSError(domain: "FakeSSHServer", code: 14, userInfo: nil)
        }
        try codec.installReceiveCipher(suite: cipher, key: keyC2S, iv: ivC2S)
        let keyHex = keyC2S.map { String(format: "%02x", $0) }.joined()
        state.update {
            $0.kexCount += 1
            $0.derivedClientKeys.append(keyHex)
        }
    }

    private func handshake() throws {
        // Version exchange.
        try stream.writeAll(Array("\(serverVersion)\r\n".utf8), deadline: deadline)
        let rawClientVersion = try stream.readLine(maxLength: 512, deadline: deadline)
        var clientVersionBytes = rawClientVersion
        if clientVersionBytes.last == 0x0A { clientVersionBytes.removeLast() }
        if clientVersionBytes.last == 0x0D { clientVersionBytes.removeLast() }
        guard let clientVersion = String(bytes: clientVersionBytes, encoding: .utf8),
            clientVersion.hasPrefix("SSH-2.0-")
        else {
            throw NSError(domain: "FakeSSHServer", code: 10, userInfo: nil)
        }
        self.clientVersion = clientVersion

        // Initial KEXINIT exchange and curve25519 KEX.
        try performServerKex(serverInitiated: true)

        // EXT_INFO: advertise server-sig-algs like OpenSSH does.
        if let sigAlgs = state.snapshot({ $0.serverSignatureAlgorithms }) {
            var extInfo = SSHWriter()
            extInfo.writeByte(SSHMessage.extInfo)
            extInfo.writeUInt32(1)
            extInfo.writeString("server-sig-algs")
            extInfo.writeString(sigAlgs)
            try writePacket(extInfo.bytes)
        }

        // Service request.
        let serviceRequest = try readPacket()
        var serviceReader = SSHReader(serviceRequest)
        guard try serviceReader.readByte() == SSHMessage.serviceRequest else {
            throw NSError(domain: "FakeSSHServer", code: 15, userInfo: nil)
        }
        let serviceName = try serviceReader.readStringUTF8()
        guard serviceName == "ssh-userauth" else {
            throw NSError(domain: "FakeSSHServer", code: 16, userInfo: nil)
        }
        var serviceAccept = SSHWriter()
        serviceAccept.writeByte(SSHMessage.serviceAccept)
        serviceAccept.writeString("ssh-userauth")
        try writePacket(serviceAccept.bytes)

        // Public-key authentication.
        while true {
            let payload = try readPacket()
            var reader = SSHReader(payload)
            guard try reader.readByte() == SSHMessage.userauthRequest else {
                throw NSError(domain: "FakeSSHServer", code: 17, userInfo: nil)
            }
            let username = try reader.readStringUTF8()
            let service = try reader.readStringUTF8()
            let method = try reader.readStringUTF8()
            var verified = false
            if method == "publickey" {
                let hasSignature = try reader.readBoolean()
                let algorithm = try reader.readStringUTF8()
                let publicKeyBlob = try reader.readString()
                var signatureBlob: [UInt8] = []
                if hasSignature {
                    signatureBlob = try reader.readString()
                }
                state.update { state in
                    state.authAttempts += 1
                    state.lastAuthUsername = username
                    state.lastAuthAlgorithm = algorithm
                }
                if hasSignature {
                    var signedData = SSHWriter()
                    signedData.writeString(sessionID)
                    signedData.writeByte(SSHMessage.userauthRequest)
                    signedData.writeString(username)
                    signedData.writeString(service)
                    signedData.writeString("publickey")
                    signedData.writeBoolean(true)
                    signedData.writeString(algorithm)
                    signedData.writeString(publicKeyBlob)
                    verified = verifyClientSignature(
                        publicKeyBlob: publicKeyBlob, algorithm: algorithm,
                        signatureBlob: signatureBlob, signedData: signedData.bytes)
                }
            }
            let hang = state.snapshot { $0.hangAuth }
            if hang {
                continue
            }
            let accept = state.snapshot { $0.acceptAuth }
            if method == "publickey" && accept && verified {
                try writePacket([SSHMessage.userauthSuccess])
                return
            }
            var failure = SSHWriter()
            failure.writeByte(SSHMessage.userauthFailure)
            failure.writeNameList(["publickey"])
            failure.writeBoolean(false)
            try writePacket(failure.bytes)
        }
    }

    private func verifyClientSignature(
        publicKeyBlob: [UInt8], algorithm: String, signatureBlob: [UInt8],
        signedData: [UInt8]
    ) -> Bool {
        var keyReader = SSHReader(publicKeyBlob)
        var sigReader = SSHReader(signatureBlob)
        guard let keyType = try? keyReader.readStringUTF8(),
            let signatureAlgorithm = try? sigReader.readStringUTF8(),
            let signature = try? sigReader.readString(),
            signatureAlgorithm == algorithm
        else { return false }
        let message = Data(signedData)
        switch keyType {
        case "ssh-ed25519":
            guard algorithm == "ssh-ed25519", let key = try? keyReader.readString(),
                key.count == 32, signature.count == 64,
                let publicKey = try? Curve25519.Signing.PublicKey(
                    rawRepresentation: Data(key))
            else { return false }
            return publicKey.isValidSignature(Data(signature), for: message)
        case "ecdsa-sha2-nistp256", "ecdsa-sha2-nistp384", "ecdsa-sha2-nistp521":
            let curveName = keyType.replacingOccurrences(of: "ecdsa-sha2-", with: "")
            guard let curve = SSHECDSACurve(rawValue: curveName),
                algorithm == curve.algorithmName,
                let namedCurve = try? keyReader.readStringUTF8(),
                namedCurve == curve.rawValue,
                let point = try? keyReader.readString(),
                point.count == curve.publicPointSize
            else { return false }
            var inner = SSHReader(signature)
            guard let r = try? inner.readMPInt(), let s = try? inner.readMPInt(),
                inner.isAtEnd
            else { return false }
            func fixed(_ value: [UInt8]) -> [UInt8]? {
                if value.count > curve.coordinateSize { return nil }
                return [UInt8](repeating: 0, count: curve.coordinateSize - value.count) + value
            }
            guard let rFixed = fixed(r), let sFixed = fixed(s) else { return false }
            let rawSignature = Data(rFixed + sFixed)
            switch curve {
            case .nistp256:
                guard
                    let key = try? P256.Signing.PublicKey(x963Representation: Data(point)),
                    let sig = try? P256.Signing.ECDSASignature(rawRepresentation: rawSignature)
                else { return false }
                return key.isValidSignature(sig, for: message)
            case .nistp384:
                guard
                    let key = try? P384.Signing.PublicKey(x963Representation: Data(point)),
                    let sig = try? P384.Signing.ECDSASignature(rawRepresentation: rawSignature)
                else { return false }
                return key.isValidSignature(sig, for: message)
            case .nistp521:
                guard
                    let key = try? P521.Signing.PublicKey(x963Representation: Data(point)),
                    let sig = try? P521.Signing.ECDSASignature(rawRepresentation: rawSignature)
                else { return false }
                return key.isValidSignature(sig, for: message)
            }
        case "ssh-rsa":
            guard algorithm == "rsa-sha2-256" || algorithm == "rsa-sha2-512" else { return false }
            guard let hostKey = try? SSHHostKey(blob: publicKeyBlob) else { return false }
            return
                (try? hostKey.verifySignature(
                    signatureBlob: signatureBlob, negotiatedAlgorithm: algorithm,
                    data: signedData)) ?? false
        default:
            return false
        }
    }

    private func serveSession() throws {
        while true {
            if state.snapshot({ $0.initiateRekey }) {
                state.update { $0.initiateRekey = false }
                try performServerKex(serverInitiated: true)
                continue
            }
            let payload = try readPacket()
            guard let message = payload.first else { continue }
            if message == SSHMessage.kexInit {
                try performServerKex(serverInitiated: false, preloadedClientKex: payload)
                continue
            }
            if state.snapshot({ $0.initiateRekey }) {
                state.update { $0.initiateRekey = false }
                try performServerKex(serverInitiated: true)
            }
            var reader = SSHReader(payload)
            _ = try reader.readByte()
            switch message {
            case SSHMessage.disconnect:
                return
            case SSHMessage.ignore, SSHMessage.debug:
                continue
            case SSHMessage.globalRequest:
                let requestName = try reader.readStringUTF8()
                let wantReply = try reader.readBoolean()
                if requestName == "keepalive@openssh.com" {
                    state.update { $0.keepaliveRequests += 1 }
                }
                if wantReply && !state.snapshot({ $0.dropKeepalives }) {
                    try writePacket([SSHMessage.requestSuccess])
                }
            case SSHMessage.channelOpen:
                let type = try reader.readStringUTF8()
                let clientChannelID = try reader.readUInt32()
                let initialWindow = try reader.readUInt32()
                let maxPacket = try reader.readUInt32()
                let serverChannelID = nextServerChannelID
                nextServerChannelID &+= 1
                if type != "session" {
                    var failure = SSHWriter()
                    failure.writeByte(SSHMessage.channelOpenFailure)
                    failure.writeUInt32(clientChannelID)
                    failure.writeUInt32(3)
                    failure.writeString("only session channels are supported")
                    failure.writeString("")
                    try writePacket(failure.bytes)
                    continue
                }
                let channel = Channel(
                    clientID: clientChannelID, serverID: serverChannelID,
                    remoteWindow: initialWindow, remoteMaxPacket: maxPacket)
                channels[serverChannelID] = channel
                var confirmation = SSHWriter()
                confirmation.writeByte(SSHMessage.channelOpenConfirmation)
                confirmation.writeUInt32(clientChannelID)
                confirmation.writeUInt32(serverChannelID)
                confirmation.writeUInt32(SSHDefaults.channelWindow)
                confirmation.writeUInt32(SSHDefaults.channelMaxPacket)
                try writePacket(confirmation.bytes)
            case SSHMessage.channelWindowAdjust:
                let recipient = try reader.readUInt32()
                let bytes = try reader.readUInt32()
                if let channel = channels[recipient] {
                    channel.remoteWindow &+= bytes
                }
            case SSHMessage.channelData:
                let recipient = try reader.readUInt32()
                let data = try reader.readString()
                guard let channel = channels[recipient] else { continue }
                switch channel.mode {
                case .upload:
                    state.update { $0.uploaded.append(contentsOf: data) }
                case .echo, .daemon:
                    try sendData(channel: channel, bytes: data, chunkSize: 16 * 1024)
                case .none:
                    break
                }
            case SSHMessage.channelExtendedData:
                _ = try reader.readUInt32()
                _ = try reader.readUInt32()
                _ = try reader.readString()
            case SSHMessage.channelEOF:
                let recipient = try reader.readUInt32()
                guard let channel = channels[recipient] else { continue }
                switch channel.mode {
                case .upload:
                    let status = state.snapshot { $0.uploadExitStatus }
                    try finishChannel(channel, status: status)
                case .echo, .daemon:
                    try finishChannel(channel, status: 0)
                case .none:
                    break
                }
            case SSHMessage.channelClose:
                let recipient = try reader.readUInt32()
                guard let channel = channels.removeValue(forKey: recipient) else { continue }
                let ignore = state.snapshot { $0.ignoreChannelClose }
                if !channel.sentClose && !ignore {
                    try sendClose(channel)
                }
            case SSHMessage.channelRequest:
                let recipient = try reader.readUInt32()
                let requestType = try reader.readStringUTF8()
                let wantReply = try reader.readBoolean()
                guard let channel = channels[recipient] else {
                    continue
                }
                if requestType != "exec" {
                    if wantReply {
                        try sendChannelReply(channel, success: false)
                    }
                    continue
                }
                let command = try reader.readStringUTF8()
                state.update { $0.commands.append(command) }
                if wantReply {
                    try sendChannelReply(channel, success: true)
                }
                try handleExec(channel: channel, command: command)
            default:
                continue
            }
        }
    }

    private func sendChannelReply(_ channel: Channel, success: Bool) throws {
        var writer = SSHWriter()
        writer.writeByte(success ? SSHMessage.channelSuccess : SSHMessage.channelFailure)
        writer.writeUInt32(channel.clientID)
        try writePacket(writer.bytes)
    }

    private func sendData(
        channel: Channel, bytes: [UInt8], chunkSize: Int = 16 * 1024
    ) throws {
        var offset = 0
        let maxChunk = max(1, min(chunkSize, Int(channel.remoteMaxPacket)))
        while offset < bytes.count {
            let end = min(bytes.count, offset + maxChunk)
            let chunk = Array(bytes[offset..<end])
            var writer = SSHWriter()
            writer.writeByte(SSHMessage.channelData)
            writer.writeUInt32(channel.clientID)
            writer.writeString(chunk)
            try writePacket(writer.bytes)
            offset = end
        }
    }

    private func sendExtendedData(
        channel: Channel, type: UInt32 = 1, bytes: [UInt8], chunkSize: Int = 16 * 1024
    ) throws {
        var offset = 0
        let maxChunk = max(1, min(chunkSize, Int(channel.remoteMaxPacket)))
        while offset < bytes.count {
            let end = min(bytes.count, offset + maxChunk)
            let chunk = Array(bytes[offset..<end])
            var writer = SSHWriter()
            writer.writeByte(SSHMessage.channelExtendedData)
            writer.writeUInt32(channel.clientID)
            writer.writeUInt32(type)
            writer.writeString(chunk)
            try writePacket(writer.bytes)
            offset = end
        }
    }

    private func sendExitStatus(_ channel: Channel, status: UInt32) throws {
        var writer = SSHWriter()
        writer.writeByte(SSHMessage.channelRequest)
        writer.writeUInt32(channel.clientID)
        writer.writeString("exit-status")
        writer.writeBoolean(false)
        writer.writeUInt32(status)
        try writePacket(writer.bytes)
    }

    private func sendEOF(_ channel: Channel) throws {
        var writer = SSHWriter()
        writer.writeByte(SSHMessage.channelEOF)
        writer.writeUInt32(channel.clientID)
        try writePacket(writer.bytes)
    }

    private func sendClose(_ channel: Channel) throws {
        var writer = SSHWriter()
        writer.writeByte(SSHMessage.channelClose)
        writer.writeUInt32(channel.clientID)
        try writePacket(writer.bytes)
        channel.sentClose = true
    }

    private func finishChannel(_ channel: Channel, status: UInt32) throws {
        try sendExitStatus(channel, status: status)
        try sendEOF(channel)
        try sendClose(channel)
    }

    private func replyAndClose(
        _ channel: Channel, stdout: [UInt8]? = nil, stderr: [UInt8]? = nil,
        status: UInt32 = 0, chunkSize: Int = 16 * 1024
    ) throws {
        if let stderr, !stderr.isEmpty {
            try sendExtendedData(channel: channel, bytes: stderr, chunkSize: chunkSize)
        }
        if let stdout, !stdout.isEmpty {
            try sendData(channel: channel, bytes: stdout, chunkSize: chunkSize)
        }
        try finishChannel(channel, status: status)
    }

    private func handleExec(channel: Channel, command: String) throws {
        if command.contains("uname -sm") {
            if !state.snapshot({ $0.hangUname }) {
                let output = state.snapshot { Array($0.uname.utf8) }
                try replyAndClose(channel, stdout: output, status: 0)
            }
        } else if command.contains("printf %s") {
            let output = state.snapshot { Array($0.home.utf8) }
            try replyAndClose(channel, stdout: output, status: 0)
        } else if command.contains("--version") {
            let installed = state.snapshot { $0.installedVersion }
            if let installed {
                try replyAndClose(
                    channel, stdout: Array("kestrel-remote \(installed)\n".utf8), status: 0)
            } else {
                try replyAndClose(channel, status: 127)
            }
        } else if command.contains("--stdio") {
            if let failure = state.snapshot({ $0.daemonStartupFailure }) {
                try replyAndClose(
                    channel, stderr: Array(failure.stderr.utf8), status: failure.status)
            } else {
                channel.mode = .daemon
            }
        } else if command.contains("hang-probe") {
            if !state.snapshot({ $0.hangExec }) {
                try replyAndClose(channel, status: 0)
            }
        } else if command.contains("chatty-probe") {
            let output = state.snapshot { $0.chattyStdout }
            try replyAndClose(channel, stdout: output, status: 0, chunkSize: 16 * 1024)
        } else if command.contains("stderr-chatty") {
            let output = state.snapshot { $0.chattyStderr }
            try replyAndClose(channel, stderr: output, status: 0, chunkSize: 16 * 1024)
        } else if command.contains("split-probe") {
            try replyAndClose(
                channel, stdout: Array("split-output-data\n".utf8), status: 0, chunkSize: 3)
        } else if command.contains("both-probe") {
            try replyAndClose(
                channel, stdout: Array("out\n".utf8), stderr: Array("err\n".utf8), status: 7)
        } else if command.contains("echo-probe") {
            try replyAndClose(channel, stdout: Array("echo-ok\n".utf8), status: 0)
        } else if command.contains("cat >") {
            let stderr = state.snapshot { $0.uploadStderr }
            if !stderr.isEmpty {
                try sendExtendedData(channel: channel, bytes: stderr)
            }
            channel.mode = .upload
        } else if command.contains("stdin-probe") {
            channel.mode = .echo
        } else {
            try replyAndClose(channel, status: 0)
        }
    }
}
