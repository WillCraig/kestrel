// SSH binary packet protocol (RFC 4253 §6) with AES-GCM AEAD
// (RFC 5647 / OpenSSH aes128-gcm@openssh.com, aes256-gcm@openssh.com).
//
// The packet length field is plaintext AAD; padding_length || payload ||
// padding is encrypted and authenticated with a 16-byte tag. The 12-byte
// nonce starts as the KEX-derived IV and increments its trailing 64-bit
// invocation counter after each packet. No unencrypted ("none") cipher is
// ever offered or accepted after NEWKEYS.
import Foundation
import CryptoKit

/// Supported transport cipher suites.
public enum SSHCipherSuite: String, Equatable, Hashable, Sendable {
    case aes128GCM = "aes128-gcm@openssh.com"
    case aes256GCM = "aes256-gcm@openssh.com"

    public var keyLength: Int {
        switch self {
        case .aes128GCM: return 16
        case .aes256GCM: return 32
        }
    }
    public var ivLength: Int { 12 }
    public var blockSize: Int { 16 }
    public var tagLength: Int { 16 }
}

/// AES-GCM per-direction state (key + running invocation counter).
final class SSHAEADState {
    let suite: SSHCipherSuite
    let key: SymmetricKey
    private var iv: [UInt8]

    init(suite: SSHCipherSuite, key: [UInt8], iv: [UInt8]) throws {
        guard key.count == suite.keyLength else {
            throw SSHError.invalidArgument("cipher key has wrong length")
        }
        guard iv.count == suite.ivLength else {
            throw SSHError.invalidArgument("cipher IV has wrong length")
        }
        self.suite = suite
        self.key = SymmetricKey(data: Data(key))
        self.iv = iv
    }

    func nextNonce() throws -> AES.GCM.Nonce {
        let nonceData = Data(iv)
        // Increment the trailing 8-byte invocation counter (RFC 5647).
        var index = iv.count - 1
        while index >= 4 {
            iv[index] &+= 1
            if iv[index] != 0 { break }
            index -= 1
        }
        do {
            return try AES.GCM.Nonce(data: nonceData)
        } catch {
            throw SSHError.cryptoError("invalid AES-GCM nonce")
        }
    }
}

/// SSH binary packet framing codec.
///
/// Send-side state is guarded by a lock because channel writers call it from
/// caller threads; receive-side state is touched only by the handshake/reader
/// thread.
final class SSHPacketCodec {
    private let sendLock = NSLock()
    private var sendCipher: SSHAEADState?
    private var receiveCipher: SSHAEADState?
    private(set) var sendSequence: UInt32 = 0
    private(set) var receiveSequence: UInt32 = 0
    private let paddingSource: ((Int) -> [UInt8])?

    /// - Parameter padding: test hook supplying deterministic random padding
    ///   bytes; production passes nil for system randomness.
    init(padding: ((Int) -> [UInt8])? = nil) {
        self.paddingSource = padding
    }

    var hasSendCipher: Bool {
        sendLock.lock()
        defer { sendLock.unlock() }
        return sendCipher != nil
    }

    var hasReceiveCipher: Bool {
        receiveCipher != nil
    }

    func installSendCipher(suite: SSHCipherSuite, key: [UInt8], iv: [UInt8]) throws {
        let state = try SSHAEADState(suite: suite, key: key, iv: iv)
        sendLock.lock()
        sendCipher = state
        sendLock.unlock()
    }

    func installReceiveCipher(suite: SSHCipherSuite, key: [UInt8], iv: [UInt8]) throws {
        receiveCipher = try SSHAEADState(suite: suite, key: key, iv: iv)
    }

    /// Writes one SSH binary packet.
    func writePacket(
        _ payload: [UInt8], to stream: SSHByteStream, deadline: SSHDeadline? = nil
    ) throws {
        sendLock.lock()
        defer { sendLock.unlock() }
        let packet = try encode(payload: payload, cipher: sendCipher)
        sendSequence &+= 1
        try stream.writeAll(packet, deadline: deadline)
    }

    /// Reads one SSH binary packet, validating framing and AEAD tag.
    func readPacket(from stream: SSHByteStream, deadline: SSHDeadline? = nil) throws -> [UInt8] {
        let header = try stream.readExactly(4, deadline: deadline)
        let packetLength = UInt32(header[0]) << 24
            | UInt32(header[1]) << 16
            | UInt32(header[2]) << 8
            | UInt32(header[3])
        guard packetLength >= 1, packetLength <= UInt32(SSHDefaults.maxPacketLength) else {
            throw SSHError.protocolError("invalid SSH packet length \(packetLength)")
        }
        let payload: [UInt8]
        if let cipher = receiveCipher {
            let body = try stream.readExactly(Int(packetLength) + 16, deadline: deadline)
            let ciphertext = Data(body[0..<Int(packetLength)])
            let tag = Data(body[Int(packetLength)...])
            let nonce = try cipher.nextNonce()
            let box: AES.GCM.SealedBox
            do {
                box = try AES.GCM.SealedBox(nonce: nonce, ciphertext: ciphertext, tag: tag)
            } catch {
                throw SSHError.protocolError("malformed AEAD packet")
            }
            let plaintext: Data
            do {
                plaintext = try AES.GCM.open(
                    box, using: cipher.key, authenticating: Data(header))
            } catch {
                throw SSHError.cryptoError("SSH packet AEAD authentication failed")
            }
            guard plaintext.count == Int(packetLength) else {
                throw SSHError.protocolError("decrypted packet length mismatch")
            }
            payload = try Self.parseBody(
                Array(plaintext), blockSize: cipher.suite.blockSize)
        } else {
            let body = try stream.readExactly(Int(packetLength), deadline: deadline)
            payload = try Self.parseBody(body, blockSize: 8)
        }
        receiveSequence &+= 1
        return payload
    }

    /// Encodes a packet with the current send cipher; internal for pinned
    /// protocol vector tests. Does not touch sequence numbers.
    func encode(payload: [UInt8], cipher: SSHAEADState?) throws -> [UInt8] {
        let blockSize = cipher?.suite.blockSize ?? 8
        var paddingLength = (blockSize - ((5 + payload.count) % blockSize)) % blockSize
        if paddingLength < 4 {
            paddingLength += blockSize * ((4 - paddingLength + blockSize - 1) / blockSize)
        }
        guard paddingLength >= 4, paddingLength <= 255 else {
            throw SSHError.protocolError("SSH payload too large to pad")
        }
        let padding: [UInt8]
        if let paddingSource {
            padding = paddingSource(paddingLength)
            guard padding.count == paddingLength else {
                throw SSHError.invalidArgument("padding source returned wrong length")
            }
        } else {
            var rng = SystemRandomNumberGenerator()
            padding = (0..<paddingLength).map { _ in UInt8.random(in: 0...255, using: &rng) }
        }
        var body: [UInt8] = []
        body.reserveCapacity(1 + payload.count + paddingLength)
        body.append(UInt8(paddingLength))
        body.append(contentsOf: payload)
        body.append(contentsOf: padding)
        let lengthBytes: [UInt8] = [
            UInt8((body.count >> 24) & 0xFF),
            UInt8((body.count >> 16) & 0xFF),
            UInt8((body.count >> 8) & 0xFF),
            UInt8(body.count & 0xFF),
        ]
        guard let cipher else {
            return lengthBytes + body
        }
        let nonce = try cipher.nextNonce()
        let sealed: AES.GCM.SealedBox
        do {
            sealed = try AES.GCM.seal(
                Data(body), using: cipher.key, nonce: nonce, authenticating: Data(lengthBytes))
        } catch {
            throw SSHError.cryptoError("AES-GCM seal failed")
        }
        return lengthBytes + Array(sealed.ciphertext) + Array(sealed.tag)
    }

    private static func parseBody(_ body: [UInt8], blockSize: Int) throws -> [UInt8] {
        guard body.count >= 1 else {
            throw SSHError.protocolError("empty SSH packet body")
        }
        guard (4 + body.count) % blockSize == 0 else {
            throw SSHError.protocolError("SSH packet is not block aligned")
        }
        guard 4 + body.count >= 16 else {
            throw SSHError.protocolError("SSH packet shorter than 16 bytes")
        }
        let paddingLength = Int(body[0])
        guard paddingLength >= 4 else {
            throw SSHError.protocolError("SSH padding too short (\(paddingLength))")
        }
        guard 1 + paddingLength <= body.count else {
            throw SSHError.protocolError("SSH padding exceeds packet length")
        }
        return Array(body[1..<(body.count - paddingLength)])
    }
}
