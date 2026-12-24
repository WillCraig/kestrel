import CryptoKit
// SSH transport algorithm negotiation, exchange hash, and RFC 4253 §7.2 key
// derivation for curve25519-sha256, AES-GCM ciphers, and SHA-2.
import Foundation

/// SSH message numbers used by the transport and connection layers.
enum SSHMessage {
    static let disconnect: UInt8 = 1
    static let ignore: UInt8 = 2
    static let unimplemented: UInt8 = 3
    static let debug: UInt8 = 4
    static let serviceRequest: UInt8 = 5
    static let serviceAccept: UInt8 = 6
    static let extInfo: UInt8 = 7
    static let kexInit: UInt8 = 20
    static let newKeys: UInt8 = 21
    static let kexECDHInit: UInt8 = 30
    static let kexECDHReply: UInt8 = 31
    static let userauthRequest: UInt8 = 50
    static let userauthFailure: UInt8 = 51
    static let userauthSuccess: UInt8 = 52
    static let userauthBanner: UInt8 = 53
    static let globalRequest: UInt8 = 80
    static let requestSuccess: UInt8 = 81
    static let requestFailure: UInt8 = 82
    static let channelOpen: UInt8 = 90
    static let channelOpenConfirmation: UInt8 = 91
    static let channelOpenFailure: UInt8 = 92
    static let channelWindowAdjust: UInt8 = 93
    static let channelData: UInt8 = 94
    static let channelExtendedData: UInt8 = 95
    static let channelEOF: UInt8 = 96
    static let channelClose: UInt8 = 97
    static let channelRequest: UInt8 = 98
    static let channelSuccess: UInt8 = 99
    static let channelFailure: UInt8 = 100
}

/// Algorithm lists this client offers. Narrow by design (D2).
enum SSHAlgorithms {
    static let kexMethods = [
        "curve25519-sha256",
        "curve25519-sha256@libssh.org",
    ]
    static let hostKeyAlgorithms = [
        "ssh-ed25519",
        "ecdsa-sha2-nistp256",
        "ecdsa-sha2-nistp384",
        "ecdsa-sha2-nistp521",
        "rsa-sha2-512",
        "rsa-sha2-256",
    ]
    static let ciphers = [
        SSHCipherSuite.chacha20Poly1305.rawValue,
        SSHCipherSuite.aes256GCM.rawValue,
        SSHCipherSuite.aes128GCM.rawValue,
    ]
    /// AEAD ciphers authenticate packets themselves; MAC negotiation is still
    /// required by the protocol, so we offer SHA-2 names as placeholders and
    /// never apply a separate MAC.
    static let macs = ["hmac-sha2-256", "hmac-sha2-512"]
    static let compression = ["none"]
}

/// Parsed SSH_MSG_KEXINIT.
struct SSHKexInit: Equatable {
    var cookie: [UInt8]
    var kexAlgorithms: [String]
    var hostKeyAlgorithms: [String]
    var encryptionClientToServer: [String]
    var encryptionServerToClient: [String]
    var macClientToServer: [String]
    var macServerToClient: [String]
    var compressionClientToServer: [String]
    var compressionServerToClient: [String]
    var languagesClientToServer: [String]
    var languagesServerToClient: [String]
    var firstKexPacketFollows: Bool
    var reserved: UInt32

    /// Builds the client's offered KEXINIT. `ext-info-c` advertises support
    /// for SSH_MSG_EXT_INFO (server-sig-algs).
    static func clientDefault(cookie: [UInt8]) -> SSHKexInit {
        SSHKexInit(
            cookie: cookie,
            kexAlgorithms: SSHAlgorithms.kexMethods + ["ext-info-c"],
            hostKeyAlgorithms: SSHAlgorithms.hostKeyAlgorithms,
            encryptionClientToServer: SSHAlgorithms.ciphers,
            encryptionServerToClient: SSHAlgorithms.ciphers,
            macClientToServer: SSHAlgorithms.macs,
            macServerToClient: SSHAlgorithms.macs,
            compressionClientToServer: SSHAlgorithms.compression,
            compressionServerToClient: SSHAlgorithms.compression,
            languagesClientToServer: [],
            languagesServerToClient: [],
            firstKexPacketFollows: false,
            reserved: 0
        )
    }

    func payload() -> [UInt8] {
        var writer = SSHWriter()
        writer.writeByte(SSHMessage.kexInit)
        writer.writeRaw(cookie)
        writer.writeNameList(kexAlgorithms)
        writer.writeNameList(hostKeyAlgorithms)
        writer.writeNameList(encryptionClientToServer)
        writer.writeNameList(encryptionServerToClient)
        writer.writeNameList(macClientToServer)
        writer.writeNameList(macServerToClient)
        writer.writeNameList(compressionClientToServer)
        writer.writeNameList(compressionServerToClient)
        writer.writeNameList(languagesClientToServer)
        writer.writeNameList(languagesServerToClient)
        writer.writeBoolean(firstKexPacketFollows)
        writer.writeUInt32(reserved)
        return writer.bytes
    }

    static func parse(payload: [UInt8]) throws -> SSHKexInit {
        var reader = SSHReader(payload)
        let message = try reader.readByte()
        guard message == SSHMessage.kexInit else {
            throw SSHError.protocolError("expected SSH_MSG_KEXINIT, got \(message)")
        }
        let cookie = try reader.readBytes(16)
        let kex = try reader.readNameList()
        let hostKeys = try reader.readNameList()
        let encC2S = try reader.readNameList()
        let encS2C = try reader.readNameList()
        let macC2S = try reader.readNameList()
        let macS2C = try reader.readNameList()
        let compC2S = try reader.readNameList()
        let compS2C = try reader.readNameList()
        let langC2S = try reader.readNameList()
        let langS2C = try reader.readNameList()
        let firstFollows = try reader.readBoolean()
        let reserved = try reader.readUInt32()
        guard reader.isAtEnd else {
            throw SSHError.protocolError("trailing bytes in SSH_MSG_KEXINIT")
        }
        return SSHKexInit(
            cookie: cookie,
            kexAlgorithms: kex,
            hostKeyAlgorithms: hostKeys,
            encryptionClientToServer: encC2S,
            encryptionServerToClient: encS2C,
            macClientToServer: macC2S,
            macServerToClient: macS2C,
            compressionClientToServer: compC2S,
            compressionServerToClient: compS2C,
            languagesClientToServer: langC2S,
            languagesServerToClient: langS2C,
            firstKexPacketFollows: firstFollows,
            reserved: reserved
        )
    }
}

/// Negotiated transport algorithms (client preference wins among common
/// names, per RFC 4253 §7.1).
struct SSHNegotiatedAlgorithms: Equatable {
    let kex: String
    let hostKeyAlgorithm: String
    let cipherClientToServer: SSHCipherSuite
    let cipherServerToClient: SSHCipherSuite
    let macClientToServer: String
    let macServerToClient: String
    let compressionClientToServer: String
    let compressionServerToClient: String

    static func negotiate(client: SSHKexInit, server: SSHKexInit) throws
        -> SSHNegotiatedAlgorithms
    {
        func choose(_ clientList: [String], _ serverList: [String], _ label: String) throws
            -> String
        {
            for candidate in clientList where serverList.contains(candidate) {
                if candidate.hasPrefix("ext-info-") { continue }
                return candidate
            }
            throw SSHError.protocolError("no common \(label) algorithm")
        }
        let kex = try choose(client.kexAlgorithms, server.kexAlgorithms, "key exchange")
        guard SSHAlgorithms.kexMethods.contains(kex) else {
            throw SSHError.unsupportedAlgorithm("kex \(kex)")
        }
        let hostKey = try choose(
            client.hostKeyAlgorithms, server.hostKeyAlgorithms, "host key")
        guard SSHAlgorithms.hostKeyAlgorithms.contains(hostKey) else {
            throw SSHError.unsupportedAlgorithm("host key \(hostKey)")
        }
        let cipherC2SName = try choose(
            client.encryptionClientToServer, server.encryptionClientToServer, "cipher")
        guard let cipherC2S = SSHCipherSuite(rawValue: cipherC2SName) else {
            throw SSHError.unsupportedAlgorithm("cipher \(cipherC2SName)")
        }
        let cipherS2CName = try choose(
            client.encryptionServerToClient, server.encryptionServerToClient, "cipher")
        guard let cipherS2C = SSHCipherSuite(rawValue: cipherS2CName) else {
            throw SSHError.unsupportedAlgorithm("cipher \(cipherS2CName)")
        }
        let macC2S = try choose(client.macClientToServer, server.macClientToServer, "MAC")
        let macS2C = try choose(client.macServerToClient, server.macServerToClient, "MAC")
        let compC2S = try choose(
            client.compressionClientToServer, server.compressionClientToServer, "compression")
        let compS2C = try choose(
            client.compressionServerToClient, server.compressionServerToClient, "compression")
        guard compC2S == "none", compS2C == "none" else {
            throw SSHError.unsupportedAlgorithm("compression \(compC2S)/\(compS2C)")
        }
        return SSHNegotiatedAlgorithms(
            kex: kex,
            hostKeyAlgorithm: hostKey,
            cipherClientToServer: cipherC2S,
            cipherServerToClient: cipherS2C,
            macClientToServer: macC2S,
            macServerToClient: macS2C,
            compressionClientToServer: compC2S,
            compressionServerToClient: compS2C
        )
    }
}

/// RFC 4253 §7.2 key derivation and RFC 4253 §8 exchange hash.
enum SSHKeyDerivation {
    static func exchangeHash(
        clientVersion: String,
        serverVersion: String,
        clientKexInit: [UInt8],
        serverKexInit: [UInt8],
        hostKeyBlob: [UInt8],
        clientEphemeral: [UInt8],
        serverEphemeral: [UInt8],
        sharedSecret: [UInt8]
    ) -> [UInt8] {
        var writer = SSHWriter()
        writer.writeString(clientVersion)
        writer.writeString(serverVersion)
        writer.writeString(clientKexInit)
        writer.writeString(serverKexInit)
        writer.writeString(hostKeyBlob)
        writer.writeString(clientEphemeral)
        writer.writeString(serverEphemeral)
        writer.writeMPInt(sharedSecret)
        return Array(SHA256.hash(data: Data(writer.bytes)))
    }

    static func deriveKey(
        letter: UInt8,
        length: Int,
        mpintEncodedSharedSecret: [UInt8],
        exchangeHash: [UInt8],
        sessionID: [UInt8]
    ) -> [UInt8] {
        guard length > 0 else { return [] }
        var output: [UInt8] = []
        var input = mpintEncodedSharedSecret + exchangeHash + [letter] + sessionID
        var block = Array(SHA256.hash(data: Data(input)))
        output.append(contentsOf: block)
        while output.count < length {
            input = mpintEncodedSharedSecret + exchangeHash + output
            block = Array(SHA256.hash(data: Data(input)))
            output.append(contentsOf: block)
        }
        return Array(output.prefix(length))
    }
}
