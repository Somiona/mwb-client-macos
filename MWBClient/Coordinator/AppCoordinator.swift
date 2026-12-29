import AppKit
import Observation
import UserNotifications

enum ConnectionState: String {
    case disconnected = "Disconnected"
    case starting = "Starting"
    case listening = "Waiting for peers"
    case connected = "Connected"
}

enum InputSharingState {
    case inactive, needsAccessibility, startFailed, active
}

@MainActor @Observable
final class AppCoordinator {
    let settings: SettingsStore
    let transfers = TransferPanel()
    private(set) var connectionState = ConnectionState.disconnected
    private(set) var peers: [Machine] = []
    private(set) var statuses: [String: String] = [:]
    private(set) var inputState = InputSharingState.inactive
    private(set) var accessibilityGranted = false
    var isSharingEnabled: Bool { inputState == .active }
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
        transfers.cancelTransfer = { [weak self] id in self?.node?.submit(.clipboard(.cancelTransfer(id))) }
        settings.onChange = { [weak self] old, new in
            self?.input?.preferencesChanged(from: old, to: new)
            if old.clipboard != new.clipboard {
                self?.node?.submit(.clipboard(.policy(new.clipboard)))
                self?.clipboard?.start(new.clipboard)
            }
        }
    }

    var running: Bool { connectionState != .disconnected }
    var mouseButtonCounts: MouseButtonDiagnostics.Snapshot? { node?.mouseButtons.snapshot }

    func openMainWindow() {
        presentSettings?()
        NSApp.activate(ignoringOtherApps: true)
    }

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
        case .packet(let peer, let packet, let receivedAt):
            switch packet.packageType {
            case .awake: PowerManager.shared.poke()
            case .captureScreenCommand:
                if let clipboard { Task { await clipboard.sendScreenshot(to: peer.id) } }
            default:
                if isSharingEnabled { input?.receive(packet, from: peer, receivedAt: receivedAt) }
            }
        case .clipboard(let content, let action):
            clipboard?.receive(content, action: action)
        case .clipboardFailure(let message): show(message)
        case .transfer(let change):
            let completed = transfers.update(change)
            switch change {
            case .sent: show("File sent", transfer: completed)
            case .received: show("File received", transfer: completed)
            case .failed(_, let message):
                show(completed == nil ? message : "File transfer failed", transfer: completed)
            case .started, .advanced, .cancelled: break
            }
        }
    }

    private func startSharing(_ mesh: NetworkManager) {
        let manager = ClipboardManager(submit: mesh.submit, report: { [weak self] in self?.show($0) })
        let controller = InputController(
            settings: settings, submit: { mesh.submit($0) }, switched: manager.switched)
        input = controller
        clipboard = manager
        manager.start(settings.options.clipboard)
        permissions = Task {
            while !Task.isCancelled {
                checkInputAccess()
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    func checkInputAccess(retry: Bool = false) {
        let granted = InputCapture.hasAccessibilityPermission()
        if accessibilityGranted != granted { accessibilityGranted = granted }
        guard let input else { return }
        if !granted {
            if isSharingEnabled { input.stop() }
            if inputState != .needsAccessibility { inputState = .needsAccessibility }
        } else if !isSharingEnabled && (inputState != .startFailed || retry) {
            inputState = input.start() ? .active : .startFailed
        }
    }

    private func stopSharing() {
        permissions?.cancel()
        permissions = nil
        input?.stop()
        input = nil
        inputState = .inactive
        clipboard?.stop()
        clipboard = nil
        PowerManager.shared.releaseAssertion()
    }

    func disconnect() async {
        resumeAfterSleep = false
        observation?.cancel()
        observation = nil
        transfers.interrupt()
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

    func refresh() {
        if let input { input.refreshConnections() }
        else { node?.submit(.refresh) }
    }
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

    func displaysChanged() {
        input?.displaysChanged()
        transfers.position()
    }

    func focusChanged() { input?.refreshFullscreen() }

    private func show(_ status: String, transfer: TransferItem? = nil) {
        lastActivity = status
        guard settings.options.showStatus else { return }
        mwbInfo(MWBLog.coordinator, status)
        let name = transfer?.name
        let identifier = transfer.map { "mwb-file-" + $0.id.uuidString } ?? "mwb-status"
        let center = UNUserNotificationCenter.current()
        center.getNotificationSettings { configuration in
            guard configuration.authorizationStatus == .authorized else { return }
            let content = UNMutableNotificationContent()
            content.title = name == nil ? "Mouse Without Borders" : status
            content.body = name ?? status
            UNUserNotificationCenter.current().add(
                UNNotificationRequest(identifier: identifier, content: content, trigger: nil))
        }
    }
}
