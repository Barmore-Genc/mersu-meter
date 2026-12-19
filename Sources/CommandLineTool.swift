import Foundation

/// The `mersu-meter` command: reads the same providers the app does, live,
/// from the same config and Keychain, and prints them for a person or an AI
/// agent. The Settings window installs a small wrapper that runs the app
/// binary with `--cli`, so this code lives in the app itself.
enum CommandLineTool {
    private enum Command {
        case read
        case list
        case help
        case version
    }

    private struct Options {
        var command: Command = .read
        var json = false
        var selectors: [String] = []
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
        case .read:
            code = await read(options)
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

            if argument.hasPrefix("--format=") {
                try setFormat(String(argument.dropFirst("--format=".count)), in: &options)
                continue
            }

            switch argument {
            case "-h", "--help", "help":
                options.command = .help
            case "-V", "--version", "version":
                options.command = .version
            case "--json":
                options.json = true
            case "--format":
                guard index < arguments.count else {
                    throw UsageError.message("--format needs a value: text or json.")
                }
                try setFormat(arguments[index], in: &options)
                index += 1
            case "list", "providers":
                if options.command == .read { options.command = .list }
            case "all":
                options.selectors.removeAll()
            default:
                if argument.hasPrefix("-") {
                    throw UsageError.message("Unknown option '\(argument)'.")
                }
                options.selectors.append(argument)
            }
        }
        if options.command == .list && !options.selectors.isEmpty {
            throw UsageError.message("list takes no provider names.")
        }
        return options
    }

    private static func setFormat(_ raw: String, in options: inout Options) throws {
        switch raw.lowercased() {
        case "json": options.json = true
        case "text", "human": options.json = false
        default: throw UsageError.message("Unknown format '\(raw)'. Use text or json.")
        }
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

    // MARK: - Commands

    private static func list(_ options: Options) -> Int32 {
        let entries = configuredEntries()
        if options.json {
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
        let loaded = states.compactMap { $0 }
        let failed = loaded.contains { $0.error != nil }

        if options.json {
            printJSON(jsonRoot(loaded))
        } else {
            print(loaded.map(humanBlock).joined(separator: "\n\n"))
        }
        Log.info("cli: done in \(seconds(since: started)), \(failed ? "with errors" : "ok")")
        return failed ? 1 : 0
    }

    // MARK: - Text output

    private static func humanBlock(_ state: ProviderState) -> String {
        var lines: [String] = []
        var header = "\(state.name) (\(state.id))"
        if let source = state.source { header += " — \(source)" }
        if let captured = state.capturedAt { header += " · updated \(ageText(captured))" }
        lines.append(header)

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
        if let regen = window.regenAmount, let date = window.resetsAt {
            let amount = percentText(regen)
            if date.timeIntervalSinceNow <= 0 {
                parts.append("regens \(amount) now")
            } else {
                parts.append("regens \(amount) in \(timeUntilText(date))")
            }
        } else if let date = window.resetsAt {
            parts.append(resetText(date))
        }
        if window.needsAttention { parts.append("warning") }
        return parts.joined(separator: " · ")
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

    private static func windowJSON(_ window: UsageWindow) -> [String: Any] {
        let metered = !window.isUncapped
        var dict: [String: Any] = [
            "id": window.id,
            "short": window.short,
            "label": window.label,
            "used": metered ? round4(window.used) : NSNull(),
            "used_percent": metered ? round1(window.used * 100) : NSNull(),
            "remaining_percent": metered ? round1((1 - window.used) * 100) : NSNull(),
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
        dict["regen_percent"] = window.regenAmount.map { round1($0 * 100) } ?? NSNull()
        switch window.pace() {
        case .unknown:
            dict["pace"] = NSNull()
        case .lasting:
            dict["pace"] = "lasting"
        case .runningOut(let left):
            dict["pace"] = "running_out"
            dict["runs_out_in_seconds"] = Int(max(0, left).rounded())
        }
        if let spent = window.spent { dict["amount_spent"] = spent }
        if let limit = window.limit { dict["amount_limit"] = limit }
        if let remaining = window.remainingAmount { dict["amount_remaining"] = remaining }
        if let currency = window.currency { dict["currency"] = currency }
        return dict
    }

    private static func jsonRoot(_ states: [ProviderState]) -> [String: Any] {
        let rows: [[String: Any]] = states.map { state in
            var row: [String: Any] = [
                "id": state.id,
                "name": state.name,
                "kind": state.kind,
                "ok": state.error == nil,
                "error": state.error ?? NSNull(),
                "source": state.source ?? NSNull(),
                "windows": state.windows.map(windowJSON),
            ]
            row["captured_at"] = state.capturedAt.map { iso.string(from: $0) } ?? NSNull()
            return row
        }
        return [
            "schema_version": 1,
            "generated_at": iso.string(from: Date()),
            "providers": rows,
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
          mersu-meter list [--json]
          mersu-meter --help
          mersu-meter --version

        With no provider, every configured provider is read. Name one or more by id,
        kind or name. Reads are live and use the same settings and keys as the app.
        Claude Code is asked with its own /usage command, which spends no model turn.

        EXAMPLES
          mersu-meter                   all configured providers
          mersu-meter claude            Claude Code limits and usage credits
          mersu-meter openrouter        OpenRouter
          mersu-meter claude --json     machine-readable output for scripts and agents

        OPTIONS
          --json, --format json         print JSON instead of text
          --format text                 print text (default)
          all                           read every configured provider
          list, providers               list configured providers without reading
          -h, --help                    show this help
          -V, --version                 show the version

        OUTPUT
          Every window shows how much is used and how much is left, its reset time,
          and for money windows the amount spent, cap and remaining amount. JSON
          output carries the same fields, with percent and money values as numbers.

        EXIT STATUS
          0  every requested provider answered
          1  at least one provider could not be read
          2  the command line was not understood
        """
    }
}
