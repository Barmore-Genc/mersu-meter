import AppKit
import Foundation
import ServiceManagement

enum LaunchAtLogin {
    static var status: SMAppService.Status { SMAppService.mainApp.status }
    static var isEnabled: Bool { status == .enabled }
    static var needsApproval: Bool { status == .requiresApproval }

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
    @Published private(set) var configuredKinds: Set<String> = []
    @Published private(set) var launchAtLoginEnabled = LaunchAtLogin.isEnabled

    @Published var menuBarProviderID: String? = UserDefaults.standard.string(forKey: "menuBarProvider") {
        didSet {
            UserDefaults.standard.set(menuBarProviderID, forKey: "menuBarProvider")
            onStatesChange?()
        }
    }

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

    var menuBarProvider: ProviderState? {
        if let menuBarProviderID, let match = states.first(where: { $0.id == menuBarProviderID }) {
            return match
        }
        return states.first { !$0.windows.isEmpty }
    }

    var statusTitle: String {
        guard let provider = menuBarProvider, !provider.windows.isEmpty else { return "–" }
        let parts = provider.windows.prefix(2).map { percentText($0.used) }
        return parts.isEmpty ? "–" : parts.joined(separator: " / ")
    }

    func statusAttributedTitle(font: NSFont) -> NSAttributedString {
        guard let provider = menuBarProvider, !provider.windows.isEmpty else {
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
                    .foregroundColor: NSColor.labelColor.withAlphaComponent(0.5),
                ]))
            }
            title.append(NSAttributedString(string: percentText(window.used), attributes: [
                .font: font,
                .foregroundColor: window.needsAttention ? warningColor : NSColor.labelColor,
            ]))
        }
        return title
    }

    func start() {
        do {
            let url = try ClaudeLaunch.writeSettingsFile()
            Log.info("settings file for Claude Code sessions: \(url.path), status line \(ClaudeLaunch.command)")
        } catch {
            Log.error("could not write the status line settings file, \(error.localizedDescription)")
        }
        cliPath = CLI.locate()
        Log.info("claude code cli: \(cliPath ?? "not found")")
        Power.observe { [weak self] in
            Task { @MainActor in self?.powerChanged() }
        }
        Log.info("power: \(Power.onBattery ? "battery" : "adapter")")
        reloadConfig()
        refreshAuth()
    }

    func reloadConfig() {
        config = loadConfig()
        providers = makeProviders(config)
        configuredKinds = Set(config.providers.map(\.kind))
        Log.info("config: \(config.providers.map(\.kind).joined(separator: ", ")) every \(Int(config.refreshSeconds ?? 60))s")

        timer?.invalidate()
        schedule()
        refresh(probe: true)
    }

    /// On battery the timer waits at least ten minutes, and an explicit refresh
    /// still asks right away.
    private func schedule() {
        timer?.invalidate()
        let configured = max(15, config.refreshSeconds ?? 60)
        let interval = Power.onBattery ? max(configured, 600) : configured
        Log.info("timer: every \(Int(interval))s\(Power.onBattery ? " on battery" : "")")
        timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
    }

    private func powerChanged() {
        Log.info("power: \(Power.onBattery ? "battery" : "adapter")")
        schedule()
    }

    func refresh(probe: Bool = false) {
        guard !refreshing, !providers.isEmpty else { return }
        refreshing = true
        let providers = self.providers
        let context = LoadContext(probe: probe)
        let started = Date()
        Log.info("refresh: \(providers.count) providers, \(probe ? "may ask Claude Code" : "local only")")

        Task {
            var loaded: [String: ProviderState] = [:]
            await withTaskGroup(of: ProviderState.self) { group in
                for provider in providers {
                    group.addTask { await ProviderState.load(provider, context: context) }
                }
                for await state in group {
                    loaded[state.id] = state
                }
            }
            self.states = providers.map { loaded[$0.id] ?? ProviderState(id: $0.id, name: $0.name) }
            self.lastRefresh = Date()
            self.refreshing = false
            Log.info("refresh: done in \(seconds(since: started)), menu bar \(self.statusTitle)")
            if self.signedIn != true { self.refreshAuth() }
            self.onStatesChange?()
        }
    }

    func refreshAuth() {
        guard signedIn != true, let cli = ClaudeProbe.workingCLI ?? cliPath else { return }
        Task {
            let signedIn = await Task.detached(priority: .utility) {
                ClaudeAuth.isSignedIn(cli: cli)
            }.value
            if let signedIn { self.signedIn = signedIn }
        }
    }

    func signInToClaudeCode() {
        guard let cli = ClaudeProbe.workingCLI ?? cliPath else {
            banner = "Claude Code was not found. Install it, or open Claude once so its copy of the CLI is available."
            return
        }
        banner = nil
        signIn.start(cli: cli) { [weak self] success in
            self?.signedIn = success ? true : self?.signedIn
            if success {
                self?.banner = "Signed in."
                self?.refresh(probe: true)
            }
        }
    }

    // MARK: - API keys

    func hasToken(_ kind: String) -> Bool {
        TokenStore.token(for: kind)?.isEmpty == false
    }

    func saveToken(_ token: String, kind: String) throws {
        guard let spec = APICatalog.spec(for: kind) else { return }
        try TokenStore.set(token.trimmingCharacters(in: .whitespacesAndNewlines), for: spec.kind)
        Log.refreshSecrets()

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
        Log.refreshSecrets()

        var config = storedConfig() ?? defaultConfig
        config.providers.removeAll { $0.kind == spec.kind }
        saveConfig(config)
        banner = "\(spec.name) key removed."
        reloadConfig()
    }

    func toggleLaunchAtLogin() {
        do {
            try LaunchAtLogin.set(!launchAtLoginEnabled)
            launchAtLoginEnabled = LaunchAtLogin.isEnabled
            Log.info("login item: \(launchAtLoginEnabled ? "on" : "off"), status \(String(describing: LaunchAtLogin.status))")
            if LaunchAtLogin.needsApproval {
                banner = "Allow Mersu Meter under System Settings > General > Login Items to finish turning this on."
            } else if !launchAtLoginEnabled {
                banner = "Mersu Meter no longer starts at login."
            } else {
                banner = nil
            }
        } catch {
            launchAtLoginEnabled = LaunchAtLogin.isEnabled
            Log.error("login item: \(error.localizedDescription)")
            banner = "Could not change the login item: \(error.localizedDescription)"
        }
    }

    func refreshLaunchAtLogin() {
        launchAtLoginEnabled = LaunchAtLogin.isEnabled
    }

    func report(_ error: Error) {
        banner = error.localizedDescription
    }
}
