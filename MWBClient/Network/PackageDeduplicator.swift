/// Both sockets for a peer share this state until the last socket retires.
struct PackageDeduplicator {
    // A burst of motion must not age a pending key release out of its window.
    private var keys = SequenceWindow()
    private var pointer = SequenceWindow()
    private var switches = SequenceWindow()

    // Control messages use the 50-entry window from Receiver.PreProcess.
    private var seenIDs: [UInt32] = []
    private var seenSet: Set<UInt32> = []
    private var index: Int = 0
    private static let capacity = 50

    mutating func accept(_ id: UInt32, type: PackageType) -> Bool {
        switch type {
        case .keyboard: return keys.accept(id)
        case .mouse: return pointer.accept(id)
        case .nextMachine: return switches.accept(id)
        default:
            guard seenSet.insert(id).inserted else { return false }
        }
        if seenIDs.count < Self.capacity {
            seenIDs.append(id)
        } else {
            let evicted = seenIDs[index]
            seenSet.remove(evicted)
            seenIDs[index] = id
            index = (index + 1) % Self.capacity
        }
        return true
    }

}

// SkSend assigns IDs before taking the socket lock. Allow gaps to fill
// out of order, but never replay old input from a lagging second socket.
private struct SequenceWindow {
    private var newest: UInt32?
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
