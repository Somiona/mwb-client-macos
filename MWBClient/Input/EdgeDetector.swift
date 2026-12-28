import AppKit

extension Edge {
    fileprivate var opposite: Edge {
        switch self {
        case .left: .right
        case .right: .left
        case .top: .bottom
        case .bottom: .top
        }
    }

    fileprivate func approached(by delta: CGPoint) -> Bool {
        switch self {
        case .left: delta.x < 0
        case .right: delta.x > 0
        case .top: delta.y < 0
        case .bottom: delta.y > 0
        }
    }
}

struct EdgeDetector: Sendable {
    var desktop: Desktop
    let local: Machine
    var layout: Layout
    var peers: [Machine] = []
    private(set) var destination: MachineID
    private(set) var location = CGPoint.center
    private var nextJump = ContinuousClock.Instant.now
    private var entryEdge: Edge?

    init(local: Machine, layout: Layout, desktop: Desktop) {
        self.local = local
        self.layout = layout
        self.desktop = desktop
        destination = local.id
    }

    var remote: Bool { destination != local.id && destination != .all }

    mutating func select(_ id: MachineID, at position: CGPoint, crossing edge: Edge?, now: ContinuousClock.Instant)
    {
        destination = id
        location = position.clamped
        entryEdge = remote ? edge?.opposite : nil
        nextJump = now + .milliseconds(100)
    }

    // A two-pixel inset on the source desktop can round to the very first
    // pixel on a smaller destination. Sliding along that edge is not a return.
    mutating func trackRelative(_ delta: CGPoint) {
        if entryEdge?.approached(by: delta) == true { entryEdge = nil }
    }

    mutating func track(_ point: CGPoint, delta: CGPoint) {
        if remote {
            location =
                CGPoint(
                    x: location.x + delta.x * 65535 / desktop.primary.width,
                    y: location.y + delta.y * 65535 / desktop.primary.height
                ).clamped
        } else {
            location = desktop.normalized(point)
        }
    }

    func crossing(
        at point: CGPoint, blockCorners: Bool, controlled: Bool = false,
        now: ContinuousClock.Instant = .now
    ) -> (
        id: MachineID, point: CGPoint, edge: Edge
    )? {
        guard destination != .all, now >= nextJump else { return nil }
        let virtual = remote && !controlled
        let boundary =
            virtual
            ? desktop.virtualEdge(at: location, blockCorners: blockCorners)
            : desktop.edge(at: point, blockCorners: blockCorners)
        guard let edge = boundary else { return nil }
        let machines = peers + [local]
        let current = controlled ? local.id : destination
        guard let source = machines.first(where: { $0.id == current }),
            let target = layout.neighbor(of: source.name, toward: edge, online: machines)
        else { return nil }
        let position = virtual ? location : desktop.normalized(point)
        return (target.id, desktop.landing(from: edge, at: position, virtual: virtual), edge)
    }

    // NextMachine carries a landing point without an explicit direction.
    // With wrap enabled, either edge can lead to the same machine.
    func crossing(requestedBy peer: Machine, data: MouseData, now: ContinuousClock.Instant)
        -> (id: MachineID, point: CGPoint, edge: Edge?)?
    {
        guard destination == peer.id, now >= nextJump else { return nil }
        let target = MachineID(rawValue: UInt32(bitPattern: data.wheelDelta))
        let point = data.location.clamped
        let machines = peers + [local]
        let candidates: [(Edge, CGFloat)] = [
            (.left, 65535 - point.x), (.right, point.x), (.top, 65535 - point.y), (.bottom, point.y),
        ]
        let edge = candidates.filter {
            layout.neighbor(of: peer.name, toward: $0.0, online: machines)?.id == target
        }.min { $0.1 < $1.1 }?.0
        if let entryEdge, edge == entryEdge { return nil }
        return (target, point, edge)
    }
}
