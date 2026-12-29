import CoreGraphics
import Dispatch
import os

/// Keeps the local pointer parked for one uninterrupted visit to remote computers.
/// The HID thread only changes the target or requests a correction. Quartz warps
/// generate no input events and run independently of AppKit and network delivery.
final class CursorLock: Sendable {
    private enum Correction { case pin, beginIdle, check }

    private struct Target: Sendable {
        let point: CGPoint
        let detached: Bool
        var pending = true
        var quietTicks = 0
        var idle: Bool { quietTicks >= 10 }  // 20 ms without movement

        mutating func tick() -> Correction? {
            if detached { return .check }
            if pending {
                pending = false
                quietTicks = 0
                return .pin
            }
            if idle { return .check }
            quietTicks += 1
            return idle ? .beginIdle : nil
        }
    }

    private let target = OSAllocatedUnfairLock<Target?>(initialState: nil)
    private let queue = DispatchQueue(label: "com.mwb.client.cursor-lock", qos: .userInteractive)
    private let wake: DispatchSourceUserDataAdd
    private let timer: DispatchSourceTimer
    private let position: @Sendable () -> CGPoint?
    private let warp: @Sendable (CGPoint) -> Void

    init(
        position: @escaping @Sendable () -> CGPoint? = { CGEvent(source: nil)?.location },
        warp: @escaping @Sendable (CGPoint) -> Void = { CGWarpMouseCursorPosition($0) }
    ) {
        self.position = position
        self.warp = warp
        wake = DispatchSource.makeUserDataAddSource(queue: queue)
        timer = DispatchSource.makeTimerSource(queue: queue)
        wake.setEventHandler { [weak self] in self?.schedule() }
        timer.setEventHandler { [weak self] in self?.enforce() }
        timer.activate()
        wake.activate()
    }

    deinit {
        wake.cancel()
        timer.cancel()
    }

    func acquire(at point: CGPoint) {
        target.withLock { $0 = Target(point: point, detached: false) }
        wake.add(data: 1)
    }

    // Only a foreground owner can rely on Quartz disassociation. While the
    // system owns the lock, sample for drift without warping on every report.
    @MainActor
    func setDetached(_ detached: Bool, at point: CGPoint) {
        let changed = target.withLock { current in
            guard let active = current, active.point == point, active.detached != detached else { return false }
            current = Target(point: point, detached: detached)
            return true
        }
        if changed { wake.add(data: 1) }
    }

    func motion() {
        let notify = target.withLock { current in
            guard let active = current, !active.detached, !active.pending else { return false }
            current?.pending = true
            return active.idle
        }
        if notify { wake.add(data: 1) }
    }

    func cancel() {
        target.withLock { $0 = nil }
        wake.add(data: 1)
    }

    // Serialize the final landing behind any warp already inside WindowServer.
    // Never wait for the worker while holding the input router's lock.
    @MainActor @discardableResult
    func place(at point: CGPoint) -> Bool {
        queue.sync {
            // A new departure may have overtaken this AppKit operation.
            guard target.withLock({ $0 == nil }) else { return false }
            warp(point)
            return true
        }
    }

    private func schedule() {
        guard let detached = target.withLock({ $0?.detached }) else {
            timer.schedule(deadline: .distantFuture)
            return
        }
        if detached {
            timer.schedule(deadline: .now(), repeating: .milliseconds(40))
            return
        }
        // During motion a HID report only sets a bit. Even an 8 kHz device
        // cannot build a backlog of warps or reschedule the timer per report.
        timer.schedule(deadline: .now(), repeating: .milliseconds(2), leeway: .microseconds(125))
    }

    private func enforce() {
        let request = target.withLock { current -> (CGPoint, Correction)? in
            guard let point = current?.point, let correction = current?.tick() else { return nil }
            return (point, correction)
        }
        guard let (point, correction) = request else { return }
        if correction == .beginIdle {
            timer.schedule(deadline: .now() + .milliseconds(40), repeating: .milliseconds(40))
        }
        // An event can report the anchor even as the visible cursor escapes.
        // During motion always pin, even if the previous position looked right.
        if correction != .pin {
            guard let actual = position(), actual != point else { return }
        }
        guard target.withLock({ $0?.point == point }) else { return }
        warp(point)
    }
}
