import AppKit

struct EdgeDetector: Sendable {
    typealias Crossing = (id: MachineID, point: CGPoint, edge: Edge)

    var desktop: Desktop
    let local: Machine
    var layout: ResolvedLayout
    private(set) var destination: MachineID
    private(set) var location = CGPoint.center
    private(set) var entered = ContinuousClock.Instant.now
    private(set) var generation: UInt64 = 0
    private var motion = PointerMotion()
    private var contact = EdgeContact()

    init(local: Machine, layout: ResolvedLayout, desktop: Desktop) {
        self.local = local
        self.layout = layout
        self.desktop = desktop
        destination = local.id
    }

    var remote: Bool { destination != local.id && destination != .all }

    mutating func select(_ id: MachineID, at position: CGPoint, now: ContinuousClock.Instant) {
        contact.cancel()
        motion.beginVisit(leavingMac: !remote, now: now)
        destination = id
        location = position.clamped
        entered = now
        generation &+= 1
    }

    mutating func invalidateMotion() {
        motion = PointerMotion()
        contact.cancel()
    }

    mutating func cancelContact() {
        contact.cancel()
        // A user who has started clicking at the boundary must not be
        // switched by a queued reply to the preceding relative movement.
        if remote { motion.clearHistory() }
    }

    mutating func trackRelative(_ sample: PointerSample, now: ContinuousClock.Instant) -> CGPoint {
        motion.record(sample, local: false, relative: true, now: now)
    }

    // While controlling an absolute peer, integrate device travel in the
    // primary-screen space used by PowerToys. Never integrate a parking warp.
    mutating func track(
        _ sample: PointerSample, canCross: Bool, blockCorners: Bool, now: ContinuousClock.Instant
    ) -> Crossing? {
        let previous = remote ? desktop.virtualPixel(location) : motion.lastLocal
        let delta = motion.record(sample, local: !remote, relative: false, now: now)
        if remote {
            location = CGPoint(
                x: location.x + delta.x * 65535 / desktop.primary.width,
                y: location.y + delta.y * 65535 / desktop.primary.height
            ).clamped
        } else {
            location = desktop.normalized(sample.position)
        }
        guard canCross, let next = crossing(at: sample.position, blockCorners: blockCorners) else {
            contact.cancel()
            return nil
        }
        // Use points for distances and device movement for direction. At a
        // clamped edge the system cursor can report just the tangential axis.
        let travel = remote || next.edge.outward(sample.delta) == 0 ? delta : sample.delta
        guard contact.confirms(
            next.edge, from: previous, in: remote ? desktop.primary : desktop.bounds,
            direction: delta, travel: travel, now: now)
        else { return nil }
        return next
    }

    func crossing(at point: CGPoint, blockCorners: Bool) -> Crossing? {
        guard destination != .all else { return nil }
        let boundary = remote
            ? desktop.virtualEdge(at: location, blockCorners: blockCorners)
            : desktop.edge(at: point, blockCorners: blockCorners)
        guard let edge = boundary, let target = layout.neighbor(of: destination, toward: edge) else { return nil }
        let position = remote ? location : desktop.normalized(point)
        return (target, desktop.landing(from: edge, at: position, virtual: remote), edge)
    }

    // NextMachine carries a landing point without an explicit direction.
    // With wrap enabled, either edge can lead to the same machine.
    func crossing(requestedBy peer: Machine, data: MouseData, now: ContinuousClock.Instant) -> Crossing? {
        guard remote, destination == peer.id, data.location == data.location.clamped else { return nil }
        let target = MachineID(rawValue: UInt32(bitPattern: data.wheelDelta))
        let point = data.location
        func landingDistance(_ edge: Edge) -> CGFloat {
            switch edge {
            case .left: 65535 - point.x
            case .right: point.x
            case .top: 65535 - point.y
            case .bottom: point.y
            }
        }
        guard let edge = Edge.allCases.lazy
            .filter({ layout.neighbor(of: peer.id, toward: $0) == target })
            .min(by: { landingDistance($0) < landingDistance($1) }),
            landingDistance(edge) < 32768,
            motion.supports(edge, now: now, entered: entered)
        else { return nil }
        return (target, point, edge)
    }
}
