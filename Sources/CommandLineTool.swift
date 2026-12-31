import AppKit
import Foundation

/// The `mersu-meter` command: reads the same providers the app does, live,
/// from the same config and Keychain, and prints them for a person or an AI
/// agent. The Settings window installs a small wrapper that runs the app
/// binary with `--cli`, so this code lives in the app itself.
enum CommandLineTool {
    private enum Command {
        case read
        case rate
        case list
        case alert
        case help
        case version
    }

    private enum Format {
        case text
        case json
        case csv
    }

    private struct Options {
        var command: Command = .read
        var format: Format = .text
        var selectors: [String] = []
        var windows: [String] = []
        var alertArguments: [String] = []
        var lookback: TimeInterval = 3600
        var days: Double = 7
        /// Whether --window, --lookback or --days was given. Only rate takes them.
        var pacing = false
    }

    private enum UsageError: LocalizedError {
        case message(String)

        var errorDescription: String? {
            switch self {
            case .message(let text): return text
            }
        }
    }

    static func run(_ arguments: [String]) async -> Int32 {
        let options: Options
        do {
            options = try parse(arguments)
        } catch {
            fail(error.localizedDescription)
            fail("Run mersu-meter --help for usage.")
            return 2
        }

        let code: Int32
        switch options.command {
        case .help:
            print(helpText())
            code = 0
        case .version:
            print("mersu-meter \(appVersion)")
            code = 0
        case .list:
            code = list(options)
        case .alert:
            code = alert(options)
        case .read:
            code = await read(options)
        case .rate:
            code = await rate(options)
        }
        Log.flush()
        return code
    }

    // MARK: - Arguments

    private static func parse(_ arguments: [String]) throws -> Options {
        var options = Options()
        var index = 0
        while index < arguments.count {
            let argument = arguments[index]
            index += 1

            if let (flag, value) = split(argument), ["--format", "--window", "--lookback", "--days"].contains(flag) {
                try apply(flag, value, to: &options)
                continue
            }

            switch argument {
            case "-h", "--help", "help":
                options.command = .help
            case "-V", "--version", "version":
                options.command = .version
            case "--json":
                options.format = .json
            case "--csv":
                options.format = .csv
            case "--format":
                try apply("--format", try next(arguments, &index, "--format needs a value: text, json or csv."), to: &options)
            case "--window":
                try apply("--window", try next(arguments, &index, "--window needs a window name."), to: &options)
            case "--lookback":
                try apply("--lookback", try next(arguments, &index, "--lookback needs a duration, like 30m or 1h."), to: &options)
            case "--days":
                try apply("--days", try next(arguments, &index, "--days needs a number of days."), to: &options)
            case "list", "providers":
                if options.command == .read { options.command = .list }
            case "rate", "history":
                if options.command == .read { options.command = .rate }
            case "alert", "alerts":
                if options.command == .read { options.command = .alert }
            case "all":
                options.selectors.removeAll()
            default:
                if argument.hasPrefix("-") {
                    throw UsageError.message("Unknown option '\(argument)'.")
                }
                if options.command == .alert {
                    options.alertArguments.append(argument)
                } else {
                    options.selectors.append(argument)
                }
            }
        }
        if options.command == .list && !options.selectors.isEmpty {
            throw UsageError.message("list takes no provider names.")
        }
        if options.command == .alert && !options.selectors.isEmpty {
            throw UsageError.message("alert takes no provider names.")
        }
        if options.command == .help || options.command == .version {
            return options
        }
        if options.pacing && options.command != .rate {
            throw UsageError.message("--window, --lookback and --days are for rate.")
        }
        if options.format == .csv && options.command != .rate {
            throw UsageError.message("--csv is for rate. Use --json or --format text here.")
        }
        return options
    }

    private static func split(_ argument: String) -> (String, String)? {
        guard argument.hasPrefix("--"), let equals = argument.firstIndex(of: "=") else { return nil }
        return (String(argument[..<equals]), String(argument[argument.index(after: equals)...]))
    }

    private static func next(_ arguments: [String], _ index: inout Int, _ complaint: String) throws -> String {
        guard index < arguments.count else { throw UsageError.message(complaint) }
        defer { index += 1 }
        return arguments[index]
    }

    private static func apply(_ flag: String, _ value: String, to options: inout Options) throws {
        switch flag {
        case "--format":
            try setFormat(value, in: &options)
        case "--window":
            options.windows.append(value)
            options.pacing = true
        case "--lookback":
            options.lookback = try duration(value, flag: flag)
            options.pacing = true
        case "--days":
            guard let days = Double(value), days > 0, days <= 14 else {
                throw UsageError.message("--days takes a number of days, up to the two weeks Meter keeps, like 7 or 0.5.")
            }
            options.days = days
            options.pacing = true
        default:
            break
        }
    }

    private static func setFormat(_ raw: String, in options: inout Options) throws {
        switch raw.lowercased() {
        case "json": options.format = .json
        case "text", "human": options.format = .text
        case "csv": options.format = .csv
        default: throw UsageError.message("Unknown format '\(raw)'. Use text, json or csv.")
        }
    }

    private static func duration(_ raw: String, flag: String) throws -> TimeInterval {
        let complaint = "\(flag) takes a duration like 30m, 1h or 7d."
        var total: TimeInterval = 0
        var digits = ""
        var units = 0
        for character in raw.lowercased() {
            if character.isNumber || character == "." {
                digits.append(character)
                continue
            }
            guard let value = Double(digits) else { throw UsageError.message(complaint) }
            let unit: TimeInterval
            switch character {
            case "s": unit = 1
            case "m": unit = 60
            case "h": unit = 3600
            case "d": unit = 86_400
            default: throw UsageError.message(complaint)
            }
            total += value * unit
            digits = ""
            units += 1
        }
        if let value = Double(digits), !digits.isEmpty {
            total += value
            units += 1
        }
        guard units > 0, total > 0 else { throw UsageError.message(complaint) }
        return total
    }

    // MARK: - Configuration

    /// The wrapper runs the app binary inside its bundle, so the standard
    /// defaults are the app's own (the one Settings writes).
    private static var claudeEnabled: Bool {
        UserDefaults.standard.object(forKey: "claudeEnabled") as? Bool ?? true
    }

    private static func configuredEntries() -> [ProviderConfig] {
        let config = storedConfig() ?? defaultConfig
        return config.providers.filter { claudeEnabled || $0.kind != "claude" }
    }

    private static func providerName(_ entry: ProviderConfig) -> String {
        makeProviders(MeterConfig(refreshSeconds: nil, providers: [entry])).first?.name
            ?? entry.name ?? entry.kind
    }

    private static func providerID(_ entry: ProviderConfig) -> String {
        makeProviders(MeterConfig(refreshSeconds: nil, providers: [entry])).first?.id
            ?? entry.id ?? entry.kind
    }

    private static func normalized(_ text: String) -> String {
        text.lowercased().filter { $0.isLetter || $0.isNumber }
    }

    private static func knownKind(for query: String) -> String? {
        switch query {
        case "claude": return "claude"
        case "synthetic", "syntheticnew": return "synthetic"
        case "opencode", "opencodego": return "opencode"
        case "openrouter": return "openrouter"
        default: return nil
        }
    }

    private static func resolve(_ selectors: [String]) throws -> [UsageProvider] {
        let entries = configuredEntries()
        let providers = makeProviders(MeterConfig(refreshSeconds: nil, providers: entries))
        guard !providers.isEmpty else {
            throw UsageError.message("No providers configured. Add one in Mersu Meter's settings.")
        }
        guard !selectors.isEmpty else { return providers }

        var selected: [UsageProvider] = []
        var seen = Set<String>()
        for selector in selectors {
            var query = normalized(selector)
            if query == "claudecode" || query == "claudesubscription" { query = "claude" }
            let match = providers.first { provider in
                let names = [
                    provider.id,
                    provider.kind,
                    provider.name,
                    APICatalog.spec(for: provider.kind)?.name ?? "",
                ]
                return names.contains { normalized($0) == query }
            }
            if let match {
                if seen.insert(match.id).inserted { selected.append(match) }
                continue
            }
            if let known = knownKind(for: query) {
                if known == "claude" && !claudeEnabled {
                    throw UsageError.message("Claude Code usage is turned off in Mersu Meter's settings.")
                }
                throw UsageError.message("\(selector) is not configured. Add it in Mersu Meter's settings.")
            }
            throw UsageError.message("Unknown provider '\(selector)'. Run mersu-meter list to see the configured providers.")
        }
        return selected
    }

    /// A window is named the way the JSON names it, or by the short name the
    /// menu bar uses, so `seven_day` and `wk` reach the same window.
    private static func windowMatches(id: String, short: String, _ selectors: [String]) -> Bool {
        guard !selectors.isEmpty else { return true }
        let names = [id, short].map(normalized)
        return selectors.contains { selector in
            let query = normalized(selector)
            return !query.isEmpty && names.contains(query)
        }
    }

    private static func quoted(_ names: [String]) -> String {
        names.map { "'\($0)'" }.joined(separator: ", ")
    }

    // MARK: - Commands

    private static func list(_ options: Options) -> Int32 {
        let entries = configuredEntries()
        if options.format == .json {
            let rows: [[String: Any]] = entries.map { entry in
                [
                    "id": providerID(entry),
                    "kind": entry.kind,
                    "name": providerName(entry),
                ]
            }
            printJSON(["providers": rows])
            return 0
        }
        guard !entries.isEmpty else {
            print("No providers configured. Add one in Mersu Meter's settings.")
            return 0
        }
        let rows = entries.map { (providerID($0), providerName($0), $0.kind) }
        let width = max(rows.map(\.0.count).max() ?? 0, 2)
        print("Configured providers:")
        for row in rows {
            print("  \(row.0.padding(toLength: width, withPad: " ", startingAt: 0))  \(row.1) (\(row.2))")
        }
        return 0
    }

    private static func read(_ options: Options) async -> Int32 {
        let providers: [UsageProvider]
        do {
            providers = try resolve(options.selectors)
        } catch {
            fail(error.localizedDescription)
            return 2
        }

        let started = Date()
        Log.info("cli: reading \(providers.map(\.id).joined(separator: ", "))")
        Log.refreshSecrets()

        let loaded = await loadAll(providers)
        let failed = loaded.contains { $0.error != nil }

        if options.format == .json {
            printJSON(jsonRoot(loaded))
        } else {
            print(loaded.map(humanBlock).joined(separator: "\n\n"))
        }
        Log.info("cli: done in \(seconds(since: started)), \(failed ? "with errors" : "ok")")
        return failed ? 1 : 0
    }

    private static func loadAll(_ providers: [UsageProvider]) async -> [ProviderState] {
        var states = [ProviderState?](repeating: nil, count: providers.count)
        await withTaskGroup(of: (Int, ProviderState).self) { group in
            for (index, provider) in providers.enumerated() {
                group.addTask {
                    (index, await ProviderState.load(provider, context: LoadContext(probe: false)))
                }
            }
            for await (index, state) in group {
                states[index] = state
            }
        }
        return states.compactMap { $0 }
    }

    // MARK: - Rate

    private static func rate(_ options: Options) async -> Int32 {
        let providers: [UsageProvider]
        do {
            providers = try resolve(options.selectors)
        } catch {
            fail(error.localizedDescription)
            return 2
        }
        if options.format == .csv {
            return samplesCSV(options, providers: providers)
        }

        let started = Date()
        Log.info("cli: rate for \(providers.map(\.id).joined(separator: ", "))")
        // No `Log.refreshSecrets()` here: the providers read the keys they need,
        // and a tool may ask for its rate in a loop, so the sweep over every
        // provider's Keychain item is not worth the wait.

        let loaded = await loadAll(providers)
        let failed = loaded.contains { $0.error != nil }
        // After the read, so the sample it just recorded is part of the measurement.
        let now = Date()
        let history = History.samples(since: now.addingTimeInterval(-options.days * 86_400))

        var states: [ProviderState] = []
        var matched = false
        for var state in loaded {
            state.windows = state.windows.filter { windowMatches(id: $0.id, short: $0.short, options.windows) }
            if !state.windows.isEmpty { matched = true }
            if !options.windows.isEmpty, state.windows.isEmpty, state.error == nil { continue }
            states.append(state)
        }
        if !options.windows.isEmpty, !matched, loaded.contains(where: { $0.error == nil }) {
            let names = loaded.flatMap { $0.windows.map { "\($0.id) (\($0.short))" } }
            fail("Unknown window \(quoted(options.windows)). Available: \(names.joined(separator: ", ")).")
            return 2
        }

        if options.format == .json {
            printJSON(rateRootJSON(states, history: history, options: options, now: now))
        } else {
            let blocks = states.map { rateBlock($0, history: history, options: options, now: now) }
            print(blocks.joined(separator: "\n\n"))
        }
        Log.info("cli: rate done in \(seconds(since: started)), \(failed ? "with errors" : "ok")")
        return failed ? 1 : 0
    }

    /// The recorded samples as CSV, oldest first. Nothing is read from a provider
    /// here, so this is the one command that works with no network, no Claude
    /// Code and no waiting.
    private static func samplesCSV(_ options: Options, providers: [UsageProvider]) -> Int32 {
        let now = Date()
        let ids = Set(providers.map(\.id))
        // A window with no cap has no percentage to log, only a spend.
        let recorded = History.samples(since: now.addingTimeInterval(-options.days * 86_400))
            .filter { ids.contains($0.provider) && !$0.uncapped }
        if !options.windows.isEmpty, !recorded.isEmpty,
           !recorded.contains(where: { windowMatches(id: $0.window, short: $0.short, options.windows) }) {
            let names = Array(Set(recorded.map { "\($0.window) (\($0.short))" })).sorted()
            fail("Unknown window \(quoted(options.windows)) in the history. Recorded: \(names.joined(separator: ", ")).")
            return 2
        }

        let rows = recorded.filter { windowMatches(id: $0.window, short: $0.short, options.windows) }
        let windows = Set(rows.map { "\($0.provider)\u{1F}\($0.window)" })
        let detailed = windows.count > 1
        var lines = [detailed ? "date,provider,window,usage" : "date,usage"]
        for row in rows {
            let date = isoText(row.at)
            let usage = decimalText(row.used * 100)
            lines.append(detailed
                ? "\(date),\(csvField(row.provider)),\(csvField(row.window)),\(usage)"
                : "\(date),\(usage)")
        }
        print(lines.joined(separator: "\n"))
        return 0
    }

    // MARK: - Alerts

    private static func alert(_ options: Options) -> Int32 {
        var config = AlertsConfig.load()
        let changing = !options.alertArguments.isEmpty
        var test = false
        if changing {
            do {
                try applyAlertArguments(options.alertArguments, to: &config, test: &test)
            } catch {
                fail(error.localizedDescription)
                return 2
            }
            config.save()
            Log.info("cli: alerts set to \(config.summary)")
            DistributedNotificationCenter.default().postNotificationName(
                AlertSignal.changed,
                object: nil,
                userInfo: nil,
                deliverImmediately: true
            )
        }

        if test { return runAlertTest(config) }
        if options.format == .json {
            printJSON(alertJSON(config))
            return 0
        }
        print(alertText(config, changed: changing))
        return 0
    }

    /// Hands the test to the running app, which owns the notifications, the
    /// popup and the shell command. Nothing is faked here: every channel that
    /// is on fires exactly as it does for a real alert.
    private static func runAlertTest(_ config: AlertsConfig) -> Int32 {
        guard config.anyChannel else {
            fail("No alert channel is on. Turn one on first: mersu-meter alert notification on")
            return 2
        }
        let own = ProcessInfo.processInfo.processIdentifier
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: "dev.bgenc.mersu.meter")
            .contains { $0.processIdentifier != own }
        guard running else {
            fail("Mersu Meter is not running. Open it and run the test again.")
            return 1
        }
        DistributedNotificationCenter.default().postNotificationName(
            AlertSignal.test,
            object: nil,
            userInfo: nil,
            deliverImmediately: true
        )
        print("Test alert sent through the running app: \(config.summary).")
        return 0
    }

    private static func applyAlertArguments(_ arguments: [String], to config: inout AlertsConfig, test: inout Bool) throws {
        var index = 0
        while index < arguments.count {
            let raw = arguments[index]
            index += 1
            var key = raw.lowercased()
            var inline: String?
            if let equals = raw.firstIndex(of: "=") {
                key = String(raw[..<equals]).lowercased()
                inline = String(raw[raw.index(after: equals)...])
            }

            func value(_ complaint: String) throws -> String {
                if let inline { return inline }
                guard index < arguments.count else { throw UsageError.message(complaint) }
                defer { index += 1 }
                return arguments[index]
            }

            switch key {
            case "on":
                guard inline == nil else { throw UsageError.message("Use on its own to turn every alert channel on.") }
                config.notification = true
                config.popup = true
                config.menuBarMark = true
            case "off":
                guard inline == nil else { throw UsageError.message("Use off on its own to turn every alert channel off.") }
                config.notification = false
                config.popup = false
                config.menuBarMark = false
                config.command = ""
            case "notification", "notifications", "notify":
                config.notification = try flag(try value("notification needs on or off."))
            case "popup":
                config.popup = try flag(try value("popup needs on or off."))
            case "mark", "menubar", "badge":
                config.menuBarMark = try flag(try value("mark needs on or off."))
            case "command", "shell":
                config.command = try value("command needs a shell command, or '' to clear it.")
            case "test":
                guard inline == nil else { throw UsageError.message("Use test on its own.") }
                test = true
            case "repeat":
                let text = try value("repeat needs a number of minutes, 0 or more.")
                guard let minutes = Double(text), minutes >= 0 else {
                    throw UsageError.message("repeat takes a number of minutes, 0 or more.")
                }
                config.repeatMinutes = minutes
            default:
                throw UsageError.message("Unknown alert setting '\(raw)'. Use notification, popup, mark, command, repeat, test, on or off.")
            }
        }
    }

    private static func flag(_ text: String) throws -> Bool {
        switch text.lowercased() {
        case "on", "true", "yes", "1", "enabled": return true
        case "off", "false", "no", "0", "disabled": return false
        default: throw UsageError.message("Expected on or off, got '\(text)'.")
        }
    }

    private static func alertText(_ config: AlertsConfig, changed: Bool) -> String {
        let command = config.commandText.isEmpty ? "(none)" : config.commandText
        let repeatText = config.repeatMinutes > 0 ? "every \(shortText(config.repeatMinutes, places: 1)) min" : "once per window"
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let path = Paths.alertsFile.path
        let shownPath = path.hasPrefix(home) ? "~" + path.dropFirst(home.count) : path
        var lines = [
            "Alerts fire when a window turns red in Meter:",
            "  notification   \(config.notification ? "on" : "off")",
            "  popup          \(config.popup ? "on" : "off")",
            "  menu bar mark  \(config.menuBarMark ? "on" : "off")",
            "  command        \(command)",
            "  repeat         \(repeatText)",
            "Stored in \(shownPath).",
        ]
        if changed { lines.append("Meter picks this up at once when it is running, otherwise on its next refresh.") }
        return lines.joined(separator: "\n")
    }

    private static func alertJSON(_ config: AlertsConfig) -> [String: Any] {
        [
            "notification": config.notification,
            "popup": config.popup,
            "menu_bar_mark": config.menuBarMark,
            "command": config.command,
            "repeat_minutes": jsonNumber(config.repeatMinutes),
            "file": Paths.alertsFile.path,
        ]
    }

    // MARK: - Text output

    private static func humanBlock(_ state: ProviderState) -> String {
        var lines: [String] = []
        lines.append(header(state))

        if let error = state.error {
            lines.append("  Error: \(error)")
            return lines.joined(separator: "\n")
        }
        guard !state.windows.isEmpty else {
            lines.append("  No usage to show.")
            return lines.joined(separator: "\n")
        }
        for window in state.windows {
            lines.append("  \(window.label) (\(window.short)): \(humanWindow(window))")
        }
        return lines.joined(separator: "\n")
    }

    private static func header(_ state: ProviderState) -> String {
        var header = "\(state.name) (\(state.id))"
        if let source = state.source { header += " — \(source)" }
        if let captured = state.capturedAt { header += " · updated \(ageText(captured))" }
        return header
    }

    private static func humanWindow(_ window: UsageWindow) -> String {
        var parts: [String] = []
        if window.isUncapped {
            parts.append(window.detail ?? "on")
        } else {
            let left = Int(((1 - window.used) * 100).rounded())
            parts.append("\(percentText(window.used)) used")
            parts.append("\(left)% left")
            if let detail = window.detail { parts.append(detail) }
            if let remaining = window.remainingAmount {
                parts.append("\(money(remaining, currency: window.currency)) left")
            }
        }
        if let drop = dropText(for: window) {
            parts.append(drop.prefix(1).lowercased() + String(drop.dropFirst()))
        } else if let date = window.resetsAt {
            parts.append(resetText(date))
        }
        if window.needsAttention { parts.append("warning") }
        return parts.joined(separator: " · ")
    }

    private static func rateBlock(
        _ state: ProviderState,
        history: [UsageSample],
        options: Options,
        now: Date
    ) -> String {
        var lines: [String] = [header(state)]
        if let error = state.error {
            lines.append("  Error: \(error)")
            return lines.joined(separator: "\n")
        }
        guard !state.windows.isEmpty else {
            lines.append("  No usage to show.")
            return lines.joined(separator: "\n")
        }
        for window in state.windows {
            let rate = WindowRate(window: window, provider: state.id, samples: history, now: now, lookback: options.lookback)
            lines.append("  \(window.label) (\(window.short)): \(rateWindowText(window, rate: rate))")
        }
        return lines.joined(separator: "\n")
    }

    private static func rateWindowText(_ window: UsageWindow, rate: WindowRate) -> String {
        var parts: [String] = []
        if window.isUncapped {
            parts.append(window.detail ?? "on")
        } else {
            parts.append("\(percentText(window.used)) used")
        }

        if let percent = rate.recentPercentPerHour, let span = rate.recentSeconds {
            var text = "recent \(rateText(percent))%/h"
            if let amount = rate.recentAmountPerHour {
                text += " (\(amountRateText(amount, currency: window.currency))/h)"
            }
            parts.append(text + " over \(spanText(span))")
        } else if let amount = rate.recentAmountPerHour, let span = rate.recentSeconds {
            parts.append("recent \(amountRateText(amount, currency: window.currency))/h over \(spanText(span))")
        } else {
            parts.append("recent not measured")
        }
        if let average = rate.averagePercentPerHour { parts.append("average \(rateText(average))%/h") }
        if let safe = rate.safePercentPerHour { parts.append("safe \(rateText(safe))%/h") }
        if let out = rate.runsOutInSeconds { parts.append("runs out in \(spanText(out))") }

        if let drop = dropText(for: window) {
            parts.append(drop.prefix(1).lowercased() + String(drop.dropFirst()))
        } else if let date = window.resetsAt {
            parts.append(resetText(date))
        }
        if window.needsAttention { parts.append("warning") }
        return parts.joined(separator: " · ")
    }

    private static func amountRateText(_ value: Double, currency: String?) -> String {
        let code = ((currency ?? "").isEmpty ? "USD" : currency!).uppercased()
        let magnitude = abs(value)
        let places = magnitude >= 0.01 ? 2 : (magnitude >= 0.0001 ? 4 : 8)
        let text = decimalText(value, places: places)
        return code == "USD" ? "$\(text)" : "\(text) \(code)"
    }

    // MARK: - JSON output

    private static let iso: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()

    private static func round1(_ value: Double) -> Double {
        (value * 10).rounded() / 10
    }

    private static func round4(_ value: Double) -> Double {
        (value * 10_000).rounded() / 10_000
    }

    /// JSONSerialization prints a Double with every digit it holds, so 29% came
    /// out as 28.999999999999996. A decimal number prints as the JSON number
    /// the value was reported as.
    private static func jsonNumber(_ value: Double) -> Any {
        NSDecimalNumber(string: decimalText(value), locale: Locale(identifier: "en_US_POSIX"))
    }

    private static func orNull<T>(_ value: T?) -> Any {
        guard let value else { return NSNull() }
        return value
    }

    /// `precise` keeps the numbers exactly as the provider reported them, which
    /// is what rate output is measured from. The plain read output rounds them
    /// the way the menu bar and the panel do.
    private static func windowJSON(_ window: UsageWindow, precise: Bool = false) -> [String: Any] {
        let used = window.isUncapped ? nil : window.used
        let values: (Any, Any, Any)
        if let used {
            if precise {
                values = (jsonNumber(used), jsonNumber(used * 100), jsonNumber((1 - used) * 100))
            } else {
                values = (jsonNumber(round4(used)), jsonNumber(round1(used * 100)), jsonNumber(round1((1 - used) * 100)))
            }
        } else {
            values = (NSNull(), NSNull(), NSNull())
        }

        var dict: [String: Any] = [
            "id": window.id,
            "short": window.short,
            "label": window.label,
            "used": values.0,
            "used_percent": values.1,
            "remaining_percent": values.2,
            "needs_attention": window.needsAttention,
            "uncapped": window.isUncapped,
        ]
        dict["detail"] = window.detail ?? NSNull()
        if let resets = window.resetsAt {
            dict["resets_at"] = iso.string(from: resets)
            dict["resets_in_seconds"] = Int(max(0, resets.timeIntervalSinceNow).rounded())
        } else {
            dict["resets_at"] = NSNull()
            dict["resets_in_seconds"] = NSNull()
        }
        dict["period_seconds"] = window.period ?? NSNull()
        dict["regen_percent"] = window.regenAmount.map { jsonNumber(round1($0 * 100)) } ?? NSNull()
        switch window.pace() {
        case .unknown:
            dict["pace"] = NSNull()
        case .lasting:
            dict["pace"] = "lasting"
        case .runningOut(let left):
            dict["pace"] = "running_out"
            dict["runs_out_in_seconds"] = Int(max(0, left).rounded())
        }
        if let spent = window.spent { dict["amount_spent"] = jsonNumber(spent) }
        if let limit = window.limit { dict["amount_limit"] = jsonNumber(limit) }
        if let remaining = window.remainingAmount { dict["amount_remaining"] = jsonNumber(remaining) }
        if let currency = window.currency { dict["currency"] = currency }
        return dict
    }

    private static func providerJSON(_ state: ProviderState, windows: [[String: Any]]) -> [String: Any] {
        var row: [String: Any] = [
            "id": state.id,
            "name": state.name,
            "kind": state.kind,
            "ok": state.error == nil,
            "error": state.error ?? NSNull(),
            "source": state.source ?? NSNull(),
            "windows": windows,
        ]
        row["captured_at"] = state.capturedAt.map { iso.string(from: $0) } ?? NSNull()
        return row
    }

    private static func jsonRoot(_ states: [ProviderState]) -> [String: Any] {
        [
            "schema_version": 1,
            "generated_at": iso.string(from: Date()),
            "providers": states.map { providerJSON($0, windows: $0.windows.map { windowJSON($0) }) },
        ]
    }

    private static func rateRootJSON(
        _ states: [ProviderState],
        history: [UsageSample],
        options: Options,
        now: Date
    ) -> [String: Any] {
        let rows = states.map { state in
            providerJSON(state, windows: state.windows.map { window in
                var dict = windowJSON(window, precise: true)
                let rate = WindowRate(window: window, provider: state.id, samples: history, now: now, lookback: options.lookback)
                dict["rate"] = windowRateJSON(rate)
                return dict
            })
        }
        return [
            "schema_version": 1,
            "generated_at": iso.string(from: now),
            "lookback_seconds": Int(options.lookback),
            "days": options.days,
            "providers": rows,
        ]
    }

    private static func windowRateJSON(_ rate: WindowRate) -> [String: Any] {
        [
            "recent_percent_per_hour": orNull(rate.recentPercentPerHour.map(jsonNumber)),
            "recent_amount_per_hour": orNull(rate.recentAmountPerHour.map(jsonNumber)),
            "recent_over_seconds": orNull(rate.recentSeconds.map { Int($0.rounded()) }),
            "recent_samples": orNull(rate.recentSamples),
            "average_percent_per_hour": orNull(rate.averagePercentPerHour.map(jsonNumber)),
            "safe_percent_per_hour": orNull(rate.safePercentPerHour.map(jsonNumber)),
            "runs_out_in_seconds": orNull(rate.runsOutInSeconds.map { Int($0.rounded()) }),
            "runs_out_at": orNull(rate.runsOutAt.map { iso.string(from: $0) }),
            "lasts_until_reset": orNull(rate.lastsUntilReset),
        ]
    }

    private static func printJSON(_ object: [String: Any]) {
        guard let data = try? JSONSerialization.data(
            withJSONObject: object,
            options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        ), let text = String(data: data, encoding: .utf8) else {
            fail("Could not encode JSON output.")
            return
        }
        print(text)
    }

    private static func fail(_ message: String) {
        FileHandle.standardError.write(Data((message + "\n").utf8))
    }

    private static var appVersion: String {
        (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "?"
    }

    private static func helpText() -> String {
        """
        mersu-meter — read subscription and API usage from Mersu Meter

        USAGE
          mersu-meter [provider ...] [--json]
          mersu-meter rate [provider ...] [--json | --csv]
          mersu-meter list [--json]
          mersu-meter alert [setting value ...] [--json]
          mersu-meter --help
          mersu-meter --version

        With no provider, every configured provider is read. Name one or more by id,
        kind or name. Reads are live and use the same settings and keys as the app.
        Claude Code is asked with its own /usage command, which spends no model turn.
        rate is also spelled history. alert is also spelled alerts.

        EXAMPLES
          mersu-meter                   all configured providers
          mersu-meter claude            Claude Code limits and usage credits
          mersu-meter openrouter        OpenRouter
          mersu-meter claude --json     machine-readable output for scripts and agents
          mersu-meter rate              how fast each window is being spent
          mersu-meter rate --json       the same as numbers, for an automation
          mersu-meter rate claude --window wk --csv
                                        Claude's weekly samples, date and usage
          mersu-meter alert             what alerts do right now
          mersu-meter alert notification on popup on
          mersu-meter alert command 'terminal-notifier -title "$METER_ALERT_TITLE" -message "$METER_ALERT_BODY"'
          mersu-meter alert repeat 60
          mersu-meter alert test        fire a test alert through the channels that are on
          mersu-meter alert off         every channel off

        ALERTS
          An alert fires when a window turns red in the app: 90% or more used,
          or an average rate that runs the allowance out before it resets. It
          fires once when the window turns red, and again after repeat minutes
          while it stays red. Each alert setting:

            notification on|off   a macOS notification from Meter
            popup on|off          a window in the corner of the screen
            mark on|off           a warning mark ahead of the menu bar numbers,
                                  which also shows a window hidden from the bar
            command <shell>       a shell command, or '' to clear it
            repeat <minutes>      how often to remind while a window stays red,
                                  0 for once per window (default)
            test                  send a made-up alert through every channel
                                  that is on, to see that it works
            on, off               every channel on, or every channel off

          Settings reach the running app at once, and always on its next
          refresh. They live in alerts.json next to providers.json. test needs
          the app running, because the app owns every channel; it exits 1 when
          the app is not running and 2 when no channel is on.

          The shell command runs once per alerting window with these variables:

            METER_ALERT_PROVIDER         provider id, like claude
            METER_ALERT_PROVIDER_NAME    provider name, like Claude
            METER_ALERT_WINDOW           window id, like seven_day
            METER_ALERT_SHORT            short name, like wk
            METER_ALERT_LABEL            window label, like Week
            METER_ALERT_USED_PERCENT     percent of the allowance used
            METER_ALERT_REASON           running_out or high_usage
            METER_ALERT_TITLE            "Claude Week"
            METER_ALERT_BODY             one sentence saying what happened
            METER_ALERT_MESSAGE          title and body together
            METER_ALERT_RESETS_AT        reset time, ISO 8601, when known
            METER_ALERT_RUNS_OUT_IN_SECONDS  time until the allowance is gone,
                                      when the rate is what turned it red

          and the same alert as JSON on stdin:

            { "schema_version": 1, "generated_at": "...", "alert": { ... } }

          The command gets 30 seconds. Its exit code and output go to the log.

        RATE
          rate reads every provider, then measures how fast each window is being
          spent from the readings Meter records on every read, one a minute while
          someone is at the Mac. Each window shows:

            recent    percent of the allowance per hour, measured over --lookback
            average   percent per hour since the window opened, the rate the app
                      warns about when it would run out before the reset
            safe      the fastest rate that still lasts until the window resets
            runs out  when the allowance would be gone at the recent rate

          A drop in usage starts the measurement over, since a window that reset or
          refilled has not spent anything backward. Windows with no cap have no
          percent to measure, so they carry a spend per hour instead.

        OPTIONS
          --json, --format json         print JSON instead of text
          --format text                 print text (default)
          --csv, --format csv           print the recorded samples, without reading
          --lookback <time>             how far back the recent rate looks (1h)
          --window <name>               one window only, by id or short name
          --days <n>                    how much history to read (7, up to 14)
          all                           read every configured provider
          list, providers               list configured providers without reading
          -h, --help                    show this help
          -V, --version                 show the version

        CSV
          One row per recorded reading, oldest first, with dates in UTC and usage in
          percent of the window's allowance, as the provider reported it: Claude in
          whole percents, Synthetic with its decimals. Windows with no cap have no
          percent to log, so they are left out; their spend is in JSON.

            date,usage
            2026-12-27T08:38:33.123Z,29

          With more than one window in the output, provider and window come first:

            date,provider,window,usage

        OUTPUT
          Every window shows how much is used and how much is left, its reset time,
          and for money windows the amount spent, cap and remaining amount. JSON
          output carries the same fields, with percent and money values as numbers.
          rate adds a rate object to each window:

            recent_percent_per_hour    the rate over --lookback, null until measured
            recent_amount_per_hour     the same in money for windows measured in it
            recent_over_seconds        what that rate was measured over
            recent_samples             how many readings it came from
            average_percent_per_hour   the rate since the window opened
            safe_percent_per_hour      the fastest rate that lasts until the reset
            runs_out_in_seconds        when the allowance goes at the recent rate
            runs_out_at                the same as a time
            lasts_until_reset          whether the recent rate reaches the reset

        EXIT STATUS
          0  every requested provider answered
          1  at least one provider could not be read
          2  the command line was not understood
        """
    }
}
