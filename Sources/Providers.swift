import Foundation

protocol UsageProvider: Sendable {
    var id: String { get }
    var name: String { get }
    func load() async throws -> ProviderReading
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
        case "claude-desktop":
            return ClaudeDesktopProvider(id: entry.id ?? "claude-desktop", name: entry.name ?? "Claude")
        case "claude-statusline":
            return ClaudeStatuslineProvider(id: entry.id ?? "claude-code", name: entry.name ?? "Claude Code")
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
        let endpoint: String
        let docs: String
        let keyHint: String

        var id: String { kind }
    }

    static let all: [Spec] = [
        Spec(
            kind: "opencode",
            name: "OpenCode Go",
            endpoint: "https://opencode.ai/inference/go/v1/usage",
            docs: "https://opencode.ai/docs/console/go",
            keyHint: "API key from OpenCode Console"
        ),
        Spec(
            kind: "openrouter",
            name: "OpenRouter",
            endpoint: "https://openrouter.ai/api/v1/key",
            docs: "https://openrouter.ai/settings/keys",
            keyHint: "sk-or-v1-… key"
        ),
        Spec(
            kind: "synthetic",
            name: "Synthetic.new",
            endpoint: "https://api.synthetic.new/v2/quotas",
            docs: "https://dev.synthetic.new/docs/synthetic/quotas",
            keyHint: "API key from synthetic.new"
        ),
    ]

    static func spec(for kind: String) -> Spec? {
        all.first { $0.kind == kind }
    }
}

struct TokenProvider: UsageProvider {
    let id: String
    let name: String
    let kind: String

    func load() async throws -> ProviderReading {
        guard let token = TokenStore.token(for: id), !token.isEmpty else {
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

/// Percentages come from whichever of Claude's own two local sources is fresher:
/// Claude.app's usage cache, or the status line payload Claude Code hands a script.
/// Reset times only exist in the status line payload.
struct ClaudeProvider: UsageProvider {
    let id: String
    let name: String

    func load() async throws -> ProviderReading {
        let desktop = try? ClaudeDesktopProvider.read()
        let statusline = try? ClaudeStatuslineProvider.read()

        switch (desktop, statusline) {
        case (nil, nil):
            throw MeterError.noData("No usage yet. Open Claude, or start Claude Code with Meter's settings file.")
        case (let desktop?, nil):
            return desktop
        case (nil, let statusline?):
            return statusline
        case (let desktop?, let statusline?):
            return merge(desktop, statusline)
        }
    }

    private func merge(_ desktop: ProviderReading, _ statusline: ProviderReading) -> ProviderReading {
        let statuslineIsFresher = (statusline.capturedAt ?? .distantPast) > (desktop.capturedAt ?? .distantPast)
        var windows: [UsageWindow] = []

        for key in ["five_hour", "seven_day"] {
            let live = statusline.windows.first { $0.id == key }
            let cached = desktop.windows.first { $0.id == key }
            let primary = statuslineIsFresher ? (live ?? cached) : (cached ?? live)
            guard let primary else { continue }
            windows.append(UsageWindow(
                id: key,
                short: primary.short,
                label: primary.label,
                used: primary.used,
                resetsAt: live?.resetsAt,
                period: primary.period,
                detail: primary.detail
            ))
        }

        for window in statusline.windows where !["five_hour", "seven_day"].contains(window.id) {
            windows.append(window)
        }

        return ProviderReading(
            windows: windows,
            capturedAt: statuslineIsFresher ? statusline.capturedAt : desktop.capturedAt,
            source: statuslineIsFresher ? "Claude Code" : "Claude.app cache"
        )
    }
}

struct ClaudeDesktopProvider: UsageProvider {
    let id: String
    let name: String

    func load() async throws -> ProviderReading { try Self.read() }

    static func read() throws -> ProviderReading {
        let url = Paths.desktopUsageHistory
        guard let data = try? Data(contentsOf: url), let root = jsonObject(data) else {
            throw MeterError.noData("Claude has not recorded plan usage on this Mac yet.")
        }
        guard let samples = root["samples"] as? [[String: Any]],
              let newest = samples.max(by: { (number($0["t"]) ?? 0) < (number($1["t"]) ?? 0) }),
              let usage = newest["u"] as? [String: Any] else {
            throw MeterError.noData("Claude's usage cache is empty. Open Claude while signed in.")
        }

        var windows: [UsageWindow] = []
        if let fiveHour = number(usage["fh"]) {
            windows.append(UsageWindow(id: "five_hour", short: "5h", label: "Session", used: fiveHour / 100, resetsAt: nil, period: 5 * 3600))
        }
        if let week = number(usage["sd"]) {
            windows.append(UsageWindow(id: "seven_day", short: "wk", label: "Week", used: week / 100, resetsAt: nil, period: 7 * 86_400))
        }
        if let extra = number(usage["xu"]), extra > 0 {
            windows.append(UsageWindow(id: "extra", short: "extra", label: "Extra usage", used: extra / 100, resetsAt: nil))
        }
        guard !windows.isEmpty else {
            throw MeterError.noData("Claude's usage cache has no percentages for this plan.")
        }

        return ProviderReading(windows: windows, capturedAt: timestamp(newest["t"]), source: "Claude.app cache")
    }
}

struct ClaudeStatuslineProvider: UsageProvider {
    let id: String
    let name: String

    func load() async throws -> ProviderReading { try Self.read() }

    static func read() throws -> ProviderReading {
        let url = Paths.statuslineCache
        guard let data = try? Data(contentsOf: url), let root = jsonObject(data) else {
            throw MeterError.noData("Claude Code has not sent a status line yet.")
        }
        let limits = root["rate_limits"] as? [String: Any] ?? [:]
        let specs: [(key: String, short: String, label: String, period: TimeInterval)] = [
            ("five_hour", "5h", "Session", 5 * 3600),
            ("seven_day", "wk", "Week", 7 * 86_400),
            ("seven_day_opus", "opus", "Week · Opus", 7 * 86_400),
            ("seven_day_sonnet", "sonnet", "Week · Sonnet", 7 * 86_400),
        ]

        var windows: [UsageWindow] = []
        for spec in specs {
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

    func load() async throws -> ProviderReading {
        let command = self.command
        let data = try await Task.detached(priority: .utility) {
            try runShell(command)
        }.value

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
