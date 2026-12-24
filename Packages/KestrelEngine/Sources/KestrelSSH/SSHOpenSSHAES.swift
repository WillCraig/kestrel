import CommonCrypto
// Encrypted OpenSSH private-key container support: cipher/KDF parameter
// handling and CommonCrypto AES-CTR/CBC decryption.
import Foundation

enum SSHOpenSSHKeyCipher: String {
    case aes128CTR = "aes128-ctr"
    case aes256CTR = "aes256-ctr"
    case aes128CBC = "aes128-cbc"
    case aes192CBC = "aes192-cbc"
    case aes256CBC = "aes256-cbc"

    var keyLength: Int {
        switch self {
        case .aes128CTR, .aes128CBC: return 16
        case .aes192CBC: return 24
        case .aes256CTR, .aes256CBC: return 32
        }
    }

    var ivLength: Int { 16 }

    var isCTR: Bool {
        switch self {
        case .aes128CTR, .aes256CTR: return true
        case .aes128CBC, .aes192CBC, .aes256CBC: return false
        }
    }
}

enum SSHOpenSSHAES {
    /// Decrypts `data` with AES in CTR or CBC mode without padding via
    /// CommonCrypto. Returns nil on invalid parameters or cryptor failure.
    static func decrypt(cipher: SSHOpenSSHKeyCipher, key: [UInt8], iv: [UInt8], data: [UInt8])
        -> [UInt8]?
    {
        guard key.count == cipher.keyLength, iv.count == cipher.ivLength else { return nil }
        if !cipher.isCTR {
            guard data.count % 16 == 0 else { return nil }
        }
        var cryptor: CCCryptorRef?
        let mode: CCMode = cipher.isCTR ? CCMode(kCCModeCTR) : CCMode(kCCModeCBC)
        let options: CCModeOptions = cipher.isCTR ? CCModeOptions(kCCModeOptionCTR_BE) : 0
        let status = key.withUnsafeBytes { keyRaw -> CCCryptorStatus in
            iv.withUnsafeBytes { ivRaw -> CCCryptorStatus in
                CCCryptorCreateWithMode(
                    CCOperation(kCCDecrypt), mode, CCAlgorithm(kCCAlgorithmAES),
                    CCPadding(ccNoPadding), ivRaw.baseAddress, keyRaw.baseAddress, key.count,
                    nil, 0, 0, options, &cryptor)
            }
        }
        guard status == kCCSuccess, let cryptor else { return nil }
        defer { CCCryptorRelease(cryptor) }
        if data.isEmpty { return [] }
        var output = [UInt8](repeating: 0, count: data.count + kCCBlockSizeAES128)
        var moved = 0
        let updateStatus = data.withUnsafeBytes { dataRaw -> CCCryptorStatus in
            output.withUnsafeMutableBytes { outRaw -> CCCryptorStatus in
                CCCryptorUpdate(
                    cryptor, dataRaw.baseAddress, data.count, outRaw.baseAddress, outRaw.count,
                    &moved)
            }
        }
        guard updateStatus == kCCSuccess else { return nil }
        var finalMoved = 0
        let finalStatus = output.withUnsafeMutableBytes { outRaw -> CCCryptorStatus in
            CCCryptorFinal(
                cryptor, outRaw.baseAddress?.advanced(by: moved), outRaw.count - moved,
                &finalMoved)
        }
        guard finalStatus == kCCSuccess else { return nil }
        return Array(output.prefix(moved + finalMoved))
    }
}
