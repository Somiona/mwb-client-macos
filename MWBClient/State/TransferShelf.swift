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
    // The panel shows running transfers first, followed by the most recent results.
    private(set) var items: [TransferItem] = []

    var active: ArraySlice<TransferItem> { items.prefix(while: \.isActive) }
    var finished: ArraySlice<TransferItem> { items[active.endIndex...] }
    var fraction: Double? {
        let working = active
        guard !working.isEmpty else { return nil }
        let totals = working.reduce(into: (bytes: 0.0, size: 0.0)) { result, item in
            result.bytes += Double(item.bytes)
            result.size += Double(item.file.size)
        }
        return totals.size == 0 ? 0 : totals.bytes / totals.size
    }

    func update(_ event: TransferEvent) {
        switch event {
        case .started(let file): items.insert(TransferItem(file: file), at: 0)
        case .advanced(let id, let bytes, let speed):
            if let i = active.firstIndex(where: { $0.id == id }) {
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
        guard let index = active.firstIndex(where: { $0.id == id }) else { return }
        var item = items.remove(at: index)
        item.state = state
        items.insert(item, at: active.endIndex)
        if finished.count > 30 { items.removeLast() }
    }

    func interrupt() {
        for item in active { finish(item.id, .cancelled) }
    }

    func remove(_ id: UUID) { items.removeAll { $0.id == id && !$0.isActive } }

    func clearFinished() { items.removeSubrange(finished.indices) }
}
