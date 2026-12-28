import AppKit
import Foundation
import Network
import os.log
import Security

// MARK: - Clipboard Manager

actor ClipboardManager {

    // MARK: Public State

    private(set) var isConnected = false
    var machineID: MachineID = .none

    // MARK: Configuration

    /// Whether to sync text clipboard content.
    private var syncText: Bool

    /// Whether to sync image clipboard content.
    private var syncImages: Bool

    /// Whether to sync file clipboard content.
    private var syncFiles: Bool
    private let remoteHost: String
    private let securityKey: String
    private let localMachineName: String

    // MARK: Callbacks

    private var sendPacket: (@Sendable (MWBPacket) async -> Void)?

    func setSendPacketCallback(_ callback: @escaping @Sendable (MWBPacket) async -> Void) {
        self.sendPacket = callback
    }

    // MARK: Polling State

    private var pollTask: Task<Void, Never>?

    // MARK: Feedback Loop Prevention

    /// The NSPasteboard changeCount after we write clipboard content from the remote.
    /// Changes with this count (or earlier) are ignored on the next poll to prevent
    /// echoing back data we just received.
    private var lastWriteChangeCount: Int = 0

    /// The changeCount we last observed and sent outbound.
    /// Prevents sending the same content twice.
    private var lastSentChangeCount: Int = 0

    // MARK: Inbound Accumulation

    /// Packets accumulated for the current inbound clipboard transfer.
    private var inboundPackets: [MWBPacket] = []

    /// The type of clipboard content currently being received.
    private var inboundContentType: PackageType?

    // MARK: File Transfer State
    private(set) var pendingFileSenderID: MachineID?
    private(set) var isFileReady: Bool = false
    private var lastDragDropFile: String?
    var hasPendingOutboundFile: Bool { lastDragDropFile != nil }

    private let maxClipboardFileSize = 100 * 1024 * 1024
    private let clipboardHeaderSize = 1024
    private let streamBufferSize = 1024 * 1024

    // MARK: Init

    init(
        machineID: MachineID,
        remoteHost: String,
        securityKey: String,
        localMachineName: String,
        syncText: Bool = true,
        syncImages: Bool = true,
        syncFiles: Bool = true
    ) {
        self.machineID = machineID
        self.remoteHost = remoteHost
        self.securityKey = securityKey
        self.localMachineName = localMachineName
        self.syncText = syncText
        self.syncImages = syncImages
        self.syncFiles = syncFiles
    }

    // MARK: Start / Stop

    func start() {
        guard !isConnected else { return }
        isConnected = true
        mwbInfo(MWBLog.clipboard, "ClipboardManager starting pasteboard polling")
        startPollLoop()
    }

    func stop() {
        mwbInfo(MWBLog.clipboard, "ClipboardManager stopping")
        pollTask?.cancel()
        pollTask = nil
        isConnected = false
        inboundPackets.removeAll()
        inboundContentType = nil
    }

    // MARK: Settings Updates

    func updateSyncSettings(syncText: Bool? = nil, syncImages: Bool? = nil, syncFiles: Bool? = nil) {
        if let syncText { self.syncText = syncText }
        if let syncImages { self.syncImages = syncImages }
        if let syncFiles { self.syncFiles = syncFiles }
    }

    func updateMachineID(_ newID: MachineID) {
        self.machineID = newID
    }

    // MARK: Receive Packets

    func handleIncomingPacket(_ packet: MWBPacket) {
        guard let type = packet.packageType else { return }

        switch type {
        case .clipboardText:
            // Start accumulating text clipboard data
            inboundContentType = .clipboardText
            inboundPackets.append(packet)

        case .clipboardImage:
            // Start accumulating image clipboard data
            inboundContentType = .clipboardImage
            inboundPackets.append(packet)

        case .clipboardDataEnd:
            // End of clipboard stream - process accumulated data
            processInboundClipboard()
            inboundPackets.removeAll()
            inboundContentType = nil

        case .clipboard:
            // Type 69: clipboard notification (used for file/big clipboard paths)
            pendingFileSenderID = packet.src
            isFileReady = true
            mwbInfo(MWBLog.clipboard, "Received Type 69 Clipboard Notification from \(packet.src.rawValue). Ready to pull large data.")
            if syncFiles {
                Task { [weak self] in
                    await self?.pullLargeData()
                }
            }

        case .clipboardDragDrop:
            pendingFileSenderID = packet.src
            isFileReady = true
            mwbInfo(MWBLog.clipboard, "Received ClipboardDragDrop from \(packet.src.rawValue). Ready for drop pull.")

        case .clipboardAsk:
            mwbInfo(MWBLog.clipboard, "Received ClipboardAsk from \(packet.src.rawValue)")
            guard packet.des == machineID else { return }
            Task { [weak self] in
                await self?.pushLargeData(postAction: ClipboardPostAction(rawValue: packet.dataUInt32(at: 0)) ?? .other)
            }

        default:
            break
        }
    }

    // MARK: Process Inbound Clipboard

    private func processInboundClipboard() {
        guard !inboundPackets.isEmpty else { return }

        switch inboundContentType {
        case .clipboardText:
            guard syncText else { return }
            if let text = ClipboardCodec.decodeText(from: inboundPackets) {
                mwbInfo(MWBLog.clipboard, "Received text clipboard (\(text.count) chars)")
                writeTextToPasteboard(text)
            } else {
                mwbError(MWBLog.clipboard, "Failed to decode text clipboard from \(self.inboundPackets.count) packets")
            }

        case .clipboardImage:
            guard syncImages else { return }
            if let imageData = ClipboardCodec.decodeImage(from: inboundPackets) {
                mwbInfo(MWBLog.clipboard, "Received image clipboard (\(imageData.count) bytes)")
                writeImageToPasteboard(imageData)
            } else {
                mwbError(MWBLog.clipboard, "Failed to decode image clipboard from \(self.inboundPackets.count) packets")
            }

        default:
            break
        }
    }

    // MARK: Large File Pull

    func pullLargeData() async {
        guard let senderID = pendingFileSenderID else { return }
        mwbInfo(MWBLog.clipboard, "Initiating large data pull from machine \(senderID.rawValue)")
        
        // Mark as processing
        isFileReady = false
        pendingFileSenderID = nil
        
        guard isConnected else { return }

        do {
            let payload = try await receiveLargeData(postAction: .desktop)
            await applyReceivedPayload(payload)
        } catch {
            mwbError(MWBLog.clipboard, "Large data pull failed: \(error.localizedDescription)")
        }
    }

    func setLastDragDropFile(_ path: String) {
        lastDragDropFile = path
    }

    private func pushLargeData(postAction: ClipboardPostAction) async {
        guard isConnected else { return }

        do {
            let payload = try makeOutboundPayload(postAction: postAction)
            try await sendLargeData(payload, postAction: postAction)
        } catch {
            mwbError(MWBLog.clipboard, "Large data push failed: \(error.localizedDescription)")
        }
    }

    private func sendClipboardBeat() async {
        guard isConnected, let sendPacket else { return }

        let packet = makeClipboardHeaderPacket(type: .clipboard, destination: MWBConstants.broadcastDestination, postAction: .other)
        await sendPacket(packet)
    }

    private func makeClipboardHeaderPacket(type: PackageType, destination: MachineID, postAction: ClipboardPostAction) -> MWBPacket {
        var packet = MWBPacket()
        packet.type = PackageType.clipboardAsk.rawValue
        packet.packageType = type
        packet.src = machineID
        packet.des = destination
        packet.setDataUInt32(postAction.rawValue, at: 0)
        packet.machineName = localMachineName
        return packet
    }

    // MARK: Write to Pasteboard

    private func writeTextToPasteboard(_ text: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        let success = pasteboard.setString(text, forType: .string)
        if success {
            lastWriteChangeCount = pasteboard.changeCount
        } else {
            mwbError(MWBLog.clipboard, "Failed to write text to pasteboard")
        }
    }

    private func writeImageToPasteboard(_ data: Data) {
        guard let image = NSImage(data: data) else {
            mwbError(MWBLog.clipboard, "Failed to create NSImage from clipboard data")
            return
        }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        let success = pasteboard.writeObjects([image])
        if success {
            lastWriteChangeCount = pasteboard.changeCount
        } else {
            mwbError(MWBLog.clipboard, "Failed to write image to pasteboard")
        }
    }

    // MARK: Outbound Poll Loop

    private func startPollLoop() {
        pollTask?.cancel()
        pollTask = Task { [weak self] in
            await self?.pollPasteboard()
        }
    }

    private func pollPasteboard() async {
        while !Task.isCancelled {
            do {
                try await Task.sleep(
                    nanoseconds: UInt64(MWBConstants.clipboardPollInterval * 1_000_000_000)
                )
            } catch {
                break // Cancelled
            }

            guard !Task.isCancelled else { break }
            guard isConnected else { break }

            await checkAndSendClipboard()
        }
    }

    private let maxClipboardDataSize = 1 * 1024 * 1024 // 1 MB (matches PowerToys inline threshold)

    private func checkAndSendClipboard() async {
        let pasteboard = NSPasteboard.general
        let currentCount = pasteboard.changeCount

        // Skip if no change, or if this is a change we ourselves wrote (feedback loop)
        guard currentCount != lastSentChangeCount else { return }
        guard currentCount > lastWriteChangeCount else { return }

        // Priority: files > image > text
        // Files must be checked first because Finder puts both .fileURL and
        // .string (filename) on the pasteboard when copying files.
        if syncFiles {
            if let path = readFilePathFromPasteboard(), fileIsTransferable(path) {
                lastDragDropFile = path
                mwbInfo(MWBLog.clipboard, "Sending file clipboard beat for \(path)")
                await sendClipboardBeat()
                lastSentChangeCount = currentCount
                return
            }
        }

        if syncImages, let imageData = readImageFromPasteboard() {
            if imageData.count > maxClipboardDataSize {
                mwbWarning(MWBLog.clipboard, "Image clipboard too large (\(imageData.count) bytes), skipping")
                lastSentChangeCount = currentCount
                return
            }
            mwbInfo(MWBLog.clipboard, "Sending image clipboard (\(imageData.count) bytes)")
            await sendImageClipboard(imageData)
            lastSentChangeCount = currentCount
            return
        }

        if syncText, let text = readTextFromPasteboard() {
            // Debounce: Finder copies files in two pasteboard updates (text first,
            // then file URL). Wait briefly and re-check for a file URL before
            // committing to send as plain text.
            if syncFiles {
                try? await Task.sleep(nanoseconds: 150_000_000) // 150ms
                if let path = readFilePathFromPasteboard(), fileIsTransferable(path) {
                    lastDragDropFile = path
                    mwbInfo(MWBLog.clipboard, "Sending file clipboard beat for \(path) (debounced)")
                    await sendClipboardBeat()
                    lastSentChangeCount = pasteboard.changeCount
                    return
                }
            }

            if text.utf16.count > maxClipboardDataSize {
                mwbWarning(MWBLog.clipboard, "Text clipboard too large (\(text.utf16.count) bytes), skipping")
                lastSentChangeCount = currentCount
                return
            }
            mwbInfo(MWBLog.clipboard, "Sending text clipboard (\(text.count) chars)")
            await sendTextClipboard(text)
            lastSentChangeCount = currentCount
            return
        }
    }

    // MARK: Read from Pasteboard

    private func readTextFromPasteboard() -> String? {
        let pasteboard = NSPasteboard.general
        guard let text = pasteboard.string(forType: .string), !text.isEmpty else {
            return nil
        }
        return text
    }

    private func readImageFromPasteboard() -> Data? {
        let pasteboard = NSPasteboard.general
        guard let image = NSImage(pasteboard: pasteboard) else {
            return nil
        }

        guard let tiffData = image.tiffRepresentation else {
            mwbError(MWBLog.clipboard, "Failed to get TIFF representation from pasteboard image")
            return nil
        }

        guard let bitmap = NSBitmapImageRep(data: tiffData) else {
            mwbError(MWBLog.clipboard, "Failed to create NSBitmapImageRep from TIFF data")
            return nil
        }

        return bitmap.representation(using: .png, properties: [:])
    }

    private func readFilePathFromPasteboard() -> String? {
        let pasteboard = NSPasteboard.general
        guard pasteboard.availableType(from: [.fileURL]) != nil else { return nil }
        guard let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: nil) as? [URL],
              urls.count == 1,
              urls[0].isFileURL else {
            return nil
        }
        return urls[0].path
    }

    private func fileIsTransferable(_ path: String) -> Bool {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory), !isDirectory.boolValue else { return false }
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: path),
              let size = attributes[.size] as? NSNumber else { return false }
        return size.intValue <= maxClipboardFileSize
    }

    // MARK: Send Clipboard

    private func sendTextClipboard(_ text: String) async {
        guard isConnected, let sendPacket else { return }

        let packets = ClipboardCodec.encodeText(text)
        mwbDebug(MWBLog.clipboard, "Sending text clipboard in \(packets.count) packets")
        for packet in packets {
            var mutablePacket = packet
            mutablePacket.src = machineID
            mutablePacket.des = MWBConstants.broadcastDestination
            await sendPacket(mutablePacket)
        }
    }

    private func sendImageClipboard(_ data: Data) async {
        guard isConnected, let sendPacket else { return }

        let packets = ClipboardCodec.encodeImage(data)
        mwbDebug(MWBLog.clipboard, "Sending image clipboard in \(packets.count) packets")
        for packet in packets {
            var mutablePacket = packet
            mutablePacket.src = machineID
            mutablePacket.des = MWBConstants.broadcastDestination
            await sendPacket(mutablePacket)
        }
    }

    // MARK: Secondary TCP File Transfer

    private func receiveLargeData(postAction: ClipboardPostAction) async throws -> ClipboardPayload {
        let connection = try await connectClipboardSocket()
        defer { connection.cancel() }

        let crypto = MWBCrypto(securityKey: securityKey)
        try await performClipboardHandshake(connection, crypto: crypto, clientPushData: false, postAction: postAction)

        let headerEncrypted = try await receiveExact(connection, byteCount: clipboardHeaderSize)
        let header = crypto.decrypt(headerEncrypted)
        let (size, name) = try parseClipboardHeader(header)
        mwbInfo(MWBLog.clipboard, "Receiving large clipboard payload '\(name)' (\(size) bytes)")
        let data = try await receivePayload(connection, crypto: crypto, byteCount: size)
        return ClipboardPayload(name: name, data: data, postAction: postAction)
    }

    private func sendLargeData(_ payload: ClipboardPayload, postAction: ClipboardPostAction) async throws {
        let connection = try await connectClipboardSocket()
        defer { connection.cancel() }

        let crypto = MWBCrypto(securityKey: securityKey)
        try await performClipboardHandshake(connection, crypto: crypto, clientPushData: true, postAction: postAction)

        let header = makeClipboardHeader(size: payload.data.count, name: payload.name)
        try await connection.send(content: crypto.encrypt(header))
        try await connection.send(content: crypto.encrypt(padToPackageBoundary(payload.data)))
    }

    private func connectClipboardSocket() async throws -> NWConnection {
        guard let port = NWEndpoint.Port(rawValue: MWBConstants.clipboardPort) else {
            throw ClipboardTransferError.invalidPort
        }

        let tcpOptions = NWProtocolTCP.Options()
        tcpOptions.noDelay = true
        let connection = NWConnection(host: NWEndpoint.Host(remoteHost), port: port, using: NWParameters(tls: nil, tcp: tcpOptions))

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let once = ResumeOnce()
            connection.stateUpdateHandler = { state in
                guard !once.fired else { return }
                switch state {
                case .ready:
                    once.fired = true
                    continuation.resume()
                case .failed(let error):
                    once.fired = true
                    continuation.resume(throwing: error)
                case .cancelled:
                    once.fired = true
                    continuation.resume(throwing: ClipboardTransferError.connectionCancelled)
                default:
                    break
                }
            }
            connection.start(queue: .global(qos: .userInitiated))
        }

        return connection
    }

    private func performClipboardHandshake(
        _ connection: NWConnection,
        crypto: MWBCrypto,
        clientPushData: Bool,
        postAction: ClipboardPostAction
    ) async throws {
        var localHeader = makeClipboardHeaderPacket(
            type: clientPushData ? .clipboardPush : .clipboard,
            destination: MWBConstants.broadcastDestination,
            postAction: postAction
        )

        try await connection.send(content: crypto.encrypt(randomNoise()))
        try await connection.send(content: crypto.encrypt(localHeader.transmittedData))

        _ = crypto.decrypt(try await receiveExact(connection, byteCount: MWBConstants.noiseSize))

        let remoteHeaderData = crypto.decrypt(try await receiveExact(connection, byteCount: MWBConstants.bigPacketSize))
        let remoteHeader = MWBPacket(rawData: remoteHeaderData)
        guard remoteHeader.packageType == .clipboard || remoteHeader.packageType == .clipboardPush else {
            throw ClipboardTransferError.invalidHandshake
        }
        localHeader = remoteHeader
        _ = localHeader
    }

    private func receivePayload(_ connection: NWConnection, crypto: MWBCrypto, byteCount: Int) async throws -> Data {
        var plaintext = Data()
        var encryptedBuffer = Data()

        while plaintext.count < byteCount {
            let chunk = try await connection.receive(
                minimumIncompleteLength: 1,
                maximumLength: streamBufferSize
            )
            guard let chunk, !chunk.isEmpty else {
                throw ClipboardTransferError.connectionClosed(expected: byteCount, received: plaintext.count)
            }

            encryptedBuffer.append(chunk)

            let decryptableCount = encryptedBuffer.count - (encryptedBuffer.count % MWBConstants.ivLength)
            guard decryptableCount > 0 else { continue }

            let encryptedBlocks = Data(encryptedBuffer.prefix(decryptableCount))
            plaintext.append(crypto.decrypt(encryptedBlocks))
            encryptedBuffer.removeSubrange(0..<decryptableCount)
        }

        return Data(plaintext.prefix(byteCount))
    }

    private func receiveExact(_ connection: NWConnection, byteCount: Int) async throws -> Data {
        var result = Data()
        while result.count < byteCount {
            let chunk = try await connection.receive(
                minimumIncompleteLength: 1,
                maximumLength: min(streamBufferSize, byteCount - result.count)
            )
            guard let chunk, !chunk.isEmpty else {
                throw ClipboardTransferError.connectionClosed(expected: byteCount, received: result.count)
            }
            result.append(chunk)
        }
        return result
    }

    private func makeOutboundPayload(postAction: ClipboardPostAction) throws -> ClipboardPayload {
        if let path = lastDragDropFile {
            let data = try Data(contentsOf: URL(fileURLWithPath: path))
            let fileName = URL(fileURLWithPath: path).lastPathComponent
            return ClipboardPayload(name: fileName, data: data, postAction: postAction)
        }

        if let imageData = readImageFromPasteboard() {
            return ClipboardPayload(name: "image", data: imageData, postAction: postAction)
        }

        if let text = readTextFromPasteboard(), let data = text.data(using: .utf16LittleEndian) {
            return ClipboardPayload(name: "text", data: data, postAction: postAction)
        }

        throw ClipboardTransferError.noPayload
    }

    private func applyReceivedPayload(_ payload: ClipboardPayload) async {
        if payload.name.localizedCaseInsensitiveComparePrefix("image") {
            writeImageToPasteboard(payload.data)
            return
        }

        if payload.name.localizedCaseInsensitiveComparePrefix("text") {
            if let text = String(data: payload.data, encoding: .utf16LittleEndian) {
                writeTextToPasteboard(text)
            }
            return
        }

        let folder = payload.postAction == .desktop ? desktopDropFolder() : FileManager.default.temporaryDirectory
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let destination = folder.appendingPathComponent(payload.name.lastPathComponent)
            try payload.data.write(to: destination, options: .atomic)

            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            pasteboard.writeObjects([destination as NSURL])
            lastWriteChangeCount = pasteboard.changeCount
        } catch {
            mwbError(MWBLog.clipboard, "Failed to apply received file payload: \(error.localizedDescription)")
        }
    }

    private func desktopDropFolder() -> URL {
        FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("MouseWithoutBorders", isDirectory: true)
    }

    private func makeClipboardHeader(size: Int, name: String) -> Data {
        var header = Data(count: clipboardHeaderSize)
        let encoded = "\(size)*\(name)".data(using: .utf16LittleEndian) ?? Data()
        header.replaceSubrange(0..<min(encoded.count, header.count), with: encoded.prefix(header.count))
        return header
    }

    private func parseClipboardHeader(_ header: Data) throws -> (Int, String) {
        let text = String(data: header, encoding: .utf16LittleEndian)?
            .replacingOccurrences(of: "\0", with: "") ?? ""
        let parts = text.split(separator: "*", maxSplits: 1).map(String.init)
        guard parts.count == 2, let size = Int(parts[0]) else { throw ClipboardTransferError.invalidHeader(text) }
        return (size, parts[1])
    }

    private func randomNoise() -> Data {
        var noise = Data(count: MWBConstants.noiseSize)
        noise.withUnsafeMutableBytes { ptr in
            _ = SecRandomCopyBytes(kSecRandomDefault, MWBConstants.noiseSize, ptr.baseAddress!)
        }
        return noise
    }

    private func padToBlock(_ data: Data) -> Data {
        let remainder = data.count % MWBConstants.ivLength
        if remainder == 0 { return data }
        return data + Data(count: MWBConstants.ivLength - remainder)
    }

    private func padToPackageBoundary(_ data: Data) -> Data {
        data + Data(count: packageBoundaryPadding(for: data.count))
    }

    private func packageBoundaryPadding(for count: Int) -> Int {
        let remainder = count % MWBConstants.smallPacketSize
        return MWBConstants.smallPacketSize - remainder
    }
}

enum ClipboardPostAction: UInt32 {
    case other = 0
    case desktop = 1
    case mspaint = 2
}

private struct ClipboardPayload: Sendable {
    let name: String
    let data: Data
    let postAction: ClipboardPostAction
}

private enum ClipboardTransferError: Error {
    case invalidPort
    case connectionCancelled
    case connectionClosed(expected: Int, received: Int)
    case invalidHandshake
    case invalidHeader(String)
    case noPayload
}

extension ClipboardTransferError: LocalizedError {
    var errorDescription: String? {
        switch self {
        case .invalidPort:
            return "invalid clipboard port"
        case .connectionCancelled:
            return "clipboard socket connection was cancelled"
        case .connectionClosed(let expected, let received):
            return "clipboard socket closed while reading data (expected \(expected) bytes, received \(received) bytes)"
        case .invalidHandshake:
            return "clipboard socket handshake failed"
        case .invalidHeader(let text):
            return "invalid clipboard payload header: \(text)"
        case .noPayload:
            return "no clipboard payload is available to send"
        }
    }
}

private extension String {
    func localizedCaseInsensitiveComparePrefix(_ prefix: String) -> Bool {
        range(of: prefix, options: [.caseInsensitive, .anchored]) != nil
    }

    /// Extracts the last path component from a path string, handling both
    /// POSIX separators (`/`) and Windows separators (`\`).
    var lastPathComponent: String {
        // Normalize backslashes to forward slashes, then let Foundation do the work.
        let normalized = replacingOccurrences(of: "\\", with: "/")
        return URL(fileURLWithPath: normalized).lastPathComponent
    }
}
