import CommonCrypto
import CryptoKit
import Foundation

enum WireError: LocalizedError {
    case version, key, channel, identity, invalidMessage, closed, oversized, invalidTransfer, address, busy

    var errorDescription: String? {
        switch self {
        case .version: "MWB protocol mismatch. Check the PowerToys version and the legacy protocol setting."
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
        var input = SIMD32<UInt8>.zero
        for (i, unit) in key.utf16.prefix(32).enumerated() { input[i] = UInt8(truncatingIfNeeded: unit) }
        var hash = withUnsafeBytes(of: input) { SHA512.hash(data: $0) }
        for _ in 0..<50_000 {
            hash = hash.withUnsafeBytes { SHA512.hash(data: $0) }
        }
        return hash.withUnsafeBytes { b in
            (UInt32(b[0]) << 23) + (UInt32(b[1]) << 16) + (UInt32(b[63]) << 8) + UInt32(b[2])
        }
    }

    static func keys(_ password: String, transcript: Data) throws -> (client: SymmetricKey, server: SymmetricKey) {
        try withKeyMaterial(password, salt: transcript, count: 64) { keys in
            (SymmetricKey(data: keys.prefix(32)), SymmetricKey(data: keys.suffix(32)))
        }
    }

    static func withKeyMaterial<T>(
        _ password: String, salt: Data, count: Int, use: (UnsafeRawBufferPointer) throws -> T
    ) throws -> T {
        try withUnsafeTemporaryAllocation(of: UInt8.self, capacity: count) { keys in
            defer { memset_s(keys.baseAddress!, count, 0, count) }
            let result = salt.withUnsafeBytes { bytes in
                CCKeyDerivationPBKDF(
                    CCPBKDFAlgorithm(kCCPBKDF2), password, password.utf8.count,
                    bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count,
                    CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA512), 100_000, keys.baseAddress, count)
            }
            guard result == kCCSuccess else { throw WireError.key }
            return try use(UnsafeRawBufferPointer(keys))
        }
    }
}

struct RecordCipher {
    static let headerSize = MemoryLayout<UInt16>.size
    static let tagSize = 16
    static let overhead = headerSize + tagSize

    private let key: SymmetricKey
    private var sequence: UInt32 = 0

    init(_ key: SymmetricKey) { self.key = key }

    private mutating func nonce() throws -> AES.GCM.Nonce {
        guard sequence < .max else { throw WireError.closed }
        var bytes = Data(count: 12)
        bytes.withUnsafeMutableBytes { $0.storeBytes(of: sequence.bigEndian, toByteOffset: 8, as: UInt32.self) }
        sequence += 1
        return try AES.GCM.Nonce(data: bytes)
    }

    mutating func seal(_ data: some DataProtocol) throws -> Data {
        try withUnsafeBytes(of: UInt16(data.count).bigEndian) { header in
            let box = try AES.GCM.seal(data, using: key, nonce: nonce(), authenticating: header)
            var record = Data(capacity: data.count + Self.overhead)
            record.append(contentsOf: header)
            record.append(box.ciphertext)
            record.append(box.tag)
            return record
        }
    }

    mutating func open(_ record: Data, header: Data) throws -> Data {
        let box = try AES.GCM.SealedBox(
            nonce: nonce(), ciphertext: record.dropLast(Self.tagSize), tag: record.suffix(Self.tagSize))
        return try AES.GCM.open(box, using: key, authenticating: header)
    }
}
