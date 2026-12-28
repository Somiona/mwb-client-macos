import AppKit

struct EdgeDetector {
    var desktop: Desktop
    var local: Machine
    var layout: Layout
    var peers: [Machine] = []
    private(set) var destination: MachineID
    private(set) var location = CGPoint.center
    private var lastJump = ContinuousClock.Instant.now - .seconds(1)

    init(local: Machine, layout: Layout, desktop: Desktop) {
        self.local = local
        self.layout = layout
        self.desktop = desktop
        destination = local.id
    }

    var remote: Bool { destination != local.id && destination != .all }

    mutating func select(_ id: MachineID, at position: CGPoint) {
        destination = id
        location = position.clamped
        lastJump = .now
    }

    mutating func track(_ point: CGPoint, delta: CGPoint) {
        if remote {
            location =
                CGPoint(
                    x: location.x + delta.x * 65535 / desktop.bounds.width,
                    y: location.y + delta.y * 65535 / desktop.bounds.height
                ).clamped
        } else {
            location = desktop.normalized(point)
        }
    }

    func crossing(at point: CGPoint, blockCorners: Bool, controlled: Bool = false) -> (
        id: MachineID, point: CGPoint
    )? {
        guard destination != .all, lastJump.duration(to: .now) >= .milliseconds(100),
            let edge = desktop.edge(at: point, blockCorners: blockCorners)
        else { return nil }
        let machines = peers + [local]
        let current = controlled ? local.id : destination
        guard let source = machines.first(where: { $0.id == current }),
            let target = layout.neighbor(of: source.name, toward: edge, online: machines)
        else { return nil }
        return (target.id, desktop.landing(from: edge, at: desktop.normalized(point)))
    }
}
