import os

// Owned by one NetworkManager. Keep totals only, never packets or event history.
final class MouseButtonDiagnostics: Sendable {
    enum Stage { case submitted, written }

    struct Counts: Equatable, Sendable {
        var submitted = 0
        var written = 0

        fileprivate mutating func add(_ count: Int, to stage: Stage) {
            switch stage {
            case .submitted: submitted += count
            case .written: written += count
            }
        }
    }

    struct Snapshot: Equatable, Sendable {
        var leftDown = Counts()
        var leftUp = Counts()
        var rightDown = Counts()
        var rightUp = Counts()
    }

    private let totals = OSAllocatedUnfairLock(initialState: Snapshot())
    var snapshot: Snapshot { totals.withLock { $0 } }

    func record(_ packet: MWBPacket, _ stage: Stage, copies: Int = 1) {
        guard packet.packageType == .mouse else { return }
        // Pointer motion, scrolling and other buttons never acquire this lock.
        switch WMMouseMessage(rawValue: packet.fields.w) {
        case .lButtonDown: totals.withLock { $0.leftDown.add(copies, to: stage) }
        case .lButtonUp: totals.withLock { $0.leftUp.add(copies, to: stage) }
        case .rButtonDown: totals.withLock { $0.rightDown.add(copies, to: stage) }
        case .rButtonUp: totals.withLock { $0.rightUp.add(copies, to: stage) }
        default: break
        }
    }
}
