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
    @Published private(set) var claudeEnabled = Prefs.claudeEnabled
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
    /// When a window's used share last moved, which is how the meter knows someone
    /// is working and worth watching closely.
    private var lastChange: Date?

    var menuBarProvider: ProviderState? {
        if let menuBarProviderID, let match = states.first(where: { $0.id == menuBarProviderID }) {
            return match
        }
        return states.first { !$0.windows.isEmpty } ?? states.first
    }

    var statusTitle: String {
        guard let provider = menuBarProvider else { return "–" }
        guard !provider.windows.isEmpty else { return provider.shortError ?? "–" }
        let parts = provider.windows.prefix(2).map { percentText($0.used) }
        return parts.isEmpty ? "–" : parts.joined(separator: " / ")
    }

    func statusAttributedTitle(font: NSFont) -> NSAttributedString {
        guard let provider = menuBarProvider else { return placeholder(font) }
        guard !provider.windows.isEmpty else {
            return NSAttributedString(string: provider.shortError ?? "–", attributes: [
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

    private func placeholder(_ font: NSFont) -> NSAttributedString {
        NSAttributedString(string: "–", attributes: [
            .font: font,
            .foregroundColor: NSColor.secondaryLabelColor,
        ])
    }

    func start() {
        if claudeEnabled {
            do {
                let url = try ClaudeLaunch.writeSettingsFile()
                Log.info("settings file for Claude Code sessions: \(url.path), status line \(ClaudeLaunch.command)")
            } catch {
                Log.error("could not write the status line settings file, \(error.localizedDescription)")
            }
            cliPath = CLI.locate()
            Log.info("claude code cli: \(cliPath ?? "not found")")
        } else {
            Log.info("claude: off, not looking for Claude Code")
        }
        Power.observe { [weak self] in
            Task { @MainActor in self?.powerChanged() }
        }
        Log.info("power: \(Power.onBattery ? "battery" : "adapter")")
        reloadConfig()
    }

    func reloadConfig() {
        config = loadConfig()
        let entries = config.providers.filter { claudeEnabled || $0.kind != "claude" }
        providers = makeProviders(MeterConfig(refreshSeconds: config.refreshSeconds, providers: entries))
        let known = Set(providers.map(\.id))
        states.removeAll { !known.contains($0.id) }
        onStatesChange?()
        let kinds = entries.map(\.kind).joined(separator: ", ")
        Log.info("config: \(kinds.isEmpty ? "nothing to watch" : kinds)")

        timer?.invalidate()
        schedule()
        refresh(probe: true)
    }

    func setClaudeEnabled(_ enabled: Bool) {
        guard enabled != claudeEnabled else { return }
        claudeEnabled = enabled
        Prefs.claudeEnabled = enabled
        banner = nil

        var config = storedConfig() ?? defaultConfig
        if enabled {
            if !config.providers.contains(where: { $0.kind == "claude" }) {
                config.providers.insert(ProviderConfig(kind: "claude", id: "claude", name: "Claude"), at: 0)
                saveConfig(config)
            }
            Log.info("claude: on")
            cliPath = CLI.locate()
            Log.info("claude code cli: \(cliPath ?? "not found")")
            if (try? ClaudeLaunch.writeSettingsFile()) == nil {
                Log.error("could not write the status line settings file")
            }
            signedIn = nil
            refreshAuth()
        } else {
            Log.info("claude: off, not polling it")
            ClaudeProbe.forget()
            cliPath = nil
            signedIn = nil
        }
        reloadConfig()
    }

    /// A number that moved in the last half hour means someone is working now, so
    /// the meter reads every minute; otherwise every five, and half as often again
    /// on battery. `refreshSeconds` in the config is a floor on both.
    private func interval() -> TimeInterval {
        let fast: TimeInterval = Power.onBattery ? 300 : 60
        let slow: TimeInterval = Power.onBattery ? 600 : 300
        return max(active ? fast : slow, max(15, config.refreshSeconds ?? 60))
    }

    private var active: Bool {
        guard let lastChange else { return false }
        return Date().timeIntervalSince(lastChange) < 30 * 60
    }

    /// The timer wakes as often as the fast interval and reads only when the
    /// slower one is due, so a quiet meter runs nothing between readings.
    private func schedule() {
        timer?.invalidate()
        let tick: TimeInterval = Power.onBattery ? 300 : 60
        Log.info("timer: waking every \(Int(tick))s\(Power.onBattery ? " on battery" : ""), reading every \(Int(interval()))s")
        timer = Timer.scheduledTimer(withTimeInterval: tick, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
    }

    private func tick() {
        guard !refreshing else { return }
        guard let lastRefresh, Date().timeIntervalSince(lastRefresh) >= interval() - 1 else { return }
        refresh()
    }

    private func powerChanged() {
        Log.info("power: \(Power.onBattery ? "battery" : "adapter")")
        schedule()
    }

    func refresh(probe: Bool = false) {
        guard !refreshing else { return }
        guard !providers.isEmpty else {
            states = []
            lastRefresh = Date()
            onStatesChange?()
            return
        }
        refreshing = true
        let providers = self.providers
        let context = LoadContext(probe: probe)
        let started = Date()
        Log.info("refresh: \(providers.count) providers, \(probe ? "may spend a message on an old Claude Code" : "never spends")")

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
            self.noteChange(loaded)
            self.states = providers.map { loaded[$0.id] ?? ProviderState(id: $0.id, name: $0.name) }
            self.lastRefresh = Date()
            Log.info("refresh: done in \(seconds(since: started)), menu bar \(self.statusTitle)")
            // A refresh that finishes at once would end the arrow's turn before
            // anyone sees it, so it keeps turning for a moment either way.
            let remaining = 0.6 - Date().timeIntervalSince(started)
            if remaining > 0 {
                try? await Task.sleep(nanoseconds: UInt64(remaining * 1_000_000_000))
            }
            self.refreshing = false
            // `claude auth status` is local and free, so a read you asked for is
            // also the moment to check that the CLI still is signed in.
            if probe { self.refreshAuth() }
            self.onStatesChange?()
        }
    }

    private func noteChange(_ loaded: [String: ProviderState]) {
        for (id, state) in loaded {
            guard let previous = states.first(where: { $0.id == id }) else { continue }
            let before = previous.windows.map { "\($0.id)=\($0.used)" }
            let after = state.windows.map { "\($0.id)=\($0.used)" }
            if before != after {
                let wasActive = active
                lastChange = Date()
                if !wasActive {
                    Log.info("timer: numbers moved, reading every \(Int(interval()))s")
                }
                return
            }
        }
    }

    func refreshAuth() {
        guard claudeEnabled, let cli = ClaudeProbe.workingCLI ?? cliPath else { return }
        Task {
            let signedIn = await Task.detached(priority: .utility) {
                ClaudeAuth.isSignedIn(cli: cli)
            }.value
            if let signedIn { self.signedIn = signedIn }
        }
    }

    func signInToClaudeCode() {
        guard claudeEnabled else { return }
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
