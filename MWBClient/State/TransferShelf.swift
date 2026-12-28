import Foundation
import Observation

struct TransferItem: Identifiable {
    enum State: Equatable {
        case transferring
        case received(URL)
        case sent
        case failed(String)
        case cancelled
    }

    let file: FileTransfer
    var id: UUID { file.id }
    var state: State = .transferring
    var bytes = 0
    var speed = 0.0

    var name: String {
        if case .received(let url) = state { return url.lastPathComponent }
        return file.filename
    }

    var isActive: Bool { state == .transferring }
    var fraction: Double { file.size == 0 ? 0 : Double(bytes) / Double(file.size) }

}

@MainActor @Observable
final class TransferShelf {
    private(set) var items: [TransferItem] = []

    var active: [TransferItem] { items.filter(\.isActive) }
    var finished: [TransferItem] { items.filter { !$0.isActive } }
    var fraction: Double? {
        let working = active
        guard !working.isEmpty else { return nil }
        let total = working.reduce(0.0) { $0 + Double($1.file.size) }
        return total == 0 ? 0 : working.reduce(0.0) { $0 + Double($1.bytes) } / total
    }

    func update(_ event: TransferEvent) {
        switch event {
        case .started(let file): items.insert(TransferItem(file: file), at: 0)
        case .advanced(let id, let bytes, let speed):
            if let i = items.firstIndex(where: { $0.id == id }) {
                items[i].bytes = bytes
                items[i].speed = speed
            }
        case .received(let id, let url): finish(id, .received(url))
        case .sent(let id): finish(id, .sent)
        case .failed(let id, let message): finish(id, .failed(message))
        case .cancelled(let id): finish(id, .cancelled)
        }
    }

    private func finish(_ id: UUID, _ state: TransferItem.State) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        var item = items.remove(at: index)
        item.state = state
        items.insert(item, at: 0)
        items = active + finished.prefix(30)
    }

    func interrupt() {
        for item in active { finish(item.id, .cancelled) }
    }

    func remove(_ id: UUID) { items.removeAll { $0.id == id && !$0.isActive } }

    func clearFinished() { items = active }
}
