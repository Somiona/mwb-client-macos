import Foundation
import os

protocol PendingMessage: Sendable {
    func coalesced(with newer: Self) -> Self?
}

// One consumer, multiple producers. Wake the consumer on the empty-to-nonempty
// transition. The only move eligible for replacement is the unconsumed tail.
final class MessageQueue<Element: PendingMessage>: AsyncSequence, Sendable {
    private struct Buffer: Sendable {
        var pending: [Element?] = []
        var head = 0
        var finished = false
    }

    private let buffer = OSAllocatedUnfairLock(initialState: Buffer())
    private let wake = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))

    @discardableResult
    func enqueue(_ value: Element) -> Bool {
        let result = buffer.withLock { state -> (accepted: Bool, notify: Bool) in
            guard !state.finished else { return (false, false) }
            if let last = state.pending.last, let merged = last?.coalesced(with: value) {
                state.pending[state.pending.count - 1] = merged
                return (true, false)
            }
            let count = state.pending.count - state.head
            guard count < 2048 else { return (false, false) }
            state.pending.append(value)
            return (true, count == 0)
        }
        if result.notify { wake.continuation.yield(()) }
        return result.accepted
    }

    func pop(when eligible: @Sendable (Element) -> Bool) -> Element? {
        buffer.withLock { state in
            guard state.head < state.pending.count, let value = state.pending[state.head], eligible(value)
            else { return nil }
            state.pending[state.head] = nil
            state.head += 1
            if state.head == state.pending.count {
                state.pending.removeAll(keepingCapacity: true)
                state.head = 0
            } else if state.head >= 256 && state.head * 2 >= state.pending.count {
                state.pending.removeFirst(state.head)
                state.head = 0
            }
            return value
        }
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
        guard case .packet(let sender, let first) = self, case .packet(let peer, let second) = newer,
            sender.id == peer.id, let motion = first.coalescedMotion(with: second)
        else { return nil }
        return .packet(peer, motion)
    }
}
