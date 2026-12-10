import Foundation

struct LoadContext: Sendable {
    /// Whether reading this provider may spend a request. Background refreshes
    /// leave it off so the meter does not charge the plan it measures.
    var probe: Bool = false
}

protocol UsageProvider: Sendable {
    var id: String { get }
    var name: String { get }
    func load(_ context: LoadContext) async throws -> ProviderReading
}

// MARK: - Configuration

struct WindowSpec: Codable, Sendable {
    var short: String?
    var label: String
    var used: String
    var scale: Double?
    var resets_at: String?
    var period: Double?
    var detail: String?
}

struct ProviderConfig: Codable, Sendable {
    var kind: String
    var id: String?
    var name: String?
    var command: String?
    var captured_at: String?
    var windows: [WindowSpec]?
}

struct MeterConfig: Codable, Sendable {
    var refreshSeconds: Double?
    var providers: [ProviderConfig]
}

let defaultConfig = MeterConfig(
    refreshSeconds: 60,
    providers: [ProviderConfig(kind: "claude", id: "claude", name: "Claude")]
)

func loadConfig() -> MeterConfig {
    if let config = storedConfig() {
        return config
    }
    saveConfig(defaultConfig)
    return defaultConfig
}

func storedConfig() -> MeterConfig? {
    guard let data = try? Data(contentsOf: Paths.configFile),
          let config = try? JSONDecoder().decode(MeterConfig.self, from: data),
          !config.providers.isEmpty else { return nil }
    return config
}

func saveConfig(_ config: MeterConfig) {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    guard let data = try? encoder.encode(config) else { return }
    try? data.write(to: Paths.configFile, options: .atomic)
}

func makeProviders(_ config: MeterConfig) -> [UsageProvider] {
    config.providers.compactMap { entry in
        switch entry.kind {
        case "claude":
            return ClaudeProvider(id: entry.id ?? "claude", name: entry.name ?? "Claude")
        case "synthetic", "opencode", "openrouter":
            return TokenProvider(
                id: entry.id ?? entry.kind,
                name: entry.name ?? APICatalog.spec(for: entry.kind)?.name ?? entry.kind,
                kind: entry.kind
            )
        case "command":
            guard let command = entry.command, let windows = entry.windows, !windows.isEmpty else { return nil }
            return CommandProvider(
                id: entry.id ?? command,
                name: entry.name ?? command,
                command: command,
                capturedAtPath: entry.captured_at,
                windows: windows
            )
        default:
            return nil
        }
    }
}

// MARK: - API providers

struct APICatalog {
    struct Spec: Identifiable, Sendable {
        let kind: String
        let name: String
        let placeholder: String
        var help: String? = nil

        var id: String { kind }
    }

    static let all: [Spec] = [
        Spec(
            kind: "opencode",
            name: "OpenCode Go",
            placeholder: "oc_sk_...",
            help: "Needs a service account API key with read-only permission."
        ),
        Spec(kind: "openrouter", name: "OpenRouter", placeholder: "sk-..."),
        Spec(kind: "synthetic", name: "Synthetic.new", placeholder: "syn_..."),
    ]

    static func spec(for kind: String) -> Spec? {
        all.first { $0.kind == kind }
    }
}

struct TokenProvider: UsageProvider {
    let id: String
    let name: String
    let kind: String

    func load(_ context: LoadContext) async throws -> ProviderReading {
        guard let token = TokenStore.token(for: id), !token.isEmpty else {
            Log.warn("\(kind): no API key stored under \(id)")
            throw MeterError.noData("No API key yet. Add one in Settings.")
        }

        switch kind {
        case "synthetic":
            let root = try await HTTP.getJSON("https://api.synthetic.new/v2/quotas", bearer: token)
            return try Self.synthetic(root)
        case "opencode":
            let root: [String: Any]
            do {
                root = try await HTTP.getJSON("https://opencode.ai/inference/go/v1/usage", bearer: token)
            } catch MeterError.noData(let reason) where reason.contains("404") {
                root = try await HTTP.getJSON("https://opencode.ai/zen/go/v1/usage", bearer: token)
            }
            return try Self.openCode(root)
        case "openrouter":
            return try await Self.openRouter(token: token)
        default:
            throw MeterError.noData("Unknown provider kind \(kind).")
        }
    }

    private static func percentUsed(_ bucket: [String: Any]) -> Double? {
        if let remaining = number(bucket["percentRemaining"]) { return clamp01(1 - remaining / 100) }
        if let used = number(bucket["percentUsed"]) ?? number(bucket["usedPercentage"]) { return clamp01(used / 100) }
        if let used = number(bucket["used"]), let limit = number(bucket["limit"]), limit > 0 {
            return clamp01(used / limit)
        }
        return nil
    }

    private static func unexpected(_ provider: String, _ keys: [String]) -> MeterError {
        .noData("\(provider) returned no quota fields Meter knows. Top-level keys: \(keys.sorted().joined(separator: ", ")).")
    }

    static func synthetic(_ root: [String: Any]) throws -> ProviderReading {
        let data = root["data"] as? [String: Any] ?? root
        var windows: [UsageWindow] = []

        func add(_ key: String, _ short: String, _ label: String, _ bucket: [String: Any]?, period: TimeInterval) {
            guard let bucket, let used = percentUsed(bucket) else { return }
            windows.append(UsageWindow(
                id: key,
                short: short,
                label: label,
                used: used,
                resetsAt: timestamp(bucket["nextRegenAt"] ?? bucket["resetsAt"] ?? bucket["renewsAt"]),
                // Synthetic hands back a few percent at a time instead of starting
                // the week over, and says how much with the time it comes back.
                regenAmount: number(bucket["nextRegenPercent"]).map { clamp01($0 / 100) },
                period: period
            ))
        }

        add("five_hour", "5h", "Session", data["rollingFiveHourLimit"] as? [String: Any], period: 5 * 3600)
        add("week", "wk", "Week", data["planWeeklyLimit"] as? [String: Any] ?? data["weeklyTokenLimit"] as? [String: Any], period: 7 * 86_400)
        if let search = data["search"] as? [String: Any] {
            add("search", "search", "Search (hourly)", search["hourly"] as? [String: Any], period: 3600)
        }

        guard !windows.isEmpty else { throw unexpected("Synthetic", Array(data.keys)) }
        return ProviderReading(windows: windows, capturedAt: Date(), source: "Synthetic")
    }

    static func openCode(_ root: [String: Any]) throws -> ProviderReading {
        let data = root["data"] as? [String: Any] ?? root
        let usage = data["usage"] as? [String: Any] ?? data
        var windows: [UsageWindow] = []

        func add(_ key: String, _ short: String, _ label: String, _ bucket: [String: Any]?, period: TimeInterval) {
            guard let bucket,
                  let used = number(bucket["percent"]) ?? number(bucket["usagePercent"]) else { return }
            var resets: Date?
            if let seconds = number(bucket["resetInSec"]) ?? number(bucket["resetInSeconds"]) {
                resets = Date().addingTimeInterval(seconds)
            }
            if let raw = bucket["resetsAt"] ?? bucket["resetAt"], let parsed = timestamp(raw) {
                resets = parsed
            }
            windows.append(UsageWindow(
                id: key,
                short: short,
                label: label,
                used: clamp01(used / 100),
                resetsAt: resets,
                period: period
            ))
        }

        add("five_hour", "5h", "Session", usage["rolling"] as? [String: Any] ?? usage["rollingUsage"] as? [String: Any], period: 5 * 3600)
        add("week", "wk", "Week", usage["weekly"] as? [String: Any] ?? usage["weeklyUsage"] as? [String: Any], period: 7 * 86_400)
        add("month", "mo", "Month", usage["monthly"] as? [String: Any] ?? usage["monthlyUsage"] as? [String: Any], period: 30 * 86_400)

        guard !windows.isEmpty else { throw unexpected("OpenCode", Array(usage.keys)) }
        return ProviderReading(windows: windows, capturedAt: Date(), source: "OpenCode Go")
    }

    private static func period(for interval: String) -> TimeInterval? {
        switch interval.lowercased() {
        case "daily", "day": return 86_400
        case "weekly", "week": return 7 * 86_400
        case "monthly", "month": return 30 * 86_400
        case "yearly", "annual", "year": return 365 * 86_400
        default: return nil
        }
    }

    static func openRouter(token: String) async throws -> ProviderReading {
        let root = try await HTTP.getJSON("https://openrouter.ai/api/v1/key", bearer: token)
        let data = root["data"] as? [String: Any] ?? root
        var windows: [UsageWindow] = []

        if let budgets = data["budgets"] as? [[String: Any]] {
            for (index, budget) in budgets.enumerated() {
                guard let limit = number(budget["limit_usd"]), limit > 0 else { continue }
                let spend = number(budget["spend_usd"]) ?? 0
                let interval = (budget["reset_interval"] as? String) ?? "budget"
                windows.append(UsageWindow(
                    id: "budget-\(index)",
                    short: interval,
                    label: "\(interval.capitalized) budget",
                    used: clamp01(spend / limit),
                    resetsAt: timestamp(budget["resets_at"]),
                    period: period(for: interval),
                    detail: "\(dollars(spend)) of \(dollars(limit))"
                ))
            }
        }

        if windows.isEmpty, let limit = number(data["limit"]), limit > 0 {
            let spend = number(data["usage"]) ?? 0
            let interval = (data["limit_reset"] as? String) ?? "monthly"
            windows.append(UsageWindow(
                id: "key",
                short: interval,
                label: "Key limit",
                used: clamp01(spend / limit),
                resetsAt: timestamp(data["resets_at"]),
                period: period(for: interval),
                detail: "\(dollars(spend)) of \(dollars(limit))"
            ))
        }

        if windows.isEmpty {
            let credits = try await HTTP.getJSON("https://openrouter.ai/api/v1/credits", bearer: token)
            let payload = credits["data"] as? [String: Any] ?? credits
            if let total = number(payload["total_credits"]), total > 0 {
                let spent = number(payload["total_usage"]) ?? 0
                windows.append(UsageWindow(
                    id: "credits",
                    short: "credits",
                    label: "Credits",
                    used: clamp01(spent / total),
                    resetsAt: nil,
                    detail: "\(dollars(spent)) of \(dollars(total))"
                ))
            }
        }

        guard !windows.isEmpty else {
            throw MeterError.noData("This OpenRouter key has no spending limit or credits to show.")
        }
        let weekly = number(data["usage_weekly"]).map { dollars($0) }
        return ProviderReading(
            windows: windows,
            capturedAt: Date(),
            source: weekly.map { "OpenRouter, \($0) this week" } ?? "OpenRouter"
        )
    }
}

// MARK: - Claude

enum ClaudeLimits {
    struct Spec {
        let key: String
        let short: String
        let label: String
        let period: TimeInterval
    }

    static let specs: [Spec] = [
        Spec(key: "five_hour", short: "5h", label: "Session", period: 5 * 3600),
        Spec(key: "seven_day", short: "wk", label: "Week", period: 7 * 86_400),
        Spec(key: "seven_day_opus", short: "opus", label: "Week · Opus", period: 7 * 86_400),
        Spec(key: "seven_day_sonnet", short: "sonnet", label: "Week · Sonnet", period: 7 * 86_400),
    ]
}

struct ClaudeProvider: UsageProvider {
    let id: String
    let name: String

    private static let cacheIsFreshFor: TimeInterval = 300

    func load(_ context: LoadContext) async throws -> ProviderReading {
        let statusline = try? ClaudeStatuslineProvider.read()
        if let statusline, let captured = statusline.capturedAt,
           Date().timeIntervalSince(captured) < Self.cacheIsFreshFor {
            Log.info("claude: status line cache is \(ageText(captured)) old, no request")
            return statusline
        }

        let known = [statusline, ClaudeProbe.lastReading()].compactMap { $0 }
        let newest = known.max { ($0.capturedAt ?? .distantPast) < ($1.capturedAt ?? .distantPast) }

        var failure: String?
        if context.probe {
            Log.info("claude: probing, status line cache \(statusline == nil ? "missing" : "stale")")
            switch await ClaudeProbe.usingBestCLI(paying: true) {
            case .reading(let reading): return reading
            case .failure(let reason): failure = reason
            case .unsupported(let reason): failure = reason
            }
        } else if Self.backgroundProbeDue(newest) {
            // A meter that only moves when it is clicked cannot warn about a limit
            // reached in another window, and `/usage` costs nothing to run.
            Log.info("claude: probing, the newest reading is \(newest?.capturedAt.map { ageText($0) } ?? "missing")")
            switch await ClaudeProbe.usingBestCLI(paying: false) {
            case .reading(let reading): return reading
            case .failure(let reason): failure = reason
            case .unsupported(let reason): failure = reason
            }
        } else {
            Log.info("claude: background refresh, reading what is already known")
        }

        if let newest {
            Log.warn("claude: showing the reading from \(newest.capturedAt.map { ageText($0) } ?? "an unknown time")")
            return newest
        }
        throw MeterError.noData(failure ?? "No message from Claude Code yet.")
    }

    /// Asks from the background only when what is known has gone stale, and only
    /// as often as the probe itself allows, so a failing probe is not retried on
    /// every tick.
    private static func backgroundProbeDue(_ newest: ProviderReading?) -> Bool {
        guard ClaudeProbe.backgroundProbeDue() else { return false }
        guard let captured = newest?.capturedAt else { return true }
        return Date().timeIntervalSince(captured) >= ClaudeProbe.backgroundInterval
    }
}

/// Claude Code hands usage to its status line whenever an interactive session runs.
struct ClaudeStatuslineProvider: UsageProvider {
    let id: String
    let name: String

    func load(_ context: LoadContext) async throws -> ProviderReading { try Self.read() }

    static func read() throws -> ProviderReading {
        let url = Paths.statuslineCache
        guard let data = try? Data(contentsOf: url), let root = jsonObject(data) else {
            throw MeterError.noData("No message from Claude Code yet.")
        }
        let limits = root["rate_limits"] as? [String: Any] ?? [:]

        var windows: [UsageWindow] = []
        for spec in ClaudeLimits.specs {
            guard let bucket = limits[spec.key] as? [String: Any],
                  let used = number(bucket["used_percentage"]) else { continue }
            windows.append(UsageWindow(
                id: spec.key,
                short: spec.short,
                label: spec.label,
                used: used / 100,
                resetsAt: timestamp(bucket["resets_at"]),
                period: spec.period
            ))
        }
        guard !windows.isEmpty else {
            throw MeterError.noData("Claude Code reported no plan limits. They show on Pro, Max and Ultra.")
        }

        return ProviderReading(windows: windows, capturedAt: modificationDate(url), source: "Claude Code")
    }
}

// MARK: - Any command

struct CommandProvider: UsageProvider {
    let id: String
    let name: String
    let command: String
    let capturedAtPath: String?
    let windows: [WindowSpec]

    func load(_ context: LoadContext) async throws -> ProviderReading {
        let command = self.command
        let started = Date()
        let result = try await Task.detached(priority: .utility) {
            try runCommand(command)
        }.value
        let data = result.data
        Log.info("command provider: exit \(result.status), \(data.count) bytes in \(seconds(since: started))")

        guard let root = jsonObject(data) else {
            throw MeterError.noData("The command did not print a JSON object.")
        }

        var readings: [UsageWindow] = []
        for spec in windows {
            guard let raw = number(value(at: spec.used, in: root)) else { continue }
            let divisor = spec.scale ?? 100
            readings.append(UsageWindow(
                id: spec.used,
                short: spec.short ?? spec.label,
                label: spec.label,
                used: divisor == 0 ? raw : raw / divisor,
                resetsAt: spec.resets_at.flatMap { timestamp(value(at: $0, in: root)) },
                period: spec.period,
                detail: spec.detail.flatMap { value(at: $0, in: root) as? String }
            ))
        }
        guard !readings.isEmpty else {
            throw MeterError.noData("The command printed none of the configured fields.")
        }

        let captured = capturedAtPath.flatMap { timestamp(value(at: $0, in: root)) } ?? Date()
        return ProviderReading(windows: readings, capturedAt: captured, source: nil)
    }
}
