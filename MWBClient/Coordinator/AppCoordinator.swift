import AppKit
import Observation
import UserNotifications

enum ConnectionState: String {
    case disconnected = "Disconnected"
    case starting = "Starting"
    case listening = "Waiting for peers"
    case connected = "Connected"
}

@MainActor @Observable
final class AppCoordinator {
    let settings: SettingsStore
    private(set) var connectionState = ConnectionState.disconnected
    private(set) var peers: [Machine] = []
    private(set) var statuses: [String: String] = [:]
    private(set) var isSharingEnabled = false
    private(set) var errorMessage: String?
    private(set) var lastActivity: String?
    private var resumeAfterSleep = false
    private var node: NetworkManager?
    private var input: InputController?
    private var clipboard: ClipboardManager?
    private var observation: Task<Void, Never>?
    private var permissions: Task<Void, Never>?

    @ObservationIgnored var presentSettings: (() -> Void)?

    init(settings: SettingsStore) {
        self.settings = settings
        settings.onChange = { [weak self] old, new in
            if old.clipboard != new.clipboard {
                self?.node?.submit(.clipboard(.policy(new.clipboard)))
                self?.clipboard?.start(new.clipboard)
            }
        }
    }

    var running: Bool { connectionState != .disconnected }

    func reconnect() {
        if let mode = settings.options.lastMode { connect(mode) }
    }

    func connect(_ mode: PairingMode) {
        guard !running, settings.problem(for: mode) == nil else { return }
        let config = settings.prepare(mode)
        let mesh = NetworkManager(config, layout: settings.options.layout)
        node = mesh
        connectionState = .starting
        errorMessage = nil
        statuses.removeAll()
        observation = Task {
            do {
                try await mesh.start()
                for await event in mesh.events {
                    guard !Task.isCancelled else { break }
                    await process(event, mesh)
                }
            } catch { await failed(error.localizedDescription) }
        }
    }

    private func process(_ event: NodeEvent, _ mesh: NetworkManager) async {
        switch event {
        case .listening: connectionState = .listening
        case .failure(let message): await failed(message)
        case .status(let name, let status):
            if settings.options.debugLogging { mwbInfo(MWBLog.network, status) }
            if !peers.contains(where: { $0.name == name }) || status == "Disconnected" {
                statuses[name] = status
            }
        case .peers(let online, let layout):
            let previous = peers
            peers = online
            connectionState = online.isEmpty ? .listening : .connected
            settings.options.layout = layout
            if online.isEmpty {
                stopSharing()
            } else {
                if previous.isEmpty { startSharing(mesh) }
                input?.update(online, layout: layout)
                statuses[mesh.config.seed] = nil
                for peer in online { statuses[peer.name] = "Connected" }
            }
            if online != previous { show("\(online.count) remote machine(s) connected") }
        case .packet(let peer, let packet):
            switch packet.packageType {
            case .awake: PowerManager.shared.poke()
            case .captureScreenCommand:
                if let clipboard { Task { await clipboard.sendScreenshot(to: peer.id) } }
            default:
                if isSharingEnabled { input?.receive(packet, from: peer) }
            }
        case .clipboard(let content, let action):
            clipboard?.receive(content, action: action)
        case .clipboardFailure(let message): show(message)
        case .transferred: show("Transfer complete")
        }
    }

    private func startSharing(_ mesh: NetworkManager) {
        let manager = ClipboardManager(submit: mesh.submit, report: { [weak self] in self?.show($0) })
        let controller = InputController(settings: settings, submit: mesh.submit, switched: manager.switched)
        input = controller
        clipboard = manager
        manager.start(settings.options.clipboard)
        permissions = Task {
            while !Task.isCancelled {
                let permitted = InputCapture.hasAccessibilityPermission()
                if permitted && !isSharingEnabled { isSharingEnabled = controller.start() }
                if !permitted && isSharingEnabled {
                    controller.stop()
                    isSharingEnabled = false
                }
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    private func stopSharing() {
        permissions?.cancel()
        permissions = nil
        input?.stop()
        input = nil
        isSharingEnabled = false
        clipboard?.stop()
        clipboard = nil
        PowerManager.shared.releaseAssertion()
    }

    func disconnect() async {
        resumeAfterSleep = false
        observation?.cancel()
        observation = nil
        stopSharing()
        let previous = node
        node = nil
        peers.removeAll()
        statuses.removeAll()
        lastActivity = nil
        errorMessage = nil
        connectionState = .disconnected
        await previous?.stop()
    }

    private func failed(_ message: String) async {
        await disconnect()
        errorMessage = message
    }

    func refresh() { node?.submit(.refresh) }
    func switchTo(_ id: MachineID) { input?.switchTo(id) }
    func requestScreenshot(_ peer: Machine) { node?.submit(.send(MWBPacket(.captureScreenCommand, to: peer.id))) }

    func changeLayout(_ layout: Layout) {
        settings.options.layout = layout
        input?.update(peers, layout: layout)
        node?.submit(.layout(layout))
    }

    func handleSleep() async {
        let active = running
        await disconnect()
        resumeAfterSleep = active
    }

    func handleWake() {
        if resumeAfterSleep {
            resumeAfterSleep = false
            reconnect()
        }
    }

    func displaysChanged() { input?.displaysChanged() }

    private func show(_ status: String) {
        lastActivity = status
        guard settings.options.showStatus else { return }
        mwbInfo(MWBLog.coordinator, status)
        let center = UNUserNotificationCenter.current()
        center.getNotificationSettings { configuration in
            guard configuration.authorizationStatus == .authorized else { return }
            let content = UNMutableNotificationContent()
            content.title = "Mouse Without Borders"
            content.body = status
            UNUserNotificationCenter.current().add(
                UNNotificationRequest(identifier: "mwb-status", content: content, trigger: nil))
        }
    }
}
