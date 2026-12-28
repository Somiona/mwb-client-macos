import CommonCrypto
import CryptoKit
import Foundation

enum WireError: LocalizedError {
    case version, key, channel, identity, invalidMessage, closed, oversized, invalidTransfer, address, busy

    var errorDescription: String? {
        switch self {
        case .version: "Incompatible MWB version. Update PowerToys on the other computer."
        case .key: "Authentication failed. Check the pairing key."
        case .channel: "Unexpected MWB channel or role."
        case .identity: "Missing or conflicting machine identity."
        case .invalidMessage: "Invalid MWB message."
        case .closed: "The connection closed before the transfer completed."
        case .oversized: "The data exceeds the supported size."
        case .invalidTransfer: "Invalid or expired clipboard transfer."
        case .address: "The peer did not pass the network policy."
        case .busy: "All four machine slots are occupied."
        }
    }
}

enum MWBCrypto {
    static func validKey(_ value: String) -> Bool {
        value.utf16.count >= 16 && !value.lowercased().hasPrefix("mwb-dpapi:")
    }

    static func generateKey() -> String {
        let groups = [
            "abcdefghjkmnpqrstuvxyz", "ABCDEFGHJKMNPQRSTUVXYZ", "123456789", "~!@#$%^*()_-+=:;<,>.?/\\|[]",
        ]
        return String((0..<16).map { groups[$0 % 4].randomElement()! })
    }

    // PowerToys Encryption.Get24BitHash is still used for the inner message header.
    static func magic(_ key: String) -> UInt32 {
        var input = Data(key.utf16.prefix(32).map { UInt8(truncatingIfNeeded: $0) })
        input.append(Data(count: 32 - input.count))
        var hash = SHA512.hash(data: input)
        for _ in 0..<50_000 {
            hash = hash.withUnsafeBytes { SHA512.hash(data: $0) }
        }
        let b = Array(hash)
        return (UInt32(b[0]) << 23) + (UInt32(b[1]) << 16) + (UInt32(b[63]) << 8) + UInt32(b[2])
    }

    static func keys(_ password: String, transcript: Data) throws -> (client: SymmetricKey, server: SymmetricKey) {
        var keys = [UInt8](repeating: 0, count: 64)
        defer { _ = keys.withUnsafeMutableBytes { memset_s($0.baseAddress!, 64, 0, 64) } }
        let result = transcript.withUnsafeBytes { salt in
            CCKeyDerivationPBKDF(
                CCPBKDFAlgorithm(kCCPBKDF2), password, password.utf8.count,
                salt.bindMemory(to: UInt8.self).baseAddress, salt.count,
                CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA512), 100_000, &keys, 64)
        }
        guard result == kCCSuccess else { throw WireError.key }
        return (SymmetricKey(data: keys.prefix(32)), SymmetricKey(data: keys.suffix(32)))
    }
}

struct RecordCipher {
    let key: SymmetricKey
    private var sequence: UInt32 = 0

    init(_ key: SymmetricKey) { self.key = key }

    private mutating func nonce() throws -> AES.GCM.Nonce {
        guard sequence < .max else { throw WireError.closed }
        var bytes = Data(count: 8)
        withUnsafeBytes(of: sequence.bigEndian) { bytes.append(contentsOf: $0) }
        sequence += 1
        return try AES.GCM.Nonce(data: bytes)
    }

    mutating func seal(_ data: Data) throws -> Data {
        let header = withUnsafeBytes(of: UInt16(data.count).bigEndian) { Data($0) }
        let box = try AES.GCM.seal(data, using: key, nonce: nonce(), authenticating: header)
        return header + box.ciphertext + box.tag
    }

    mutating func open(_ data: Data, header: Data) throws -> Data {
        let box = try AES.GCM.SealedBox(nonce: nonce(), ciphertext: data.dropLast(16), tag: data.suffix(16))
        return try AES.GCM.open(box, using: key, authenticating: header)
    }
}
