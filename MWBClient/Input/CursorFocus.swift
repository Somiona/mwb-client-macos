import AppKit

/// Temporarily gives the parking panel the foreground, without opening the
/// settings window. Requesting activation and receiving it are separate events.
@MainActor
final class CursorFocus<Application: Equatable> {
    private let frontmost: () -> Application?
    private let isActive: () -> Bool
    private let activate: () -> Void
    private let restore: (Application) -> Void
    private var previous: Application?
    private var pending: Task<Void, Never>?
    private var returning = false

    init(
        frontmost: @escaping () -> Application?, isActive: @escaping () -> Bool,
        activate: @escaping () -> Void, restore: @escaping (Application) -> Void
    ) {
        self.frontmost = frontmost
        self.isActive = isActive
        self.activate = activate
        self.restore = restore
    }

    func begin() {
        pending?.cancel()
        returning = false
        guard !isActive(), let original = frontmost() else { return }
        // Let an immediate reversal cancel just the focus change. Keyboard
        // and mouse ownership already changed synchronously on the HID thread.
        pending = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(16))
            guard !Task.isCancelled, let self, !self.isActive(), self.frontmost() == original else { return }
            self.previous = original
            self.activate()
        }
    }

    func end() {
        pending?.cancel()
        guard previous != nil else { return }
        if isActive() {
            giveBack()
        } else {
            // The request is in flight. A late activation must not leave MWB
            // in front after landing, or hijack a later manual activation.
            returning = true
            pending = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(250))
                if !Task.isCancelled { self?.resigned() }
            }
        }
    }

    func becameActive() {
        if returning { giveBack() }
    }

    func resigned() {
        // Respect an intervening app switch, including a switch back to MWB.
        pending?.cancel()
        pending = nil
        previous = nil
        returning = false
    }

    private func giveBack() {
        guard let original = previous else { return }
        resigned()
        restore(original)
    }
}

extension CursorFocus where Application == NSRunningApplication {
    convenience init(panel: CursorPanel) {
        self.init(
            frontmost: {
                guard let app = NSWorkspace.shared.frontmostApplication, app != .current else { return nil }
                return app
            },
            isActive: { NSApp.isActive },
            activate: {
                panel.makeMain()
                panel.makeKeyAndOrderFront(nil)
                // An edge crossing has no AppKit click that would normally
                // activate an accessory app. Only request this once per visit.
                NSApp.activate(ignoringOtherApps: true)
            },
            restore: { original in
                guard !original.isTerminated, NSApp.isActive else { return }
                NSApp.yieldActivation(to: original)
                original.activate(from: .current, options: [])
            })
    }
}
