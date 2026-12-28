import AppKit

struct EdgeDetector: Sendable {
    var desktop: Desktop
    let local: Machine
    var layout: Layout
    var peers: [Machine] = []
    private(set) var destination: MachineID
    private(set) var location = CGPoint.center
    private var nextJump = ContinuousClock.Instant.now

    init(local: Machine, layout: Layout, desktop: Desktop) {
        self.local = local
        self.layout = layout
        self.desktop = desktop
        destination = local.id
    }

    var remote: Bool { destination != local.id && destination != .all }

    mutating func select(_ id: MachineID, at position: CGPoint, now: ContinuousClock.Instant = .now) {
        destination = id
        location = position.clamped
        nextJump = now + .milliseconds(100)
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

    // NextMachine supplies a normalized landing position, but no display list
    // or explicit direction. With wrap enabled two edges can lead to the Mac.
    func returnEdge(from peer: Machine, at point: CGPoint) -> Edge? {
        let machines = peers + [local]
        let candidates: [(Edge, CGFloat)] = [
            (.left, 65535 - point.x), (.right, point.x), (.top, 65535 - point.y), (.bottom, point.y),
        ]
        return candidates.filter {
            layout.neighbor(of: peer.name, toward: $0.0, online: machines)?.id == local.id
        }.min { $0.1 < $1.1 }?.0
    }
}
