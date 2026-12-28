import AppKit

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    static weak var coordinator: AppCoordinator?
    private var tray: TrayMenu?
    private var terminating = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard !MWBApp.testing, let coordinator = Self.coordinator else { return }
        let workspace = NSWorkspace.shared.notificationCenter
        workspace.addObserver(
            self, selector: #selector(sleep), name: NSWorkspace.willSleepNotification, object: nil)
        workspace.addObserver(self, selector: #selector(wake), name: NSWorkspace.didWakeNotification, object: nil)
        NotificationCenter.default.addObserver(
            self, selector: #selector(displaysChanged),
            name: NSApplication.didChangeScreenParametersNotification, object: nil)
        tray = TrayMenu(coordinator: coordinator)
        let options = coordinator.settings.options
        if options.autoConnect { coordinator.reconnect() }
        if options.checkForUpdates { VersionChecker.shared.checkIfNeeded() }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { tray?.openSettings() }
        return true
    }

    @objc private func sleep() { Task { await Self.coordinator?.handleSleep() } }
    @objc private func wake() { Self.coordinator?.handleWake() }
    @objc private func displaysChanged() { Self.coordinator?.displaysChanged() }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let coordinator = Self.coordinator, coordinator.running else { return .terminateNow }
        if !terminating {
            terminating = true
            Task {
                await coordinator.disconnect()
                sender.reply(toApplicationShouldTerminate: true)
            }
        }
        return .terminateLater
    }
}
