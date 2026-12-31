import Foundation

/// What Meter does when a window turns red: 90% or more used, or an average
/// rate that runs the allowance out before it resets. Kept in `alerts.json`
/// next to `providers.json`, so the CLI can change it while the app runs.
struct AlertsConfig: Codable, Equatable, Sendable {
    var notification = false
    var popup = false
    var menuBarMark = false
    var command = ""
    var repeatMinutes: Double = 0

    init() {}

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = AlertsConfig()
        notification = try fields.decodeIfPresent(Bool.self, forKey: .notification) ?? defaults.notification
        popup = try fields.decodeIfPresent(Bool.self, forKey: .popup) ?? defaults.popup
        menuBarMark = try fields.decodeIfPresent(Bool.self, forKey: .menuBarMark) ?? defaults.menuBarMark
        command = try fields.decodeIfPresent(String.self, forKey: .command) ?? defaults.command
        repeatMinutes = try fields.decodeIfPresent(Double.self, forKey: .repeatMinutes) ?? defaults.repeatMinutes
    }

    var commandText: String { command.trimmingCharacters(in: .whitespacesAndNewlines) }
    var anyChannel: Bool { notification || popup || menuBarMark || !commandText.isEmpty }
    var repeatInterval: TimeInterval { max(0, repeatMinutes) * 60 }

    var summary: String {
        var channels: [String] = []
        if notification { channels.append("notification") }
        if popup { channels.append("popup") }
        if menuBarMark { channels.append("menu bar mark") }
        if !commandText.isEmpty { channels.append("command") }
        let channelText = channels.isEmpty ? "no channels" : channels.joined(separator: ", ")
        let repeatText = repeatInterval > 0 ? "every \(Int(repeatMinutes))m" : "once per window"
        return "\(channelText), \(repeatText)"
    }

    static func load() -> AlertsConfig {
        guard let data = try? Data(contentsOf: Paths.alertsFile) else { return AlertsConfig() }
        do {
            return try JSONDecoder().decode(AlertsConfig.self, from: data)
        } catch {
            Log.error("alerts: could not read alerts.json, \(error.localizedDescription)")
            return AlertsConfig()
        }
    }

    func save() {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(self) else { return }
        try? data.write(to: Paths.alertsFile, options: .atomic)
    }
}

/// Names the CLI and the running app use to reach each other over the
/// distributed notification center, so the CLI can announce a settings change
/// or ask for a test alert without waiting for the next refresh.
enum AlertSignal {
    static let changed = Notification.Name("dev.bgenc.mersu.meter.alertsChanged")
    static let test = Notification.Name("dev.bgenc.mersu.meter.testAlert")
}

enum AlertReason: String, Sendable {
    case highUsage = "high_usage"
    case runningOut = "running_out"
}

/// One window that turned red, described the same way for every channel.
struct AlertHit: Identifiable, Equatable, Sendable {
    let provider: String
    let providerName: String
    let window: String
    let short: String
    let label: String
    let used: Double
    let resetsAt: Date?
    let runsOutIn: TimeInterval?
    let reason: AlertReason

    var id: String { "\(provider)\u{1F}\(window)" }
    var title: String { "\(providerName) \(label)" }

    var body: String {
        switch reason {
        case .highUsage:
            var text = "\(percentText(used)) of the allowance is used"
            if let resetsAt { text += ", \(resetText(resetsAt))" }
            return text + "."
        case .runningOut:
            let out = runsOutIn.map { "runs out in \(spanText($0))" } ?? "runs out before it resets"
            var text = "At the current rate the allowance \(out)"
            if let resetsAt { text += ", \(resetText(resetsAt))" }
            return text + ". \(percentText(used)) used now."
        }
    }

    var notificationTitle: String {
        switch reason {
        case .highUsage: return "\(title) is at \(percentText(used))"
        case .runningOut: return "\(title) will run out before it resets"
        }
    }

    var message: String { "\(title): \(body)" }
}

extension AlertHit {
    /// A made-up alert, so the channels can be tried without waiting for a
    /// window to turn red.
    static func test(now: Date = Date()) -> AlertHit {
        AlertHit(
            provider: "test",
            providerName: "Meter",
            window: "test",
            short: "test",
            label: "Test alert",
            used: 0.96,
            resetsAt: now.addingTimeInterval(3 * 86_400),
            runsOutIn: 2 * 3600,
            reason: .runningOut
        )
    }

    /// Every window that needs attention, the ones Meter colors red.
    static func hits(from states: [ProviderState], now: Date = Date()) -> [AlertHit] {
        var hits: [AlertHit] = []
        for state in states {
            for window in state.windows where window.needsAttention {
                var reason = AlertReason.highUsage
                var runsOut: TimeInterval?
                if case .runningOut(let seconds) = window.pace(now: now) {
                    reason = .runningOut
                    runsOut = seconds
                }
                hits.append(AlertHit(
                    provider: state.id,
                    providerName: state.name,
                    window: window.id,
                    short: window.short,
                    label: window.label,
                    used: window.used,
                    resetsAt: window.resetsAt,
                    runsOutIn: runsOut,
                    reason: reason
                ))
            }
        }
        return hits
    }
}

// MARK: - Shell command

extension AlertHit {
    func environment() -> [String: String] {
        var values: [String: String] = [
            "METER_ALERT_PROVIDER": provider,
            "METER_ALERT_PROVIDER_NAME": providerName,
            "METER_ALERT_WINDOW": window,
            "METER_ALERT_SHORT": short,
            "METER_ALERT_LABEL": label,
            "METER_ALERT_USED_PERCENT": shortText(used * 100, places: 2),
            "METER_ALERT_REASON": reason.rawValue,
            "METER_ALERT_TITLE": title,
            "METER_ALERT_BODY": body,
            "METER_ALERT_MESSAGE": message,
        ]
        if let resetsAt { values["METER_ALERT_RESETS_AT"] = isoText(resetsAt) }
        if let runsOutIn { values["METER_ALERT_RUNS_OUT_IN_SECONDS"] = String(Int(max(0, runsOutIn).rounded())) }
        return values
    }

    func json(now: Date = Date()) -> [String: Any] {
        var dict: [String: Any] = [
            "provider": provider,
            "provider_name": providerName,
            "window": window,
            "short": short,
            "label": label,
            "used": jsonNumber(used),
            "used_percent": jsonNumber(used * 100),
            "reason": reason.rawValue,
            "title": title,
            "body": body,
            "message": message,
        ]
        dict["resets_at"] = resetsAt.map { isoText($0) } ?? NSNull()
        dict["resets_in_seconds"] = resetsAt.map { Int(max(0, $0.timeIntervalSince(now)).rounded()) } ?? NSNull()
        dict["runs_out_in_seconds"] = runsOutIn.map { Int(max(0, $0).rounded()) } ?? NSNull()
        return dict
    }
}

private func jsonNumber(_ value: Double) -> Any {
    NSDecimalNumber(string: decimalText(value), locale: Locale(identifier: "en_US_POSIX"))
}

enum AlertCommand {
    static func run(_ command: String, hit: AlertHit, now: Date = Date()) {
        let payload: [String: Any] = [
            "schema_version": 1,
            "generated_at": isoText(now),
            "alert": hit.json(now: now),
        ]
        guard let data = try? JSONSerialization.data(
            withJSONObject: payload,
            options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        ) else { return }

        var environment = ProcessInfo.processInfo.environment
        for (key, value) in hit.environment() { environment[key] = value }
        environment["PATH"] = searchPath(from: environment["PATH"])

        Task.detached(priority: .utility) {
            do {
                let result = try runCommand(command, stdin: data, timeout: 30, environment: environment)
                let output = String(decoding: result.data, as: UTF8.self)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let tail = output.isEmpty ? "" : ", \(output.prefix(300))"
                if result.status == 0 {
                    Log.info("alert command: exit 0 for \(hit.title)\(tail)")
                } else {
                    Log.error("alert command: exit \(result.status) for \(hit.title)\(tail)")
                }
            } catch {
                Log.error("alert command: \(error.localizedDescription)")
            }
        }
    }

    /// An app started from Finder gets a bare PATH, so the places a script or a
    /// tool like terminal-notifier usually lives are added to it.
    private static func searchPath(from existing: String?) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let base = (existing?.isEmpty ?? true) ? "/usr/bin:/bin:/usr/sbin:/sbin" : existing!
        let present = Set(base.split(separator: ":").map(String.init))
        let extra = ["/opt/homebrew/bin", "/usr/local/bin", "\(home)/.local/bin"].filter { !present.contains($0) }
        return (extra + [base]).joined(separator: ":")
    }
}
