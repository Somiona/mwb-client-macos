import AppKit

@MainActor
final class TrayMenu: NSObject {
    private let coordinator: AppCoordinator
    private var icon: TrayIcon?

    init(coordinator: AppCoordinator) {
        self.coordinator = coordinator
        super.init()
        render()
    }

    private func render() {
        withObservationTracking {
            let options = coordinator.settings.options
            let policy: NSApplication.ActivationPolicy = options.hideDockIcon ? .accessory : .regular
            if NSApp.activationPolicy() != policy { NSApp.setActivationPolicy(policy) }
            guard options.showInMenuBar else {
                if let icon { NSStatusBar.system.removeStatusItem(icon.item) }
                icon = nil
                return
            }
            if icon == nil { icon = TrayIcon(coordinator: coordinator) }
            let connected = coordinator.connectionState == .connected
            let menu = NSMenu()
            menu.autoenablesItems = false
            func add(_ title: String, _ action: Selector? = nil, key: String = "") -> NSMenuItem {
                let entry = menu.addItem(withTitle: title, action: action, keyEquivalent: key)
                entry.target = self
                entry.isEnabled = action != nil
                return entry
            }
            _ = add(coordinator.connectionState.rawValue)
            if let status = coordinator.errorMessage ?? coordinator.lastActivity { _ = add(status) }
            if connected {
                menu.addItem(.separator())
                for peer in [options.local] + coordinator.peers {
                    let entry = add("Control \(peer.name)", #selector(selectPeer(_:)))
                    entry.tag = Int(peer.id.rawValue)
                    entry.isEnabled = coordinator.isSharingEnabled
                }
                let all = add("Control all machines", #selector(selectPeer(_:)))
                all.tag = Int(MachineID.all.rawValue)
                all.isEnabled = coordinator.isSharingEnabled
            }
            menu.addItem(.separator())
            if coordinator.running {
                _ = add("Refresh connections", #selector(refresh))
                _ = add("Disconnect", #selector(disconnect))
            } else {
                let settings = coordinator.settings
                let host = add("Start listening", #selector(host))
                host.isEnabled = settings.problem(for: .host) == nil
                if settings.problem(for: .join) == nil {
                    _ = add("Connect to \(settings.target.normalized.address)", #selector(join))
                } else {
                    _ = add("Connect to a computer…", #selector(openSettings))
                }
            }
            menu.addItem(.separator())
            _ = add("File transfers…", #selector(showTransfers))
            _ = add("Settings…", #selector(openSettings), key: ",")
            _ = add("Quit MWB Client", #selector(quit), key: "q")
            icon?.item.menu = menu
        } onChange: { [weak self] in
            Task { @MainActor in self?.render() }
        }
    }

    @objc private func selectPeer(_ sender: NSMenuItem) {
        coordinator.switchTo(MachineID(rawValue: UInt32(sender.tag)))
    }
    @objc private func refresh() { coordinator.refresh() }
    @objc private func host() { coordinator.connect(.host) }
    @objc private func join() { coordinator.connect(.join) }
    @objc private func disconnect() { Task { await coordinator.disconnect() } }
    @objc private func showTransfers() { coordinator.transfers.showTray() }
    @objc private func openSettings() { coordinator.openMainWindow() }
    @objc private func quit() { NSApp.terminate(nil) }
}

@MainActor
private final class TrayIcon {
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let coordinator: AppCoordinator

    init(coordinator: AppCoordinator) {
        self.coordinator = coordinator
        render()
    }

    private func render() {
        withObservationTracking {
            if let fraction = coordinator.transfers.shelf.fraction {
                item.button?.image = Self.progressIcon(fraction)
                item.button?.toolTip =
                    "File transfers · \(fraction.formatted(.percent.precision(.fractionLength(0))))"
            } else {
                let state = coordinator.connectionState
                item.button?.image = NSImage(
                    systemSymbolName: state == .connected ? "square.on.square.fill" : "square.on.square",
                    accessibilityDescription: state.rawValue)
                item.button?.toolTip = state.rawValue
            }
        } onChange: { [weak self] in
            Task { @MainActor in self?.render() }
        }
    }

    private static func progressIcon(_ fraction: Double) -> NSImage {
        let icon = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { bounds in
            let track = NSBezierPath(ovalIn: bounds.insetBy(dx: 2, dy: 2))
            track.lineWidth = 2
            NSColor.black.withAlphaComponent(0.25).setStroke()
            track.stroke()
            let arc = NSBezierPath()
            arc.lineWidth = 2
            arc.lineCapStyle = .round
            arc.appendArc(
                withCenter: NSPoint(x: 9, y: 9), radius: 7, startAngle: 90,
                endAngle: 90 - 360 * fraction, clockwise: true)
            NSColor.black.setStroke()
            arc.stroke()
            return true
        }
        icon.isTemplate = true
        return icon
    }

}
