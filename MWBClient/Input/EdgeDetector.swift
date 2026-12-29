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

    func departureGain(at now: ContinuousClock.Instant) -> CGFloat { motion.localGain(at: now) }

    mutating func select(_ id: MachineID, at position: CGPoint, gain: CGFloat? = nil, now: ContinuousClock.Instant) {
        contact.cancel()
        motion.beginVisit(departureGain: remote ? nil : gain ?? departureGain(at: now))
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

    mutating func trackLocal(
        _ sample: PointerSample, canCross: Bool, blockCorners: Bool, learnGain: Bool, now: ContinuousClock.Instant
    ) -> Crossing? {
        let previous = motion.lastLocal
        motion.recordLocal(sample, learnGain: learnGain, now: now)
        location = desktop.normalized(sample.position)
        guard canCross, let next = crossing(at: sample.position, blockCorners: blockCorners) else {
            contact.cancel()
            return nil
        }
        // At a clamped edge the system may report just the tangential axis.
        let travel = next.edge.outward(sample.delta) == 0 ? sample.deviceDelta : sample.delta
        return contact.confirms(
            next.edge, from: previous, in: desktop.bounds, direction: sample.deviceDelta, travel: travel, now: now
        ) ? next : nil
    }

    mutating func trackRelative(_ counts: CGPoint, now: ContinuousClock.Instant) {
        motion.recordRelative(counts, now: now)
    }

    // While controlling an absolute peer, integrate device travel in the
    // primary-screen space used by PowerToys. Never integrate a parking warp.
    mutating func trackAbsolute(
        _ counts: CGPoint, canCross: Bool, blockCorners: Bool, now: ContinuousClock.Instant
    ) -> Crossing? {
        let previous = location
        let delta = motion.scaled(counts)
        location = CGPoint(
            x: location.x + delta.x * 65535 / desktop.primary.width,
            y: location.y + delta.y * 65535 / desktop.primary.height
        ).clamped
        guard canCross, let edge = desktop.virtualEdge(at: location, blockCorners: blockCorners),
            let target = layout.neighbor(of: destination, toward: edge)
        else {
            contact.cancel()
            return nil
        }
        guard contact.confirms(
            edge, from: desktop.virtualPixel(previous), in: desktop.primary, direction: delta, travel: delta, now: now)
        else { return nil }
        return (target, desktop.landing(from: edge, at: location, virtual: true), edge)
    }

    func crossing(at point: CGPoint, blockCorners: Bool) -> Crossing? {
        guard destination == local.id, let edge = desktop.edge(at: point, blockCorners: blockCorners),
            let target = layout.neighbor(of: destination, toward: edge)
        else { return nil }
        return (target, desktop.landing(from: edge, at: desktop.normalized(point)), edge)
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
