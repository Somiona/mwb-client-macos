import AppKit

@MainActor
final class TrayMenu: NSObject {
    private let coordinator: AppCoordinator
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)

    init(coordinator: AppCoordinator) {
        self.coordinator = coordinator
        super.init()
        render()
    }

    private func render() {
        withObservationTracking {
            let options = coordinator.settings.options
            item.isVisible = options.showInMenuBar
            NSApp.setActivationPolicy(options.showInMenuBar && options.hideDockIcon ? .accessory : .regular)
            let connected = coordinator.connectionState == .connected
            item.button?.image = NSImage(
                systemSymbolName: connected ? "square.on.square.fill" : "square.on.square",
                accessibilityDescription: coordinator.connectionState.rawValue)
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
            _ = add("Settings…", #selector(openSettings), key: ",")
            _ = add("Quit MWB Client", #selector(quit), key: "q")
            item.menu = menu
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
    @objc func openSettings() {
        NSApp.activate(ignoringOtherApps: true)
        coordinator.presentSettings?()
    }
    @objc private func quit() { NSApp.terminate(nil) }
}
