import SwiftUI

struct ClipboardView: View {
    @Environment(SettingsStore.self) private var settings
    var body: some View {
        @Bindable var settings = settings
        Form {
            Section {
                Toggle("Share clipboard", isOn: $settings.options.clipboard.enabled)
                Group {
                    Toggle("Sync images", isOn: $settings.options.clipboard.images)
                    Toggle("Copy files and drag across screens", isOn: $settings.options.clipboard.files)
                }.disabled(!settings.options.clipboard.enabled)
            } footer: {
                Text(
                    "Share new text, rich text and HTML. Copy one local file up to 100 MB, then switch machines to paste it. Dropped files appear in Desktop/MouseWithoutBorders."
                )
            }
            Section {
                Toggle(
                    "Allow paired computers to capture my display", isOn: $settings.options.clipboard.screenshots
                )
                .disabled(!settings.options.clipboard.permits(.image))
            } footer: {
                Text("Requires Screen Recording permission. Only enable this when you trust all paired computers.")
            }
        }.formStyle(.grouped).navigationTitle("Clipboard")
    }
}
