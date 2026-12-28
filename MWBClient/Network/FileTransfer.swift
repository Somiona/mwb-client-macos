import Foundation

struct FileTransfer: Identifiable, Sendable {
    enum Direction: Sendable { case incoming, outgoing }

    let id: UUID
    let peer: String
    let direction: Direction
    let filename: String
    let size: Int
}

enum TransferEvent: Sendable {
    case started(FileTransfer)
    case advanced(UUID, bytes: Int, bytesPerSecond: Double)
    case received(UUID, URL)
    case sent(UUID)
    case failed(UUID, String)
    case cancelled(UUID)
}

struct TransferReporter: Sendable {
    let id: UUID
    let peer: String
    let publish: @Sendable (TransferEvent) -> Void

    func begin(_ direction: FileTransfer.Direction, filename: String, size: Int) -> Meter {
        publish(.started(FileTransfer(id: id, peer: peer, direction: direction, filename: filename, size: size)))
        return Meter(reporter: self)
    }

    // Sample on the file worker so that UI updates don't compete with keyboard and mouse packets.
    struct Meter {
        let reporter: TransferReporter
        private var lastUpdate = ContinuousClock.now
        private var lastBytes = 0
        private var speed = 0.0

        init(reporter: TransferReporter) { self.reporter = reporter }

        mutating func update(_ bytes: Int) {
            let now = ContinuousClock.now
            let elapsed = now - lastUpdate
            guard elapsed >= .milliseconds(125) else { return }
            let rate = Double(bytes - lastBytes) / (elapsed / .seconds(1))
            speed = lastBytes == 0 ? rate : 0.75 * speed + 0.25 * rate
            lastUpdate = now
            lastBytes = bytes
            reporter.publish(.advanced(reporter.id, bytes: bytes, bytesPerSecond: speed))
        }
    }
}
