import SwiftUI

struct PermissionsView: View {
    @Environment(AppCoordinator.self) private var coordinator
    @Environment(\.scenePhase) private var phase

    var body: some View {
        Form {
            Section("Accessibility") {
                let granted = coordinator.accessibilityGranted
                Label(
                    granted ? "Keyboard and mouse access granted" : "Access required for input sharing",
                    systemImage: granted ? "checkmark.circle.fill" : "lock"
                )
                .foregroundStyle(granted ? Color.green : Color.secondary)
                Button("Open Accessibility Settings", action: InputCapture.openAccessibilitySettings)
            }
            Section("Optional permissions") {
                Text(
                    "Screen Recording is only needed to answer remote screenshot requests. Desktop folder access allows incoming files."
                )
                Button("Open Privacy & Security") {
                    NSWorkspace.shared.open(
                        URL(string: "x-apple.systempreferences:com.apple.preference.security")!)
                }
            }
        }.formStyle(.grouped).navigationTitle("Permissions")
            .onAppear { coordinator.checkInputAccess() }
            .onChange(of: phase) { _, new in
                if new == .active { coordinator.checkInputAccess() }
            }
    }
}
