import ServiceManagement
import SwiftUI

struct ConnectionView: View {
    @Environment(AppCoordinator.self) private var coordinator
    @Environment(SettingsStore.self) private var settings
    @State private var showHostKey = false
    @State private var showTargetKey = false
    @State private var loginError: String?
    @State private var confirmNewKey = false

    var body: some View {
        Form {
            hostSection
            targetSection
            inputWarning
            connections
            appBehavior
        }
        .formStyle(.grouped)
        .navigationTitle("Connection")
        .onDisappear { hideKeys() }
    }

    private var hostSection: some View {
        Section("Host on this Mac") {
            TextField("This Mac", text: Binding(get: { settings.options.name }, set: { settings.rename($0) }))
                .disabled(coordinator.running)
            LabeledContent("Pairing key") {
                if showHostKey {
                    Text(verbatim: settings.hostKey).monospaced().textSelection(.enabled)
                } else {
                    Text("••••••••••••••••").accessibilityLabel("Hidden")
                }
                revealButton($showHostKey, key: "pairing key")
                Button("New key") { confirmNewKey = true }
                    .disabled(coordinator.running)
                    .confirmationDialog(
                        "Replace this Mac’s pairing key?", isPresented: $confirmNewKey, titleVisibility: .visible
                    ) {
                        Button("Replace key", role: .destructive) {
                            settings.newHostKey()
                            showHostKey = true
                        }
                    } message: {
                        Text("Reconnect other computers with the new key.")
                    }
            }
            if !coordinator.running {
                HStack {
                    Text(
                        settings.problem(for: .host)
                            ?? "Use this Mac’s name and pairing key on the other computer."
                    )
                    .font(.callout).foregroundStyle(.secondary)
                    Spacer()
                    Button("Start listening") { start(.host) }
                        .disabled(settings.problem(for: .host) != nil)
                }
            }
        }
    }

    private var targetSection: some View {
        @Bindable var settings = settings
        return Section("Connect to another computer") {
            TextField(
                "Hostname or IP",
                text: Binding(get: { settings.target.address }, set: { settings.editTargetAddress($0) }),
                prompt: Text("Computer name or IP address")
            )
            .disabled(coordinator.running)
            HStack {
                if showTargetKey {
                    TextField(
                        "Security key", text: $settings.target.securityKey,
                        prompt: Text("Key from the other computer"))
                } else {
                    SecureField(
                        "Security key", text: $settings.target.securityKey,
                        prompt: Text("Key from the other computer"))
                }
                revealButton($showTargetKey, key: "security key")
            }
            .disabled(coordinator.running)
            .onSubmit { start(.join) }
            if !coordinator.running {
                HStack {
                    Text(settings.problem(for: .join) ?? "The security key is saved separately in Keychain.")
                        .font(.callout).foregroundStyle(.secondary)
                    Spacer()
                    Button("Connect") { start(.join) }
                        .buttonStyle(.borderedProminent)
                        .disabled(settings.problem(for: .join) != nil)
                }
            }
        }
    }

    private func revealButton(_ visible: Binding<Bool>, key: String) -> some View {
        let label = visible.wrappedValue ? "Hide " + key : "Show " + key
        return Button {
            visible.wrappedValue.toggle()
        } label: {
            Image(systemName: visible.wrappedValue ? "eye.slash" : "eye")
        }
        .buttonStyle(.borderless)
        .accessibilityLabel(label)
        .help(label)
    }

    private func hideKeys() {
        showHostKey = false
        showTargetKey = false
    }

    private func start(_ mode: PairingMode) {
        hideKeys()
        coordinator.connect(mode)
    }

    @ViewBuilder private var inputWarning: some View {
        switch coordinator.inputState {
        case .needsAccessibility:
            Section {
                LabeledContent {
                    Button("Open Accessibility Settings", action: InputCapture.openAccessibilitySettings)
                } label: {
                    Label("Allow keyboard and mouse access", systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                }
            }
        case .startFailed:
            Section {
                LabeledContent {
                    Button("Retry") { coordinator.checkInputAccess(retry: true) }
                } label: {
                    Label("Input sharing failed to start", systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                }
            }
        case .active, .inactive: EmptyView()
        }
    }

    private var connections: some View {
        Section("Connections") {
            HStack {
                Text(coordinator.connectionState.rawValue)
                Spacer()
                if coordinator.running {
                    Text(settings.options.lastMode == .host ? "Hosting" : settings.target.address)
                        .foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    Button("Refresh") { coordinator.refresh() }
                    Button("Disconnect") { Task { await coordinator.disconnect() } }
                }
            }
            if let warning = settings.storageWarning { Text(warning).foregroundStyle(.orange) }
            if let error = coordinator.errorMessage { Text(error).foregroundStyle(.red) }
            ForEach(coordinator.statuses.keys.sorted(), id: \.self) { name in
                LabeledContent(name, value: coordinator.statuses[name] ?? "")
            }
            if let status = coordinator.lastActivity { Text(status).foregroundStyle(.secondary) }
        }
    }

    private var appBehavior: some View {
        @Bindable var settings = settings
        return Section("App behavior") {
            Toggle("Auto-connect on launch", isOn: $settings.options.autoConnect)
            Toggle(
                "Start at login",
                isOn: Binding(get: { settings.options.startAtLogin }, set: { setLoginItem($0) }))
            if let loginError { Text(loginError).foregroundStyle(.red) }
            Toggle("Show in menu bar", isOn: $settings.options.showInMenuBar)
            Toggle("Hide Dock icon", isOn: $settings.options.hideDockIcon)
            Toggle("Check for updates", isOn: $settings.options.checkForUpdates)
            if settings.options.checkForUpdates {
                if let url = VersionChecker.shared.releaseURL,
                    let version = VersionChecker.shared.latestVersion
                {
                    Link("Download \(version)", destination: url)
                } else if VersionChecker.shared.hasFailed {
                    Button("Retry update check") { VersionChecker.shared.checkIfNeeded() }
                }
            }
        }
    }

    private func setLoginItem(_ enabled: Bool) {
        do {
            if enabled { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            settings.options.startAtLogin = enabled
            loginError = nil
        } catch { loginError = error.localizedDescription }
    }
}
