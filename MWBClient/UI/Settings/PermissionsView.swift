import SwiftUI

struct PermissionsView: View {
    var body: some View {
        Form {
            Section("Accessibility") {
                TimelineView(.periodic(from: .now, by: 2)) { _ in
                    let granted = InputCapture.hasAccessibilityPermission()
                    Label(
                        granted ? "Keyboard and mouse access granted" : "Access required for input sharing",
                        systemImage: granted ? "checkmark.circle.fill" : "lock"
                    )
                    .foregroundStyle(granted ? Color.green : Color.secondary)
                }
                Button("Open Accessibility Settings") {
                    NSWorkspace.shared.open(
                        URL(
                            string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
                        )!)
                }
            }
            Section("Optional permissions") {
                Text(
                    "Screen Recording is only needed to answer remote screenshot requests. Desktop folder access allows incoming file drops."
                )
                Button("Open Privacy & Security") {
                    NSWorkspace.shared.open(
                        URL(string: "x-apple.systempreferences:com.apple.preference.security")!)
                }
            }
        }.formStyle(.grouped).navigationTitle("Permissions")
    }
}
