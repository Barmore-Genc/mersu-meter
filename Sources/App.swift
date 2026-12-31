import AppKit
import SwiftUI
import UserNotifications

@main
@MainActor
enum Meter {
    static func main() {
        // The `mersu-meter` wrapper the Settings window installs runs this same
        // binary with `--cli`, so the command shares the app's Keychain access
        // and stays in step with it.
        if let index = CommandLine.arguments.firstIndex(of: "--cli") {
            let arguments = Array(CommandLine.arguments[(index + 1)...])
            let box = ExitCode()
            let done = DispatchSemaphore(value: 0)
            Task.detached {
                box.value = await CommandLineTool.run(arguments)
                done.signal()
            }
            done.wait()
            exit(box.value)
        }

        if CommandLine.arguments.contains("--statusline") {
            StatuslineTap.run()
            exit(0)
        }

        if let index = CommandLine.arguments.firstIndex(of: "--login-item") {
            let enabled = CommandLine.arguments.count > index + 1 && CommandLine.arguments[index + 1] == "on"
            do {
                try LaunchAtLogin.set(enabled)
                print("login item: \(LaunchAtLogin.isEnabled ? "on" : "off")")
            } catch {
                print("login item: \(error.localizedDescription)")
            }
            exit(0)
        }

        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        app.run()
    }
}

private final class ExitCode: @unchecked Sendable {
    var value: Int32 = 0
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let store = Store()
    private let panel = StatusPanel()
    private var panelContent: () -> AnyView = { AnyView(EmptyView()) }
    private let settingsWindow = SettingsWindowController()
    private let logsWindow = LogsWindowController()
    private let syntheticETAWindow = SyntheticETAWindowController()
    private let chartWindow = UsageChartWindowController()
    private let alertWindow = AlertWindowController()
    private let notificationDelegate = AlertNotificationDelegate()
    private var statusItem: NSStatusItem!

    func applicationDidFinishLaunching(_ notification: Notification) {
        Log.launch()
        TokenStore.prefetch()
        NSApp.mainMenu = Self.mainMenu()
        UNUserNotificationCenter.current().delegate = notificationDelegate
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            button.target = self
            button.action = #selector(statusItemClicked)
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            button.imagePosition = .imageLeft
        }

        panelContent = { [weak self] in
            guard let self else { return AnyView(EmptyView()) }
            return AnyView(PanelView(
                store: self.store,
                openSettings: {
                    self.panel.close()
                    self.openSettings()
                }
            ))
        }

        store.onStatesChange = { [weak self] in self?.updateTitle() }
        store.onAlert = { [weak self] hits in
            guard let self else { return }
            self.alertWindow.show(hits, warningColor: self.store.warningColor)
        }
        store.start()
        Updater.shared.start()
        updateTitle()

        if CommandLine.arguments.contains("--settings") {
            openSettings()
        }
        if CommandLine.arguments.contains("--logs") {
            logsWindow.show()
        }
    }

    // An accessory app shows no menu bar, but Cmd-key editing only reaches a text
    // field through the main menu's key equivalents.
    private static func mainMenu() -> NSMenu {
        let main = NSMenu()
        let editItem = NSMenuItem()
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        let redo = edit.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        edit.addItem(.separator())
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = edit
        main.addItem(editItem)
        return main
    }

    private func updateTitle() {
        guard let button = statusItem.button else { return }
        let font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        button.attributedTitle = store.statusAttributedTitle(font: font)
        if let name = store.iconName {
            button.image = NSImage(systemSymbolName: name, accessibilityDescription: store.iconDescription)
                ?? NSImage(systemSymbolName: "gauge.with.dots.needle.67percent", accessibilityDescription: "Mersu Meter")
            button.image?.isTemplate = true
        } else {
            button.image = nil
        }
    }

    private func openSettings() {
        settingsWindow.show(store: store)
    }

    private func openLogs() {
        panel.close()
        logsWindow.show()
    }

    @objc private func statusItemClicked() {
        guard let button = statusItem.button else { return }
        if let event = NSApp.currentEvent, event.type == .rightMouseUp || event.modifierFlags.contains(.control) {
            showMenu(relativeTo: button)
            return
        }
        if panel.isVisible {
            panel.close()
        } else {
            store.refresh(.panelOpen)
            panel.show(under: button, content: panelContent())
        }
    }

    private func showMenu(relativeTo button: NSStatusBarButton) {
        let menu = NSMenu()
        menu.addItem(withTitle: "Settings…", action: #selector(settingsFromMenu), keyEquivalent: ",").target = self
        menu.addItem(withTitle: "Logs…", action: #selector(logsFromMenu), keyEquivalent: "l").target = self
        menu.addItem(withTitle: "Refresh", action: #selector(refreshFromMenu), keyEquivalent: "r").target = self
        menu.addItem(.separator())
        if store.hasToken("synthetic") {
            menu.addItem(withTitle: "Get ETA for Synthetic", action: #selector(syntheticETAFromMenu), keyEquivalent: "").target = self
        }
        menu.addItem(withTitle: "Usage Chart…", action: #selector(chartFromMenu), keyEquivalent: "").target = self
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit Mersu Meter", action: #selector(quit), keyEquivalent: "q").target = self

        statusItem.menu = menu
        button.performClick(nil)
        statusItem.menu = nil
    }

    @objc private func settingsFromMenu() { openSettings() }
    @objc private func logsFromMenu() { openLogs() }
    @objc private func refreshFromMenu() { store.refresh(.refreshButton) }
    @objc private func syntheticETAFromMenu() {
        panel.close()
        store.refresh(.syntheticETA)
        syntheticETAWindow.show(store: store)
    }
    @objc private func chartFromMenu() {
        panel.close()
        store.refresh(.chart)
        chartWindow.show(store: store)
    }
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

@MainActor
final class SyntheticETAWindowController {
    private var window: NSWindow?

    func show(store: Store) {
        let hosting = NSHostingController(rootView: SyntheticETAView(store: store))
        if let window {
            window.contentViewController = hosting
        } else {
            let created = NSWindow(contentViewController: hosting)
            created.title = "Synthetic ETA"
            created.styleMask = [.titled, .closable]
            created.isReleasedWhenClosed = false
            window = created
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.center()
        window?.makeKeyAndOrderFront(nil)
    }
}

@MainActor
final class UsageChartWindowController {
    private var window: NSWindow?

    func show(store: Store) {
        if window == nil {
            let hosting = NSHostingController(rootView: UsageChartView(store: store))
            let created = NSWindow(contentViewController: hosting)
            created.title = "Usage Chart"
            created.styleMask = [.titled, .closable, .miniaturizable, .resizable]
            created.isReleasedWhenClosed = false
            created.minSize = NSSize(width: 760, height: 460)
            created.setContentSize(NSSize(width: 940, height: 620))
            window = created
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.center()
        window?.makeKeyAndOrderFront(nil)
    }
}

@MainActor
final class LogsWindowController {
    private var window: NSWindow?

    func show() {
        if window == nil {
            let hosting = NSHostingController(rootView: LogsView())
            let created = NSWindow(contentViewController: hosting)
            created.title = "Mersu Meter Logs"
            created.styleMask = [.titled, .closable, .miniaturizable, .resizable]
            created.isReleasedWhenClosed = false
            created.setContentSize(NSSize(width: 720, height: 480))
            window = created
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.center()
        window?.makeKeyAndOrderFront(nil)
    }
}
