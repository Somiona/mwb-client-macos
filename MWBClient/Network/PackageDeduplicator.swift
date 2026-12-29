/// Both sockets for a peer share this state until the last socket retires.
struct PackageDeduplicator {
    // A burst of motion must not age a pending key release out of its window.
    private var keys = SequenceWindow()
    private var pointer = SequenceWindow()
    private var switches = SequenceWindow()
    private var lastHide: UInt32?

    // Control messages use the 50-entry window from Receiver.PreProcess.
    private var seenIDs = RingBuffer<UInt32>()
    private var seenSet: Set<UInt32> = []

    mutating func accept(_ id: UInt32, type: PackageType) -> Bool {
        switch type {
        case .keyboard: return keys.accept(id)
        case .mouse:
            guard follows(id, lastHide) else { return false }
            return pointer.accept(id)
        case .nextMachine:
            guard follows(id, lastHide) else { return false }
            return switches.accept(id)
        case .hideMouse:
            // PowerToys sends the same packet down both sockets. An unseen
            // packet in a sequence gap must not reopen a finished visit, nor
            // may a delayed HideMouse terminate a newer one.
            guard follows(id, lastHide), follows(id, pointer.newest) else { return false }
            lastHide = id
            return true
        default:
            guard seenSet.insert(id).inserted else { return false }
        }
        if let evicted = seenIDs.append(id, keepingLast: 50) { seenSet.remove(evicted) }
        return true
    }

    private func follows(_ id: UInt32, _ previous: UInt32?) -> Bool {
        guard let previous else { return true }
        return Int32(bitPattern: id &- previous) > 0
    }
}

// SkSend assigns IDs before taking the socket lock. Allow gaps to fill
// out of order, but never replay old input from a lagging second socket.
private struct SequenceWindow {
    private(set) var newest: UInt32?
    private var history: UInt64 = 0

    mutating func accept(_ id: UInt32) -> Bool {
        guard let newest else {
            self.newest = id
            history = 1
            return true
        }
        let advance = Int32(bitPattern: id &- newest)
        if advance > 0 {
            history = (history << advance) | 1
            self.newest = id
            return true
        }
        let age = advance.magnitude
        guard age < UInt64.bitWidth else { return false }
        let bit = UInt64(1) << age
        guard history & bit == 0 else { return false }
        history |= bit
        return true
    }
}
