import Foundation

struct MachineID: RawRepresentable, Hashable, Sendable {
    let rawValue: UInt32
    static let none = MachineID(rawValue: 0)
    static let all = MachineID(rawValue: 255)
    static func random() -> Self { .init(rawValue: .random(in: 256...0x7fff_ffff)) }
}

struct Machine: Hashable, Identifiable, Sendable {
    let id: MachineID
    let name: String

    static func validName(_ name: String) -> Bool {
        (1...32).contains(name.utf8.count) && name.utf8.allSatisfy { (33...126).contains($0) && $0 != 44 }
    }

    init(id: MachineID, name: String) {
        self.id = id
        self.name = name
    }

    init(identification: MWBPacket) throws {
        let name = identification.machineName
        guard Self.validName(name), identification.src != .none, identification.src != .all else {
            throw WireError.identity
        }
        self.init(id: identification.src, name: name)
    }

    func announce(_ type: PackageType, to destination: MachineID = .all) -> MWBPacket {
        var packet = MWBPacket(type, from: id, to: destination)
        packet.machineName = name
        return packet
    }
}
