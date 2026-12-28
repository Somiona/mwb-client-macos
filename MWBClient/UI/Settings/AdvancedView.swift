import SwiftUI
import UserNotifications

struct AdvancedView: View {
    @Environment(SettingsStore.self) private var settings
    @Environment(AppCoordinator.self) private var coordinator

    var body: some View {
        @Bindable var settings = settings
        Form {
            Section("Mouse") {
                Picker("Easy Mouse", selection: $settings.options.easyMouse) {
                    Text("Enabled").tag(EasyMouse.enabled)
                    Text("Hold Control").tag(EasyMouse.control)
                    Text("Hold Shift").tag(EasyMouse.shift)
                    Text("Disabled").tag(EasyMouse.disabled)
                }
                Toggle("Move mouse relatively", isOn: $settings.options.relative)
                Toggle("Invert scrolling from Windows", isOn: $settings.options.input.invertRemoteScroll)
                Toggle("Block mouse at screen corners", isOn: $settings.options.blockCorners)
                Toggle("Hide cursor when controlling another computer", isOn: $settings.options.hideCursor)
                Toggle("Draw a cursor for remote input", isOn: $settings.options.drawCursor)
                Toggle("Disable switching from full-screen apps", isOn: $settings.options.blockFullscreen)
                if settings.options.blockFullscreen {
                    TextField(
                        "Except bundle IDs", text: $settings.options.fullscreenExceptions,
                        prompt: Text("Space separated"))
                }
            }
            Section("Keyboard") {
                Picker("Windows keyboard layout", selection: $settings.options.input.keyboardLayout) {
                    Text("Automatic (follow this Mac)").tag(nil as KeyboardLayout?)
                    Text("US (ANSI)").tag(KeyboardLayout.us as KeyboardLayout?)
                    Text("Brazilian (ABNT2)").tag(KeyboardLayout.abnt2 as KeyboardLayout?)
                }
                Toggle("Swap Option and Command", isOn: $settings.options.input.swapOptionCommand)
            }
            Section {
                Picker("Control + Option", selection: $settings.options.shortcuts.functionKeys) {
                    Text("F1 – F4").tag(true)
                    Text("1 – 4").tag(false)
                }
                letter("Toggle Easy Mouse", $settings.options.shortcuts.easy)
                letter("Refresh connections", $settings.options.shortcuts.refresh)
                letter("Control all computers", $settings.options.shortcuts.all)
                letter("Lock all computers twice within ½ second", $settings.options.shortcuts.lock)
            } header: {
                Text("Shortcuts")
            } footer: {
                Text(
                    "Add Command + Control + Option to each letter. Use Control + Option + Escape to return to this Mac."
                )
            }
            Section("Network") {
                Group {
                    Toggle(isOn: $settings.options.useLegacyProtocol) {
                        Text("Use legacy protocol")
                        Text("PowerToys 0.101–0.102 only. Legacy connections lack authenticated encryption.")
                    }
                    Toggle("Same subnet only", isOn: $settings.options.sameSubnet)
                    Toggle("Validate remote IP using DNS", isOn: $settings.options.reverseDNS)
                    TextField(
                        "Name and IP mappings", text: $settings.options.mappings,
                        prompt: Text("PC-NAME 192.168.1.10"), axis: .vertical
                    )
                    .lineLimit(2...5)
                }.disabled(coordinator.running)
                Toggle("Block screen savers on other computers", isOn: $settings.options.blockScreenSaver)
                Toggle("Show transfer, clipboard and connection notifications", isOn: $settings.options.showStatus)
                    .onChange(of: settings.options.showStatus) {
                        if settings.options.showStatus {
                            UNUserNotificationCenter.current().requestAuthorization(options: .alert) { _, _ in }
                        }
                    }
            }
            Section("Diagnostics") {
                Toggle("Log connection status", isOn: $settings.options.debugLogging)
                LogConsoleView()
            }
            Section("About") {
                Link(
                    "MWB Client on GitHub",
                    destination: URL(string: "https://github.com/Somiona/mwb-client-macos")!)
                Text("Independent client for Microsoft PowerToys Mouse Without Borders.").foregroundStyle(
                    .secondary)
            }
        }.formStyle(.grouped).navigationTitle("Advanced")
    }

    private func letter(_ title: String, _ binding: Binding<String>) -> some View {
        Picker(title, selection: binding) {
            Text("Off").tag("")
            ForEach(Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ").map(String.init), id: \.self) { Text($0).tag($0) }
        }
    }
}
