import AppKit
import SwiftUI

@MainActor
final class TransferPanel {
    let shelf = TransferShelf()
    var cancelTransfer: ((UUID) -> Void)?
    private var panel: NSPanel?
    private var showTask: Task<Void, Never>?
    private var hideTask: Task<Void, Never>?
    private var manual = false
    private var hovered = false
    private var dismissed = Set<UUID>()

    func update(_ event: TransferEvent) -> TransferItem? {
        shelf.update(event)
        switch event {
        case .advanced: break
        case .started:
            hideTask?.cancel()
            if panel?.isVisible == true {
                position()
            } else if showTask == nil {
                // Skip the progress animation for files that arrive almost instantly.
                showTask = Task {
                    try? await Task.sleep(for: .milliseconds(400))
                    if !Task.isCancelled { present() }
                }
            }
        case .sent(let id), .received(let id, _), .failed(let id, _), .cancelled(let id):
            guard let completed = shelf.items.first(where: { $0.id == id }) else { return nil }
            if dismissed.remove(id) == nil { present() }
            return completed
        }
        return nil
    }

    func interrupt() {
        shelf.interrupt()
        dismissed.removeAll()
        showTask?.cancel()
        showTask = nil
        scheduleDismissal()
    }

    func showTray() {
        manual = true
        dismissed.removeAll()
        present()
    }

    private func present() {
        showTask?.cancel()
        showTask = nil
        if panel == nil { panel = makePanel() }
        position()
        panel?.orderFrontRegardless()
        scheduleDismissal()
    }

    private func makePanel() -> NSPanel {
        let window = NSPanel(
            contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.hidesOnDeactivate = false
        window.isOpaque = false
        window.hasShadow = true
        window.backgroundColor = .clear
        window.level = .floating
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        window.animationBehavior = .utilityWindow
        window.title = "File transfers"
        let view = TransferPanelView(
            shelf: shelf,
            dismiss: { [weak self] in self?.dismiss() },
            cancel: { [weak self] in self?.cancelTransfer?($0) },
            hover: { [weak self] inside in
                self?.hovered = inside
                self?.scheduleDismissal()
            },
            resize: { [weak self] in self?.position() })
        let host = NSHostingView(rootView: view)
        host.sizingOptions = []
        window.contentView = host
        return window
    }

    func position() {
        guard let panel else { return }
        let pointerScreen = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) }
        guard let screen = (panel.isVisible ? panel.screen : pointerScreen) ?? NSScreen.main else { return }
        let area = screen.visibleFrame
        let size = TransferPanelView.size(count: shelf.items.count)
        let rect = NSRect(
            x: area.maxX - size.width - 16, y: area.minY + 16,
            width: size.width, height: size.height)
        panel.setFrame(rect, display: true)
        panel.invalidateShadow()
    }

    private func scheduleDismissal() {
        hideTask?.cancel()
        guard !manual, !hovered, shelf.active.isEmpty, panel?.isVisible == true else { return }
        hideTask = Task {
            try? await Task.sleep(for: .seconds(7))
            if !Task.isCancelled { dismiss() }
        }
    }

    private func dismiss() {
        dismissed.formUnion(shelf.active.map(\.id))
        showTask?.cancel()
        showTask = nil
        hideTask?.cancel()
        panel?.orderOut(nil)
        manual = false
        hovered = false
    }
}
