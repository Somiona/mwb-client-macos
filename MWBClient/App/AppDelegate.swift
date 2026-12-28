import AppKit
import UserNotifications

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    static weak var coordinator: AppCoordinator?
    private var tray: TrayMenu?
    private var terminating = false

    func applicationWillFinishLaunching(_ notification: Notification) {
        if !MWBApp.testing { UNUserNotificationCenter.current().delegate = self }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard !MWBApp.testing, let coordinator = Self.coordinator else { return }
        let workspace = NSWorkspace.shared.notificationCenter
        workspace.addObserver(
            self, selector: #selector(sleep), name: NSWorkspace.willSleepNotification, object: nil)
        workspace.addObserver(self, selector: #selector(wake), name: NSWorkspace.didWakeNotification, object: nil)
        for name in [NSWorkspace.didActivateApplicationNotification, NSWorkspace.activeSpaceDidChangeNotification]
        {
            workspace.addObserver(self, selector: #selector(focusChanged), name: name, object: nil)
        }
        NotificationCenter.default.addObserver(
            self, selector: #selector(displaysChanged),
            name: NSApplication.didChangeScreenParametersNotification, object: nil)
        tray = TrayMenu(coordinator: coordinator)
        let options = coordinator.settings.options
        if options.autoConnect { coordinator.reconnect() }
        if options.checkForUpdates { VersionChecker.shared.checkIfNeeded() }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows _: Bool) -> Bool {
        Self.coordinator?.openMainWindow()
        return false
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .list]
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse
    ) async {
        guard response.actionIdentifier == UNNotificationDefaultActionIdentifier else { return }
        let isFile = response.notification.request.identifier.hasPrefix("mwb-file-")
        await MainActor.run {
            if isFile { Self.coordinator?.transfers.showTray() } else { Self.coordinator?.openMainWindow() }
        }
    }

    @objc private func sleep() { Task { await Self.coordinator?.handleSleep() } }
    @objc private func wake() { Self.coordinator?.handleWake() }
    @objc private func displaysChanged() { Self.coordinator?.displaysChanged() }
    @objc private func focusChanged() { Self.coordinator?.focusChanged() }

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
