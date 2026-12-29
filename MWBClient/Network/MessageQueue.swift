import Foundation
import os

protocol PendingMessage: Sendable {
    func coalesced(with newer: Self) -> Self?
}

// One consumer, multiple producers. Wake the consumer on the empty-to-nonempty
// transition. The only move eligible for replacement is the unconsumed tail.
final class MessageQueue<Element: PendingMessage>: AsyncSequence, Sendable {
    private struct Buffer: Sendable {
        var pending = RingBuffer<Element>()
        var finished = false
    }

    private let buffer = OSAllocatedUnfairLock(initialState: Buffer())
    private let wake = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))

    @discardableResult
    func enqueue(_ value: Element) -> Bool {
        let result = buffer.withLock { state -> (accepted: Bool, notify: Bool) in
            guard !state.finished else { return (false, false) }
            if state.pending.replaceLast({ $0.coalesced(with: value) }) { return (true, false) }
            let count = state.pending.count
            guard count < 2048 else { return (false, false) }
            state.pending.append(value)
            return (true, count == 0)
        }
        if result.notify { wake.continuation.yield(()) }
        return result.accepted
    }

    func pop(when eligible: @Sendable (Element) -> Bool) -> Element? {
        buffer.withLock { $0.pending.popFirst(when: eligible) }
    }

    func finish(with last: Element? = nil) {
        buffer.withLock { state in
            if !state.finished, let last { state.pending.append(last) }
            state.finished = true
        }
        wake.continuation.finish()
    }

    struct Iterator: AsyncIteratorProtocol {
        let queue: MessageQueue
        var signal: AsyncStream<Void>.Iterator

        mutating func next() async -> Element? { await next(isolation: nil) }

        // Keep a pending move replaceable until the consumer is actually
        // scheduled, particularly when AppKit is busy with a window update.
        mutating func next(isolation actor: isolated (any Actor)?) async -> Element? {
            while !Task.isCancelled {
                if let value = queue.pop(when: { _ in true }) { return value }
                let ended: Bool
                if #available(macOS 15, *) {
                    ended = await signal.next(isolation: actor) == nil
                } else {
                    var legacy = queue.wake.stream.makeAsyncIterator()
                    ended = await legacy.next() == nil
                }
                if ended { return queue.pop(when: { _ in true }) }
            }
            return nil
        }
    }

    func makeAsyncIterator() -> Iterator {
        Iterator(queue: self, signal: wake.stream.makeAsyncIterator())
    }
}

extension NodeCommand: PendingMessage {
    func coalesced(with newer: NodeCommand) -> NodeCommand? {
        guard case .send(let first) = self, case .send(let second) = newer,
            let motion = first.coalescedMotion(with: second)
        else { return nil }
        return .send(motion)
    }
}

extension NodeEvent: PendingMessage {
    func coalesced(with newer: NodeEvent) -> NodeEvent? {
        guard case .packet(let sender, let first, _) = self,
            case .packet(let peer, let second, let receivedAt) = newer,
            sender.id == peer.id, let motion = first.coalescedMotion(with: second)
        else { return nil }
        return .packet(peer, motion, receivedAt: receivedAt)
    }
}
