import AppKit
import SwiftUI

/// A panel placed by hand under the status item, because NSPopover's own
/// anchoring from a menu bar item lands wherever it likes.
@MainActor
final class StatusPanel {
    private var panel: NSPanel?
    private var outsideClick: Any?

    var isVisible: Bool { panel?.isVisible ?? false }

    func toggle(under button: NSStatusBarButton, content: some View) {
        if isVisible {
            close()
        } else {
            show(under: button, content: content)
        }
    }

    func show(under button: NSStatusBarButton, content: some View) {
        guard let itemWindow = button.window else { return }
        close()

        let hosting = NSHostingView(rootView: AnyView(content))
        hosting.layoutSubtreeIfNeeded()
        var size = hosting.fittingSize
        if size.width < 1 || size.height < 1 {
            size = NSSize(width: 320, height: 260)
        }
        hosting.frame = NSRect(origin: .zero, size: size)

        let panel = NSPanel(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .statusBar
        panel.isMovable = false
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.contentView = hosting
        self.panel = panel

        let item = itemWindow.convertToScreen(button.convert(button.bounds, to: nil))
        let screen = itemWindow.screen ?? NSScreen.main
        let visible = screen?.visibleFrame ?? item

        var x = item.midX - size.width / 2
        x = min(max(x, visible.minX + 4), visible.maxX - size.width - 4)
        let y = min(item.minY - size.height - 4, visible.maxY - size.height)

        panel.setFrameOrigin(NSPoint(x: x, y: y))
        panel.orderFrontRegardless()
        NSApp.activate(ignoringOtherApps: true)

        outsideClick = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            guard let self, let panel = self.panel else { return }
            if !panel.frame.contains(NSEvent.mouseLocation) {
                self.close()
            }
        }
    }

    func close() {
        if let outsideClick {
            NSEvent.removeMonitor(outsideClick)
            self.outsideClick = nil
        }
        panel?.orderOut(nil)
        panel = nil
    }
}
