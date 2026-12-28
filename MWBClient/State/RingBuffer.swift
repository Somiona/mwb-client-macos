/// FIFO with a logical index starting at zero. Doubling keeps the capacity
/// a power of two, so the same mask handles every wrap.
struct RingBuffer<Element: Sendable>: RandomAccessCollection, Sendable {
    private var slots = ContiguousArray<Element?>(repeating: nil, count: 16)
    private var head = 0
    private(set) var count = 0

    var startIndex: Int { 0 }
    var endIndex: Int { count }

    subscript(index: Int) -> Element {
        precondition(indices.contains(index))
        return slots[slot(index)]!
    }

    @inline(__always)
    private func slot(_ offset: Int) -> Int {
        (head + offset) & (slots.count - 1)
    }

    mutating func append(_ value: Element) {
        if count == slots.count { grow() }
        slots[slot(count)] = value
        count += 1
    }

    @discardableResult
    mutating func append(_ value: Element, keepingLast limit: Int) -> Element? {
        let evicted = count == limit ? popFirst() : nil
        append(value)
        return evicted
    }

    mutating func popFirst(when eligible: (Element) -> Bool = { _ in true }) -> Element? {
        guard let first = slots[head], eligible(first) else { return nil }
        slots[head] = nil
        head = slot(1)
        count -= 1
        return first
    }

    mutating func replaceLast(_ transform: (Element) -> Element?) -> Bool {
        guard !isEmpty else { return false }
        let tail = slot(count - 1)
        guard let merged = transform(slots[tail]!) else { return false }
        slots[tail] = merged
        return true
    }

    private mutating func grow() {
        var larger = ContiguousArray<Element?>(repeating: nil, count: slots.count * 2)
        for offset in indices { larger[offset] = slots[slot(offset)] }
        slots = larger
        head = 0
    }
}
