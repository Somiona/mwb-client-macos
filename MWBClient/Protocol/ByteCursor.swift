import Foundation

extension Data {
    /// Each slice retains the source indices. Produce it only when the writer is ready.
    func chunks(ofSize size: Int) -> some Sequence<Data> {
        stride(from: startIndex, to: endIndex, by: size).lazy.map { start in
            self[start..<Swift.min(start + size, endIndex)]
        }
    }
}

/// One incoming chunk and the unfinished prefix of the next read. Supply a
/// new chunk only when the current one cannot satisfy that read.
struct ByteCursor: Sendable {
    private var chunk = Data()
    private var offset = 0
    private var prefix = Data()

    var count: Int { prefix.count + chunk.count - offset }
    var first: UInt8? {
        if let first = prefix.first { return first }
        return offset < chunk.count ? chunk[chunk.startIndex + offset] : nil
    }

    mutating func append(_ bytes: Data) {
        if offset < chunk.count { prefix.append(chunk.dropFirst(offset)) }
        chunk = bytes
        offset = 0
    }

    /// Only the bytes needed to complete a split read go into the prefix.
    mutating func take(_ length: Int) -> Data {
        let start = chunk.startIndex + offset
        offset += length - prefix.count
        let bytes = chunk[start..<(chunk.startIndex + offset)]
        if prefix.isEmpty { return bytes }
        prefix.append(bytes)
        defer { prefix = Data() }
        return prefix
    }

    /// Parse contiguous frames directly, without constructing a Data slice.
    mutating func consume<T>(_ length: Int, _ parse: (UnsafeRawBufferPointer) throws -> T) rethrows -> T {
        if !prefix.isEmpty { return try take(length).withUnsafeBytes(parse) }
        let start = offset
        offset += length
        return try chunk.withUnsafeBytes { bytes in
            try parse(UnsafeRawBufferPointer(rebasing: bytes[start..<offset]))
        }
    }
}
