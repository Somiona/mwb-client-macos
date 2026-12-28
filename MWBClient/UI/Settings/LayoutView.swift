import SwiftUI

struct LayoutView: View {
    @Environment(SettingsStore.self) private var settings
    @Environment(AppCoordinator.self) private var coordinator
    private var layout: Layout { settings.options.layout }
    private var local: String { settings.options.name }

    var body: some View {
        Form {
            Section {
                let columns = Array(repeating: GridItem(.flexible()), count: layout.oneRow ? 4 : 2)
                LazyVGrid(columns: columns, spacing: 12) {
                    ForEach(0..<4, id: \.self) { slot in
                        tile(slot)
                            .draggable("mwb-slot-\(slot)")
                            .dropDestination(for: String.self) { values, _ in
                                guard let marker = values.first,
                                    let source = (0...3).first(where: { marker == "mwb-slot-\($0)" })
                                else { return false }
                                edit { $0.move(source, to: slot) }
                                return true
                            }
                    }
                }.padding(.vertical, 6)
                Toggle("Devices in a single row", isOn: field(\.oneRow))
                Toggle("Wrap mouse", isOn: field(\.wrap))
            } header: {
                Text("Device arrangement")
            } footer: {
                Text(
                    "Drag a device to swap positions. Control-click it to switch, capture a screen or remove a peer."
                )
            }
        }.formStyle(.grouped).navigationTitle("Screen Layout")
    }

    private func tile(_ slot: Int) -> some View {
        let name = layout.slots[slot]
        let own = name.caseInsensitiveCompare(local) == .orderedSame
        let peer = coordinator.peers.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }
        let color: Color = own ? .accentColor : peer == nil ? .secondary : .green
        return VStack(spacing: 6) {
            Image(systemName: own ? "laptopcomputer" : "display").font(.title2).foregroundStyle(color)
            Text(name.isEmpty ? "Empty" : name).lineLimit(1).truncationMode(.middle).help(name)
            Text(own ? "This Mac" : name.isEmpty ? "Slot \(slot + 1)" : peer == nil ? "Offline" : "Online")
                .font(.caption).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, minHeight: 96)
        .background(color.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
        .contentShape(Rectangle())
        .contextMenu {
            if let peer {
                Button("Control \(name)") { coordinator.switchTo(peer.id) }.disabled(!coordinator.isSharingEnabled)
                Button("Request screenshot") { coordinator.requestScreenshot(peer) }
                    .disabled(!settings.options.clipboard.permits(.image))
            }
            if !own && !name.isEmpty {
                Button("Remove from layout", role: .destructive) { edit { $0.remove(slot) } }
            }
        }
    }

    private func edit(_ change: (inout Layout) -> Void) {
        var copy = layout
        change(&copy)
        coordinator.changeLayout(copy)
    }

    private func field(_ path: WritableKeyPath<Layout, Bool>) -> Binding<Bool> {
        Binding(get: { layout[keyPath: path] }, set: { value in edit { $0[keyPath: path] = value } })
    }
}
