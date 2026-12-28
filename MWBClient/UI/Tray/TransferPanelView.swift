import AppKit
import SwiftUI

struct TransferPanelView: View {
    let shelf: TransferShelf
    let dismiss: () -> Void
    let cancel: (UUID) -> Void
    let hover: (Bool) -> Void
    let resize: () -> Void
    @State private var inside = false
    @State private var dragging = false

    private static let rowHeight: CGFloat = 70
    private static let maxRows = 4
    static func size(count: Int) -> CGSize {
        CGSize(width: 360, height: 90 + rowHeight * CGFloat(min(max(count, 1), maxRows)))
    }

    var body: some View {
        let size = Self.size(count: shelf.items.count)
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "tray.full.fill").foregroundStyle(Color.accentColor)
                Text("File transfers").font(.headline)
                if !shelf.active.isEmpty {
                    Text("\(shelf.active.count) active").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button(action: dismiss) {
                    Image(systemName: "xmark.circle.fill").font(.system(size: 16))
                        .foregroundStyle(.secondary)
                }.buttonStyle(.plain).help("Hide transfers").accessibilityLabel("Hide transfers")
            }.frame(height: 46).padding(.horizontal, 16)

            Divider()
            Group {
                if shelf.items.isEmpty {
                    Text("No recent files").foregroundStyle(.secondary)
                } else if shelf.items.count > Self.maxRows {
                    ScrollView { rows }
                } else {
                    rows
                }
            }.frame(height: size.height - 90)
            Divider()
            HStack {
                Button {
                    FileInbox.open()
                } label: {
                    Label("Open folder", systemImage: "folder")
                }.help("Open Desktop/MWB")
                Spacer()
                Button("Clear") { shelf.clearFinished() }
                    .disabled(shelf.finished.isEmpty)
                    .help("Clear finished transfers")
            }.padding(.horizontal, 16).frame(height: 42).buttonStyle(.borderless)
        }
        .frame(width: size.width, height: size.height)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(.primary.opacity(0.12)))
        .onHover {
            inside = $0
            hover(inside || dragging)
        }
        .onChange(of: shelf.items.count) { resize() }
    }

    private var rows: some View {
        VStack(spacing: 0) {
            ForEach(shelf.items) { item in
                TransferRow(item: item, cancel: { cancel(item.id) }, remove: { shelf.remove(item.id) }) {
                    dragging = $0
                    hover(inside || dragging)
                }
                .frame(height: Self.rowHeight)
            }
        }.padding(.horizontal, 8)
    }
}

private struct TransferRow: View {
    let item: TransferItem
    let cancel: () -> Void
    let remove: () -> Void
    let dragging: (Bool) -> Void
    @State private var highlighted = false

    private var incoming: Bool { item.file.direction == .incoming }

    var body: some View {
        HStack(spacing: 10) {
            HStack(spacing: 10) {
                icon.frame(width: 36, height: 36)
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(verbatim: item.name).fontWeight(.medium)
                            .lineLimit(1).truncationMode(.middle)
                        if item.isActive {
                            Spacer(minLength: 4)
                            Text(item.fraction, format: .percent.precision(.fractionLength(0)))
                                .font(.caption).monospacedDigit()
                        }
                    }
                    detail
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            .overlay {
                if case .received(let url) = item.state {
                    DraggableFile(url: url, remove: remove, dragging: dragging)
                        .help("Drag to copy or double-click to open")
                }
            }
            action
        }
        .padding(.horizontal, 8).frame(height: 62)
        .background(.primary.opacity(highlighted ? 0.06 : 0), in: RoundedRectangle(cornerRadius: 10))
        .onHover { highlighted = $0 }
    }

    @ViewBuilder private var icon: some View {
        switch item.state {
        case .received(let url):
            Image(nsImage: NSWorkspace.shared.icon(forFile: url.path))
                .resizable().scaledToFit()
        case .failed:
            Image(systemName: "exclamationmark.triangle.fill").font(.title).foregroundStyle(.orange)
        case .cancelled:
            Image(systemName: "xmark.circle").font(.title).foregroundStyle(.secondary)
        case .sent:
            Image(systemName: "checkmark.circle.fill").font(.title).foregroundStyle(.green)
        case .transferring:
            Image(systemName: incoming ? "arrow.down.circle.fill" : "arrow.up.circle.fill")
                .font(.title).foregroundStyle(Color.accentColor)
                .accessibilityLabel(incoming ? "Receiving" : "Sending")
        }
    }

    @ViewBuilder private var detail: some View {
        Group {
            switch item.state {
            case .transferring:
                ProgressView(value: item.fraction).progressViewStyle(.linear).tint(Color.accentColor)
                HStack(spacing: 5) {
                    Text(incoming ? "From \(item.file.peer)" : "To \(item.file.peer)").truncationMode(.middle)
                    Spacer(minLength: 2)
                    Text(progressLabel).monospacedDigit().layoutPriority(1)
                }
            case .received:
                Text("From \(item.file.peer) · \(bytes(item.file.size))")
            case .sent:
                Text("Sent to \(item.file.peer) · \(bytes(item.file.size))")
            case .failed(let message):
                Text(message).help(message).foregroundStyle(.orange)
            case .cancelled:
                Text("Cancelled")
            }
        }.font(.caption).foregroundStyle(.secondary).lineLimit(1)
    }

    private var progressLabel: String {
        if item.bytes == item.file.size { return "Finishing…" }
        if item.speed == 0 { return bytes(item.file.size) }
        let seconds = Int(ceil(Double(item.file.size - item.bytes) / item.speed))
        let eta = seconds >= 60 ? "\(seconds / 60)m \(seconds % 60)s" : "\(seconds)s"
        return "\(bytes(Int(item.speed)))/s · \(eta) left"
    }

    private func bytes(_ count: Int) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(count), countStyle: .file)
    }

    private var action: some View {
        let label: String
        let symbol: String
        let perform: () -> Void
        switch item.state {
        case .transferring:
            (label, symbol, perform) = ("Cancel transfer", "stop.circle", cancel)
        case .received(let url):
            (label, symbol, perform) = (
                "Show in Finder", "magnifyingglass",
                {
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                }
            )
        default:
            (label, symbol, perform) = ("Remove from tray", "xmark", remove)
        }
        return Button(action: perform) {
            Image(systemName: symbol).frame(width: 24, height: 24)
        }.buttonStyle(.borderless).help(label).accessibilityLabel(label)
    }
}

extension FileInbox {
    @MainActor static func open() {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            NSWorkspace.shared.open(directory)
        } catch {
            NSAlert(error: error).runModal()
        }
    }
}
