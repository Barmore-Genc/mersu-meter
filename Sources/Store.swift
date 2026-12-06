import AppKit
import Foundation
import ServiceManagement

enum LaunchAtLogin {
    static var isEnabled: Bool { SMAppService.mainApp.status == .enabled }

    static func set(_ enabled: Bool) throws {
        if enabled {
            try SMAppService.mainApp.register()
        } else {
            try SMAppService.mainApp.unregister()
        }
    }
}

@MainActor
final class Store: ObservableObject {
    @Published private(set) var states: [ProviderState] = []
    @Published private(set) var lastRefresh: Date?
    @Published private(set) var refreshing = false
    @Published private(set) var banner: String?
    @Published private(set) var cliPath: String?
    @Published private(set) var signedIn: Bool?
    @Published private(set) var statuslineActive = false
    @Published private(set) var configuredKinds: Set<String> = []
    @Published var warningColor: NSColor = Prefs.warningColor() {
        didSet {
            Prefs.setWarningColor(warningColor)
            onStatesChange?()
        }
    }

    let signIn = SignInController()
    var onStatesChange: (() -> Void)?

    private var providers: [UsageProvider] = []
    private var config = defaultConfig
    private var timer: Timer?

    var statusTitle: String {
        guard let provider = states.first(where: { !$0.windows.isEmpty }) else { return "–" }
        let parts = provider.windows.prefix(2).map { percentText($0.used) }
        return parts.isEmpty ? "–" : parts.joined(separator: " / ")
    }

    func statusAttributedTitle(font: NSFont) -> NSAttributedString {
        guard let provider = states.first(where: { !$0.windows.isEmpty }) else {
            return NSAttributedString(string: "–", attributes: [
                .font: font,
                .foregroundColor: NSColor.secondaryLabelColor,
            ])
        }

        let title = NSMutableAttributedString()
        for (index, window) in provider.windows.prefix(2).enumerated() {
            if index > 0 {
                title.append(NSAttributedString(string: " / ", attributes: [
                    .font: font,
                    .foregroundColor: NSColor.tertiaryLabelColor,
                ]))
            }
            title.append(NSAttributedString(string: percentText(window.used), attributes: [
                .font: font,
                .foregroundColor: window.needsAttention ? warningColor : NSColor.labelColor,
            ]))
        }
        return title
    }

    var launchAtLoginEnabled: Bool { LaunchAtLogin.isEnabled }

    func start() {
        cliPath = CLI.locate()
        reloadConfig()
        refreshAuth()
    }

    func reloadConfig() {
        config = loadConfig()
        providers = makeProviders(config)
        configuredKinds = Set(config.providers.map(\.kind))
        statuslineActive = ClaudeLaunch.isActive

        timer?.invalidate()
        let interval = max(15, config.refreshSeconds ?? 60)
        timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
        refresh()
    }

    func refresh() {
        guard !refreshing, !providers.isEmpty else { return }
        refreshing = true
        let providers = self.providers

        Task {
            var loaded: [String: ProviderState] = [:]
            await withTaskGroup(of: ProviderState.self) { group in
                for provider in providers {
                    group.addTask { await ProviderState.load(provider) }
                }
                for await state in group {
                    loaded[state.id] = state
                }
            }
            self.states = providers.map { loaded[$0.id] ?? ProviderState(id: $0.id, name: $0.name) }
            self.lastRefresh = Date()
            self.refreshing = false
            self.statuslineActive = ClaudeLaunch.isActive
            self.onStatesChange?()
        }
    }

    func refreshAuth() {
        guard signedIn != true, let cliPath else { return }
        Task {
            let signedIn = await Task.detached(priority: .utility) {
                ClaudeAuth.isSignedIn(cli: cliPath)
            }.value
            if let signedIn { self.signedIn = signedIn }
        }
    }

    func signInToClaudeCode() {
        guard let cliPath else {
            banner = "Claude Code was not found. Install it, or open Claude once so its copy of the CLI is available."
            return
        }
        banner = nil
        signIn.start(cli: cliPath) { [weak self] success in
            self?.signedIn = success ? true : self?.signedIn
            if success {
                self?.banner = "Signed in. Usage shows on your next Claude Code session."
                self?.refresh()
            }
        }
    }

    func copyClaudeLaunchCommand() {
        copy(ClaudeLaunch.command, afterWriting: ClaudeLaunch.settingsFile)
    }

    func copyClaudeAlias() {
        copy(ClaudeLaunch.alias, afterWriting: ClaudeLaunch.settingsFile)
    }

    private func copy(_ text: String, afterWriting settings: URL) {
        do {
            try ClaudeLaunch.writeSettingsFile()
        } catch {
            banner = "Could not write \(settings.lastPathComponent): \(error.localizedDescription)"
            return
        }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        banner = "Copied. Paste it in a terminal to start Claude Code with Meter."
    }

    // MARK: - API keys

    func hasToken(_ kind: String) -> Bool {
        TokenStore.token(for: kind)?.isEmpty == false
    }

    func saveToken(_ token: String, kind: String) throws {
        guard let spec = APICatalog.spec(for: kind) else { return }
        try TokenStore.set(token.trimmingCharacters(in: .whitespacesAndNewlines), for: spec.kind)

        var config = storedConfig() ?? defaultConfig
        if !config.providers.contains(where: { $0.kind == spec.kind }) {
            config.providers.append(ProviderConfig(kind: spec.kind, id: spec.kind, name: spec.name))
            saveConfig(config)
        }
        banner = "\(spec.name) key saved."
        reloadConfig()
    }

    func clearToken(kind: String) {
        guard let spec = APICatalog.spec(for: kind) else { return }
        TokenStore.remove(spec.kind)

        var config = storedConfig() ?? defaultConfig
        config.providers.removeAll { $0.kind == spec.kind }
        saveConfig(config)
        banner = "\(spec.name) key removed."
        reloadConfig()
    }

    func openConfig() {
        if !FileManager.default.fileExists(atPath: Paths.configFile.path) {
            _ = loadConfig()
        }
        NSWorkspace.shared.open(Paths.configFile)
    }

    func revealData() {
        _ = try? ClaudeLaunch.writeSettingsFile()
        NSWorkspace.shared.activateFileViewerSelecting([Paths.configFile, ClaudeLaunch.settingsFile])
    }

    func toggleLaunchAtLogin() {
        do {
            try LaunchAtLogin.set(!LaunchAtLogin.isEnabled)
        } catch {
            banner = "Could not change the login item: \(error.localizedDescription)"
        }
    }

    func report(_ error: Error) {
        banner = error.localizedDescription
    }
}
