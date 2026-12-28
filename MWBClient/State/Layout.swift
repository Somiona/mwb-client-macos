import Foundation

enum Edge: CaseIterable, Sendable { case left, right, top, bottom }

struct Layout: Codable, Equatable, Sendable {
    private(set) var slots: [String]
    var oneRow: Bool
    var wrap: Bool

    init(_ names: [String] = [], oneRow: Bool = true, wrap: Bool = false) {
        slots = Array((names + ["", "", "", ""]).prefix(4))
        self.oneRow = oneRow
        self.wrap = wrap
    }

    func index(_ name: String) -> Int? {
        slots.firstIndex { $0.caseInsensitiveCompare(name) == .orderedSame }
    }

    mutating func include(_ name: String) {
        if index(name) == nil, let i = slots.firstIndex(of: "") { slots[i] = name }
    }

    mutating func rename(_ name: String, to replacement: String) {
        if let i = index(name) { slots[i] = replacement }
    }

    mutating func move(_ source: Int, to target: Int) {
        guard slots.indices.contains(source), slots.indices.contains(target) else { return }
        slots.swapAt(source, target)
    }

    mutating func remove(_ index: Int) { slots[index] = "" }

    func neighbor(of name: String, toward edge: Edge, online: [Machine]) -> Machine? {
        guard let start = index(name) else { return nil }
        let horizontal = edge == .left || edge == .right
        if oneRow && !horizontal { return nil }
        let stride = horizontal ? 1 : 2
        let length = oneRow ? 4 : 2
        let position = start / stride % length
        let direction = edge == .right || edge == .bottom ? 1 : -1
        for step in 1..<length {
            let next = position + direction * step
            if !wrap && !(0..<length).contains(next) { break }
            let candidate = slots[start + ((next + length) % length - position) * stride]
            if let peer = online.first(where: { $0.name.caseInsensitiveCompare(candidate) == .orderedSame }) {
                return peer
            }
        }
        return nil
    }

    var messages: [MWBPacket] {
        slots.enumerated().map { index, name in
            var packet = MWBPacket(.matrix, from: MachineID(rawValue: UInt32(index + 1)))
            if wrap { packet.type |= 2 }
            if !oneRow { packet.type |= 4 }
            packet.machineName = name
            return packet
        }
    }
}

// Only publish a complete matrix from one connection, never a mixed partial layout.
struct MatrixReceiver {
    private var names: [String] = []

    mutating func accept(_ packet: MWBPacket) -> Layout? {
        if packet.src.rawValue == 1 { names.removeAll(keepingCapacity: true) }
        guard packet.src.rawValue == names.count + 1 else { return nil }
        let name = packet.machineName
        guard
            name.isEmpty
                || (Machine.validName(name)
                    && !names.contains(where: { $0.caseInsensitiveCompare(name) == .orderedSame }))
        else { return nil }
        names.append(name)
        guard names.count == 4 else { return nil }
        defer { names.removeAll(keepingCapacity: true) }
        return Layout(names, oneRow: packet.type & 4 == 0, wrap: packet.type & 2 != 0)
    }
}
