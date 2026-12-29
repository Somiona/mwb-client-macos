import CoreGraphics
import Foundation

extension Edge {
    func outward(_ delta: CGPoint) -> CGFloat {
        switch self {
        case .left: -delta.x
        case .right: delta.x
        case .top: -delta.y
        case .bottom: delta.y
        }
    }

    func distance(from point: CGPoint, in rect: CGRect) -> CGFloat {
        switch self {
        case .left: point.x - rect.minX
        case .right: rect.maxX - 1 - point.x
        case .top: point.y - rect.minY
        case .bottom: rect.maxY - 1 - point.y
        }
    }
}

/// One history per visit. Never use CGEvent timestamps to decide whether to
/// deliver input. A tap can see zero or non-monotonic timestamps after a warp.
struct PointerMotion: Sendable {
    private struct Sample: Sendable {
        let time: ContinuousClock.Instant
        let delta: CGPoint
        let gain: CGFloat?
    }

    private var history = RingBuffer<Sample>()
    private var gain: CGFloat = 1
    private var cursorOnlyReports = 0
    private(set) var lastLocal: CGPoint?
    static let confirmation: Duration = .milliseconds(10)

    mutating func beginVisit(leavingMac: Bool, now: ContinuousClock.Instant) {
        // Learn the user's points per device count only while the cursor is
        // free. While parked, cursor deltas can include the whole warp.
        if leavingMac {
            var sum: CGFloat = 0
            var count = 0
            for sample in history where now - sample.time < .milliseconds(100) {
                if let scale = sample.gain {
                    sum += scale
                    count += 1
                }
            }
            gain = count == 0 ? 1 : sum / CGFloat(count)
        }
        clearHistory()
        lastLocal = nil
        cursorOnlyReports = 0
    }

    mutating func clearHistory() {
        while history.popFirst() != nil {}
    }

    mutating func record(
        _ sample: PointerSample, local: Bool, relative: Bool, now: ContinuousClock.Instant
    ) -> CGPoint {
        let raw = sample.deviceDelta
        let cursor = sample.delta
        var scale: CGFloat?
        if raw != .zero {
            cursorOnlyReports = 0
            if local, let last = lastLocal {
                let travel = CGPoint(x: sample.position.x - last.x, y: sample.position.y - last.y)
                // Exclude clamped motion, synthetic jumps and a reversal on either axis.
                if travel.distance(to: cursor) < 1.5, raw.x * cursor.x >= 0, raw.y * cursor.y >= 0 {
                    let factor = (raw.x * cursor.x + raw.y * cursor.y) / (raw.x * raw.x + raw.y * raw.y)
                    if (0.125...8).contains(factor) { scale = factor }
                }
            }
        } else if cursor != .zero {
            cursorOnlyReports = min(2, cursorOnlyReports + 1)
        }
        // Do not let a single cursor-only warp drive the peer. Fall back on
        // sustained input if the user changes to a cursor-only device.
        let motion = cursorOnlyReports == 2 ? cursor : raw
        if local { lastLocal = sample.position }
        if motion != .zero {
            history.append(Sample(time: now, delta: motion, gain: scale), keepingLast: 16)
        }
        if local || relative || raw == .zero { return motion }
        return CGPoint(x: raw.x * gain, y: raw.y * gain)
    }

    /// NextMachine has no correlation ID for the move that prompted it.
    /// Require fresh motion toward the requested exit, including on wrap.
    func supports(_ edge: Edge, now: ContinuousClock.Instant, entered: ContinuousClock.Instant) -> Bool {
        guard let last = history.last(where: { $0.time <= now }), now - last.time <= .milliseconds(150),
            edge.outward(last.delta) > 0,
            !history.contains(where: { $0.time > now && edge.outward($0.delta) < 0 })
        else { return false }
        if last.time - entered >= Self.confirmation { return true }
        var distance: CGFloat = 0
        for sample in history.reversed() where sample.time <= now {
            let amount = edge.outward(sample.delta)
            if amount < 0 { break }
            distance += amount
        }
        return distance >= 2
    }
}

struct EdgeContact: Sendable {
    private var contact: (edge: Edge, since: ContinuousClock.Instant)?

    mutating func cancel() { contact = nil }

    /// Reaching the last pixel still allows a local click. Confirm only on
    /// outward movement, immediately for clear overtravel, or after a short
    /// contact for a slow push. No timer can switch a stationary pointer.
    mutating func confirms(
        _ edge: Edge, from previous: CGPoint?, in bounds: CGRect, direction: CGPoint,
        travel: CGPoint, now: ContinuousClock.Instant
    ) -> Bool {
        guard edge.outward(direction) > 0, edge.outward(travel) > 0 else {
            contact = nil
            return false
        }
        let since = contact.flatMap { $0.edge == edge ? $0.since : nil } ?? now
        contact = (edge, since)
        guard let previous else { return false }
        let distance = max(0, edge.distance(from: previous, in: bounds))
        let beyond = edge.outward(travel) - distance
        guard beyond > 0.001 else { return false }
        return beyond >= 2 || now - since >= PointerMotion.confirmation
    }
}
