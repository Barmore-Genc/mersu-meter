import AppKit
import SwiftUI

@main
@MainActor
enum Meter {
    static func main() {
        if CommandLine.arguments.contains("--statusline") {
            StatuslineTap.run()
            exit(0)
        }

        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        app.run()
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let store = Store()
    private let popover = NSPopover()
    private let settingsWindow = SettingsWindowController()
    private var statusItem: NSStatusItem!

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            button.target = self
            button.action = #selector(statusItemClicked)
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            button.image = NSImage(systemSymbolName: "gauge.with.dots.needle.67percent", accessibilityDescription: "Mersu Meter")
            button.image?.isTemplate = true
            button.imagePosition = .imageLeft
        }

        popover.contentViewController = NSHostingController(rootView: PanelView(
            store: store,
            openSettings: { [weak self] in
                self?.popover.performClose(nil)
                self?.openSettings()
            }
        ))
        popover.behavior = .transient
        popover.animates = false

        store.onStatesChange = { [weak self] in self?.updateTitle() }
        store.start()
        updateTitle()

        if CommandLine.arguments.contains("--settings") {
            openSettings()
        }
    }

    private func updateTitle() {
        guard let button = statusItem.button else { return }
        let font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        button.attributedTitle = store.statusAttributedTitle(font: font)
    }

    private func openSettings() {
        settingsWindow.show(store: store)
    }

    @objc private func statusItemClicked() {
        guard let button = statusItem.button else { return }
        if let event = NSApp.currentEvent, event.type == .rightMouseUp || event.modifierFlags.contains(.control) {
            showMenu(relativeTo: button)
            return
        }
        if popover.isShown {
            popover.performClose(nil)
        } else {
            store.refresh()
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    private func showMenu(relativeTo button: NSStatusBarButton) {
        let menu = NSMenu()
        menu.addItem(withTitle: "Settings…", action: #selector(settingsFromMenu), keyEquivalent: ",").target = self
        menu.addItem(withTitle: "Refresh", action: #selector(refreshFromMenu), keyEquivalent: "r").target = self
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit Mersu Meter", action: #selector(quit), keyEquivalent: "q").target = self

        statusItem.menu = menu
        button.performClick(nil)
        statusItem.menu = nil
    }

    @objc private func settingsFromMenu() { openSettings() }
    @objc private func refreshFromMenu() { store.refresh() }
    @objc private func quit() { NSApp.terminate(nil) }
}

@MainActor
final class SettingsWindowController {
    private var window: NSWindow?

    func show(store: Store) {
        if window == nil {
            let hosting = NSHostingController(rootView: SettingsView(store: store))
            let created = NSWindow(contentViewController: hosting)
            created.title = "Mersu Meter"
            created.styleMask = [.titled, .closable]
            created.isReleasedWhenClosed = false
            window = created
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.center()
        window?.makeKeyAndOrderFront(nil)
        window?.makeFirstResponder(nil)
    }
}
