import AppKit
import Foundation
import ServiceManagement
import SwiftUI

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

/// Why a read happened. It decides the log line, and whether the fallback that
/// may spend a message is allowed at all.
enum RefreshTrigger: Equatable {
    case startup
    case config
    case panelOpen
    case refreshButton
    case signedIn
    case woke
    case syntheticETA
    case chart
    case scheduled(battery: Bool, active: Bool)

    var isAsked: Bool {
        switch self {
        case .scheduled: return false
        default: return true
        }
    }

    var logText: String {
        switch self {
        case .startup: return "app start"
        case .config: return "settings changed"
        case .panelOpen: return "panel open"
        case .refreshButton: return "refresh button"
        case .signedIn: return "after sign in"
        case .woke: return "back at the Mac"
        case .syntheticETA: return "Synthetic ETA"
        case .chart: return "usage chart"
        case let .scheduled(battery, active):
            let charge = battery ? "battery, " : ""
            return "scheduled (\(charge)\(active ? "active" : "idle"))"
        }
    }
}

/// One line of the Menu bar list in Settings.
enum MenuBarRow: Identifiable, Equatable {
    case provider(id: String, name: String, shown: Bool)
    case divider

    var id: String {
        switch self {
        case .provider(let id, _, _): return id
        case .divider: return "\u{0}divider"
        }
    }

    var providerID: String? {
        if case .provider(let id, _, _) = self { return id }
        return nil
    }

    var isDivider: Bool {
        if case .divider = self { return true }
        return false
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
    @Published private(set) var cliInstall = CLIInstall.Status()
    /// Shown in the menu bar, so a meter that wrongly thinks the Mac is asleep or
    /// locked says so, and a click puts it right again.
    @Published private(set) var away = false {
        didSet { if away != oldValue { onStatesChange?() } }
    }
    @Published private(set) var displayOff = false {
        didSet { if displayOff != oldValue { onStatesChange?() } }
    }

    /// Which providers the menu bar shows and in what order, with the ones left
    /// out below the divider.
    @Published private(set) var menuBarLayout: MenuBarLayout = Prefs.menuBarLayout {
        didSet {
            Prefs.menuBarLayout = menuBarLayout
            onStatesChange?()
        }
    }

    @Published var warningColor: NSColor = Prefs.warningColor() {
        didSet {
            Prefs.setWarningColor(warningColor)
            onStatesChange?()
        }
    }

    /// Read from `alerts.json` on every refresh, so a change made with the CLI
    /// takes effect on the next read.
    @Published private(set) var alertConfig = AlertsConfig.load()
    /// Every window that is red right now.
    @Published private(set) var alertHits: [AlertHit] = []
    @Published private(set) var notificationsAllowed = false
    @Published private(set) var notificationsDenied = false

    let signIn = SignInController()
    var onStatesChange: (() -> Void)?
    /// Called with the windows that just turned red, when the popup is on.
    var onAlert: (([AlertHit]) -> Void)?

    private var providers: [UsageProvider] = []
    private var config = defaultConfig
    private var timer: Timer?
    /// When each alerting window last fired an alert, so one that stays red
    /// does not fire on every read.
    private var alertEpisodes: [String: Date] = [:]
    private var alertObservers: [NSObjectProtocol] = []
    /// While a test alert is showing, the menu bar mark is on even if no window
    /// is red.
    private var testMarkUntil: Date?
    private var testMarkTask: Task<Void, Never>?
    /// When a window's used share last moved, which is how the meter knows someone
    /// is working and worth watching closely.
    private var lastChange: Date?

    /// The symbol drawn before the title. Nil while the title carries a
    /// provider mark itself, since that is where the service icon belongs.
    var iconName: String? {
        if displayOff { return "lock.fill" }
        if away { return "zzz" }
        guard !menuBarProviders.contains(where: { ProviderIcons.hasIcon(for: $0.kind) }) else { return nil }
        return "gauge.with.dots.needle.67percent"
    }

    var iconDescription: String {
        if displayOff { return "Mersu Meter, screen off" }
        if away { return "Mersu Meter, nobody at the Mac" }
        return "Mersu Meter"
    }

    /// Providers the menu bar shows, in the order the user put them. A layout
    /// that matches no current provider falls back to the first provider with
    /// numbers, which is what the meter showed before there was a choice.
    var menuBarProviders: [ProviderState] {
        menuBarShownIDs.compactMap { id in states.first { $0.id == id } }
    }

    var menuBarShownIDs: [String] {
        let known = Set(states.map(\.id))
        let arranged = menuBarLayout.shown.filter { known.contains($0) }
        if !arranged.isEmpty { return arranged }
        if let first = states.first(where: { !$0.windows.isEmpty }) ?? states.first {
            return [first.id]
        }
        return []
    }

    /// Providers below the divider, in the order the user put them, with any
    /// provider the layout has not seen yet at the end.
    var menuBarHiddenIDs: [String] {
        let known = Set(states.map(\.id))
        let shown = Set(menuBarShownIDs)
        var hidden = menuBarLayout.hidden.filter { known.contains($0) && !shown.contains($0) }
        for state in states where !shown.contains(state.id) && !hidden.contains(state.id) {
            hidden.append(state.id)
        }
        return hidden
    }

    /// Every provider as the Menu bar list in Settings draws it: the ones the
    /// menu bar shows, a divider, then the ones it leaves out.
    var menuBarRows: [MenuBarRow] {
        let names = Dictionary(states.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        var rows = menuBarShownIDs.compactMap { id in names[id].map { MenuBarRow.provider(id: id, name: $0, shown: true) } }
        rows.append(.divider)
        rows += menuBarHiddenIDs.compactMap { id in names[id].map { MenuBarRow.provider(id: id, name: $0, shown: false) } }
        return rows
    }

    /// A drag only reorders within one side of the divider. Hiding and showing
    /// are the X and + buttons' job.
    func moveMenuBarRows(from source: IndexSet, to destination: Int) {
        var rows = menuBarRows
        guard let divider = rows.firstIndex(where: { $0.isDivider }),
              !source.contains(divider) else { return }
        let moved = source.compactMap { rows.indices.contains($0) ? rows[$0].providerID : nil }
        let wasShown = source.allSatisfy { $0 < divider }
        rows.move(fromOffsets: source, toOffset: destination)
        guard let movedDivider = rows.firstIndex(where: { $0.isDivider }) else { return }
        for id in moved {
            guard let index = rows.firstIndex(where: { $0.providerID == id }) else { return }
            guard (index < movedDivider) == wasShown else { return }
        }
        apply(rows)
    }

    /// Whether a provider has another provider of its own group in that
    /// direction to trade places with.
    func canMoveMenuBarProvider(_ id: String, by offset: Int) -> Bool {
        let rows = menuBarRows
        guard let index = rows.firstIndex(where: { $0.providerID == id }) else { return false }
        let target = index + offset
        guard rows.indices.contains(target) else { return false }
        return rows[target].providerID != nil
    }

    func moveMenuBarProvider(_ id: String, by offset: Int) {
        guard canMoveMenuBarProvider(id, by: offset),
              let index = menuBarRows.firstIndex(where: { $0.providerID == id }) else { return }
        var rows = menuBarRows
        rows.swapAt(index, index + offset)
        apply(rows)
    }

    /// One provider always stays above the divider, so the menu bar is never
    /// left with nothing to show while there is a provider to show.
    func canHideMenuBarProvider(_ id: String) -> Bool {
        menuBarShownIDs.contains(id) && menuBarShownIDs.count > 1
    }

    func hideMenuBarProvider(_ id: String) {
        guard canHideMenuBarProvider(id) else { return }
        menuBarLayout = MenuBarLayout(
            shown: menuBarShownIDs.filter { $0 != id },
            hidden: [id] + menuBarHiddenIDs.filter { $0 != id }
        )
    }

    func showMenuBarProvider(_ id: String) {
        guard menuBarHiddenIDs.contains(id) else { return }
        menuBarLayout = MenuBarLayout(
            shown: menuBarShownIDs + [id],
            hidden: menuBarHiddenIDs.filter { $0 != id }
        )
    }

    private func apply(_ rows: [MenuBarRow]) {
        guard let divider = rows.firstIndex(where: { $0.isDivider }) else { return }
        let shown = rows[..<divider].compactMap(\.providerID)
        guard !shown.isEmpty else { return }
        let hidden = rows[(divider + 1)...].compactMap(\.providerID)
        menuBarLayout = MenuBarLayout(shown: shown, hidden: hidden)
    }

    var statusTitle: String {
        let providers = menuBarProviders
        guard !providers.isEmpty else { return "–" }
        let parts = providers.map { provider -> String in
            let numbers: String
            let measured = provider.windows.filter { !$0.isUncapped }
            if measured.isEmpty {
                numbers = provider.windows.first?.detail ?? provider.shortError ?? "–"
            } else {
                numbers = measured.prefix(2).map { percentText($0.used) }.joined(separator: " / ")
            }
            return providers.count > 1 ? "\(provider.name) \(numbers)" : numbers
        }
        return parts.joined(separator: " · ")
    }

    func statusAttributedTitle(font: NSFont) -> NSAttributedString {
        let providers = menuBarProviders
        guard !providers.isEmpty else { return placeholder(font) }
        let labelled = providers.count > 1
        let muted = NSColor.labelColor.withAlphaComponent(0.5)
        let title = NSMutableAttributedString()

        if alertMark, let mark = ProviderIcons.alertAttachment(color: warningColor, pointSize: font.pointSize) {
            title.append(mark)
            title.append(NSAttributedString(string: " ", attributes: [.font: font]))
        }

        for (index, provider) in providers.enumerated() {
            if index > 0 {
                title.append(NSAttributedString(string: " · ", attributes: [.font: font, .foregroundColor: muted]))
            }
            if let icon = ProviderIcons.attachment(for: provider.kind) {
                title.append(icon)
                title.append(NSAttributedString(string: " ", attributes: [.font: font]))
            } else if labelled {
                title.append(NSAttributedString(string: "\(provider.name) ", attributes: [
                    .font: font,
                    .foregroundColor: NSColor.secondaryLabelColor,
                ]))
            }
            let measured = provider.windows.filter { !$0.isUncapped }
            guard !measured.isEmpty else {
                let text = provider.windows.first?.detail ?? provider.shortError ?? "–"
                title.append(NSAttributedString(string: text, attributes: [
                    .font: font,
                    .foregroundColor: NSColor.secondaryLabelColor,
                ]))
                continue
            }
            for (windowIndex, window) in measured.prefix(2).enumerated() {
                if windowIndex > 0 {
                    title.append(NSAttributedString(string: " / ", attributes: [.font: font, .foregroundColor: muted]))
                }
                title.append(NSAttributedString(string: percentText(window.used), attributes: [
                    .font: font,
                    .foregroundColor: window.needsAttention ? warningColor : NSColor.labelColor,
                ]))
            }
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
        observeAlertSignals()
        Log.info("power: \(Power.onBattery ? "battery" : "adapter")")
        away = Idle.noOneThere
        displayOff = Display.isOff
        Display.observe { [weak self] in
            Task { @MainActor in self?.displayChanged() }
        }
        reloadConfig(trigger: .startup)
    }

    func reloadConfig(trigger: RefreshTrigger = .config) {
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
        refresh(trigger)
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
    /// the meter reads every minute; otherwise every five. A Mac nobody has
    /// touched for ten minutes is read every quarter hour, half as often again on
    /// battery, and not at all while the screen is dark. `refreshSeconds` in the
    /// config is a floor on every interval but the dark screen.
    private func interval() -> TimeInterval {
        if Display.isOff { return .infinity }
        let fast: TimeInterval = Power.onBattery ? 300 : 60
        let slow: TimeInterval = Power.onBattery ? 600 : 300
        let away: TimeInterval = Power.onBattery ? 1800 : 900
        let base = Idle.noOneThere ? away : (active ? fast : slow)
        return max(base, max(15, config.refreshSeconds ?? 60))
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
        guard !idleChanged() else { return }
        guard let lastRefresh, Date().timeIntervalSince(lastRefresh) >= interval() - 1 else { return }
        refresh(.scheduled(battery: Power.onBattery, active: active))
    }

    /// Logs the meter going quiet and coming back, so a gap in the log has a
    /// reason, and reads again the moment someone is back at the Mac.
    private func idleChanged() -> Bool {
        let away = Idle.noOneThere
        guard away != self.away else { return false }
        self.away = away
        if away {
            Log.info("idle: no input for \(Int(Idle.threshold / 60)) min, reading every \(Int(interval()))s")
            return false
        }
        Log.info("idle: back")
        refresh(.woke)
        return true
    }

    private func displayChanged() {
        let off = Display.isOff
        guard off != displayOff else { return }
        displayOff = off
        if off {
            Log.info("screen: \(Display.reason), not reading until it is back")
            return
        }
        Log.info("screen: back")
        refresh(.woke)
    }

    /// A read you asked for is proof that someone is at the Mac and can see the
    /// screen, so the flags are dropped and rebuilt from what the system says now.
    /// A notification that never came cannot pin the meter down forever.
    private func recheckSleep() {
        guard displayOff || away else { return }
        Display.forget()
        displayOff = Display.isOff
        away = Idle.noOneThere
        if displayOff {
            Log.info("sleep: still think the screen is \(Display.reason)")
        } else if away {
            Log.info("sleep: still think nobody is at the Mac")
        } else {
            Log.info("sleep: back, reading again")
        }
    }

    private func powerChanged() {
        Log.info("power: \(Power.onBattery ? "battery" : "adapter")")
        schedule()
    }

    func refresh(_ trigger: RefreshTrigger) {
        guard !refreshing else { return }
        guard !providers.isEmpty else {
            states = []
            lastRefresh = Date()
            onStatesChange?()
            return
        }
        refreshing = true
        let providers = self.providers
        let context = LoadContext(probe: trigger.isAsked)
        let started = Date()
        Log.info("refresh: \(providers.count) providers, \(trigger.logText)")
        if trigger.isAsked { recheckSleep() }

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
            self.states = providers.map { loaded[$0.id] ?? ProviderState(id: $0.id, name: $0.name, kind: $0.kind) }
            self.lastRefresh = Date()
            self.evaluateAlerts()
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
            if trigger.isAsked { self.refreshAuth() }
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

    // MARK: - Alerts

    /// True while the menu bar should show the warning mark ahead of its
    /// numbers, so a red window that is hidden from the menu bar still shows,
    /// and for a few seconds after a test alert.
    var alertMark: Bool {
        guard alertConfig.menuBarMark else { return false }
        if !alertHits.isEmpty { return true }
        return (testMarkUntil ?? .distantPast) > Date()
    }

    func updateAlerts(_ change: (inout AlertsConfig) -> Void) {
        var updated = alertConfig
        change(&updated)
        guard updated != alertConfig else { return }
        alertConfig = updated
        updated.save()
        onStatesChange?()
    }

    /// The CLI announces its changes, so a setting it writes lands at once
    /// instead of on the next refresh, and can ask for a test alert.
    private func observeAlertSignals() {
        let center = DistributedNotificationCenter.default()
        let changed = center.addObserver(forName: AlertSignal.changed, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.reloadAlertSettings() }
        }
        let test = center.addObserver(forName: AlertSignal.test, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.sendTestAlert() }
        }
        alertObservers = [changed, test]
    }

    func reloadAlertSettings() {
        let stored = AlertsConfig.load()
        guard stored != alertConfig else { return }
        alertConfig = stored
        Log.info("alerts: settings changed, \(stored.summary)")
        evaluateAlerts()
        onStatesChange?()
    }

    /// Fires a made-up alert through every channel that is on, so a person or
    /// an agent can see that it works.
    func sendTestAlert() {
        let config = alertConfig
        guard config.anyChannel else {
            banner = "Turn on a notification, a popup, the menu bar mark or a shell command before testing."
            return
        }
        let hit = AlertHit.test()
        Log.info("alert test: \(hit.message) (\(config.summary))")

        var fired: [String] = []
        if config.popup {
            onAlert?([hit])
            fired.append("popup")
        }
        if config.menuBarMark {
            flashAlertMark()
            fired.append("menu bar mark")
        }
        if !config.commandText.isEmpty {
            AlertCommand.run(config.commandText, hit: hit)
            fired.append("command")
        }

        guard config.notification else {
            banner = "Test alert sent: \(fired.joined(separator: ", "))."
            return
        }
        AlertNotifications.status { [weak self] status in
            switch status {
            case .authorized, .provisional:
                AlertNotifications.send(hit)
                self?.banner = "Test alert sent: \((fired + ["notification"]).joined(separator: ", "))."
            case .notDetermined:
                AlertNotifications.request { granted in
                    if granted { AlertNotifications.send(hit) }
                    self?.banner = granted
                        ? "Test alert sent: \((fired + ["notification"]).joined(separator: ", "))."
                        : "Notifications are not allowed for Mersu Meter. Allow them in System Settings > Notifications."
                }
            default:
                self?.banner = "Notifications are turned off for Mersu Meter. Allow them in System Settings > Notifications."
            }
        }
    }

    /// Shows the menu bar mark for a few seconds, so a test of the mark can be
    /// seen without a window actually being red.
    private func flashAlertMark() {
        testMarkUntil = Date().addingTimeInterval(8)
        onStatesChange?()
        testMarkTask?.cancel()
        testMarkTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 8 * 1_000_000_000)
            guard !Task.isCancelled else { return }
            self?.testMarkUntil = nil
            self?.onStatesChange?()
        }
    }

    func refreshNotificationAccess() {
        AlertNotifications.status { [weak self] status in
            self?.notificationsAllowed = status == .authorized || status == .provisional
            self?.notificationsDenied = status == .denied
        }
    }

    func requestNotificationAccess() {
        AlertNotifications.request { [weak self] granted in
            self?.notificationsAllowed = granted
            self?.notificationsDenied = !granted
        }
    }

    /// Decides which windows fire an alert on this read. A window fires when it
    /// turns red and not again until it stops being red, unless the config asks
    /// for a reminder after `repeatMinutes`.
    private func evaluateAlerts(now: Date = Date()) {
        let stored = AlertsConfig.load()
        if stored != alertConfig {
            alertConfig = stored
            Log.info("alerts: settings changed, \(stored.summary)")
        }

        let hits = AlertHit.hits(from: states, now: now)
        if hits != alertHits {
            alertHits = hits
            onStatesChange?()
        }

        let active = Set(hits.map(\.id))
        alertEpisodes = alertEpisodes.filter { active.contains($0.key) }
        guard alertConfig.anyChannel else { return }

        let gap = alertConfig.repeatInterval
        var fired: [AlertHit] = []
        for hit in hits {
            if let last = alertEpisodes[hit.id] {
                guard gap > 0, now.timeIntervalSince(last) >= gap else { continue }
            }
            alertEpisodes[hit.id] = now
            fired.append(hit)
        }
        guard !fired.isEmpty else { return }
        fire(fired, now: now)
    }

    private func fire(_ hits: [AlertHit], now: Date) {
        let config = alertConfig
        for hit in hits {
            Log.info("alert: \(hit.message)")
            if config.notification { AlertNotifications.send(hit) }
            if !config.commandText.isEmpty { AlertCommand.run(config.commandText, hit: hit, now: now) }
        }
        if config.popup { onAlert?(hits) }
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
                self?.refresh(.signedIn)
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

    // MARK: - Command line tool

    func refreshCLIInstall() {
        cliInstall = CLIInstall.status()
    }

    func installCLI() {
        do {
            let path = try CLIInstall.install()
            cliInstall = CLIInstall.status()
            banner = "Command line tool installed at \(path). Try mersu-meter --help."
        } catch {
            Log.error("cli install: \(error.localizedDescription)")
            banner = "Could not install the command line tool: \(error.localizedDescription)"
            cliInstall = CLIInstall.status()
        }
    }

    func removeCLI() {
        do {
            try CLIInstall.uninstall()
            cliInstall = CLIInstall.status()
            banner = "Command line tool removed."
        } catch {
            Log.error("cli install: \(error.localizedDescription)")
            banner = "Could not remove the command line tool: \(error.localizedDescription)"
            cliInstall = CLIInstall.status()
        }
    }

    func report(_ error: Error) {
        banner = error.localizedDescription
    }
}
