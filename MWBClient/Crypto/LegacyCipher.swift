import CommonCrypto
import Foundation

/// One continuous AES-CBC direction. The owning LegacyStream serializes all
/// updates. PowerToys supplies its own padding at the end of a transfer.
final class LegacyCipher {
    private let context: CCCryptorRef
    private var buffered = 0

    init(operation: CCOperation, password: String, header: Data) throws {
        context = try MWBCrypto.withKeyMaterial(password, salt: header.prefix(16), count: kCCKeySizeAES256) {
            key in
            var cipher: CCCryptorRef?
            let status = header.suffix(kCCBlockSizeAES128).withUnsafeBytes { iv in
                CCCryptorCreate(
                    operation, CCAlgorithm(kCCAlgorithmAES), 0, key.baseAddress, key.count, iv.baseAddress, &cipher
                )
            }
            guard status == kCCSuccess, let cipher else { throw WireError.key }
            return cipher
        }
    }

    deinit { CCCryptorRelease(context) }

    // TCP can split a block at any byte. Account for the suffix already held
    // by CommonCrypto so a receive never waits for the next input event.
    func needed(for minimum: Int) -> Int {
        let block = kCCBlockSizeAES128
        return ((minimum + block - 1) / block) * block - buffered
    }

    func update(_ source: UnsafeRawBufferPointer) throws -> Data {
        var output = Data(count: source.count + buffered)
        var written = 0
        let status = output.withUnsafeMutableBytes { destination in
            CCCryptorUpdate(
                context, source.baseAddress, source.count, destination.baseAddress, destination.count, &written)
        }
        guard status == kCCSuccess else { throw WireError.invalidMessage }
        buffered = output.count - written
        output.count = written
        return output
    }
}
