import Foundation

struct UsageWindow: Identifiable, Sendable, Codable {
    let id: String
    let short: String
    let label: String
    /// Fraction of the allowance consumed, 0...1.
    let used: Double
    let resetsAt: Date?
    /// Share of the allowance that comes back at `resetsAt`, for a provider that
    /// regenerates in steps instead of emptying and starting over.
    var regenAmount: Double? = nil
    /// Time between regeneration steps. Only known for providers whose refill
    /// schedule is fixed.
    var regenInterval: TimeInterval? = nil
    /// Length of the window, needed to tell how far through it we are.
    var period: TimeInterval? = nil
    /// Amounts worth showing instead of a percentage, like "$25.50 of $100.00".
    var detail: String?
    /// Money a window is measured in, when the provider reports amounts.
    var spent: Double? = nil
    var limit: Double? = nil
    var currency: String? = nil
    /// True when spend has no cap to measure a percentage against, like usage
    /// credits without a monthly limit. `detail` carries the spend instead.
    var uncapped: Bool? = nil

    var isUncapped: Bool { uncapped == true }

    /// Money left under the cap, when the provider reports both spend and a cap.
    var remainingAmount: Double? {
        guard let spent, let limit, limit > 0 else { return nil }
        return max(0, limit - spent)
    }

    /// The window's average rate since it opened. Nil when an average says
    /// nothing yet: too early in the window, a window that refills at its next
    /// mark, or no cap to measure against.
    func averagePercentPerHour(now: Date = Date()) -> Double? {
        // A window that refills at its next mark is not racing a reset, so the
        // average rate says nothing about running out.
        guard regenAmount == nil else { return nil }
        guard !isUncapped else { return nil }
        guard let resetsAt, let period, period > 0, used > 0 else { return nil }
        let start = resetsAt.addingTimeInterval(-period)
        let elapsed = now.timeIntervalSince(start)
        let resetIn = resetsAt.timeIntervalSince(now)

        // Too little of the window has passed for an average rate to mean anything.
        guard elapsed >= 30 * 60, elapsed < period, resetIn > 0 else { return nil }
        return used / elapsed * 3600 * 100
    }

    /// Whether the current average rate runs the allowance out before it resets.
    func pace(now: Date = Date()) -> Pace {
        guard let rate = averagePercentPerHour(now: now), let resetsAt else { return .unknown }
        let resetIn = resetsAt.timeIntervalSince(now)
        let secondsLeft = max(0, 1 - used) / (rate / (3600 * 100))
        return secondsLeft >= resetIn ? .lasting : .runningOut(secondsLeft)
    }
}

enum Pace: Equatable, Sendable {
    case unknown
    case lasting
    case runningOut(TimeInterval)
}

enum SyntheticQuota {
    /// Synthetic returns 2 percentage points every 202 minutes, regenerating
    /// the full allowance over a week.
    static let regenInterval: TimeInterval = 202 * 60

    static func defaultTarget(used: Double) -> Int {
        if used > 0.60 { return 50 }
        if used > 0.40 { return 25 }
        return 0
    }
}

extension UsageWindow {
    /// Time until enough regeneration steps have landed to bring usage to
    /// `targetPercent` or below. Nil when the target is already reached or the
    /// regeneration schedule is unknown.
    func secondsToReach(targetPercent: Int, now: Date = Date()) -> TimeInterval? {
        guard let regenAmount, regenAmount > 0,
              let regenInterval, regenInterval > 0,
              let resetsAt else { return nil }
        let needed = used * 100 - Double(targetPercent)
        guard needed > 0.000_001 else { return nil }
        let drop = regenAmount * 100
        let steps = max(1, Int(ceil(needed / drop - 0.000_001)))
        let firstWait = max(0, resetsAt.timeIntervalSince(now))
        return firstWait + TimeInterval(steps - 1) * regenInterval
    }
}

extension UsageWindow {
    /// Red is for two cases only: the allowance is nearly gone, or the current
    /// average rate runs it out before it resets.
    var needsAttention: Bool {
        if isUncapped { return false }
        if used >= 0.9 { return true }
        if case .runningOut = pace() { return true }
        return false
    }
}

struct ProviderReading: Sendable, Codable {
    var windows: [UsageWindow]
    var capturedAt: Date?
    var source: String?
}

struct ProviderState: Identifiable, Sendable {
    let id: String
    let name: String
    /// Which built-in provider this is, for picking its menu bar mark.
    var kind: String = ""
    var windows: [UsageWindow] = []
    var capturedAt: Date?
    var source: String?
    var error: String?
    /// What the menu bar has room for when there are no numbers to show.
    var shortError: String?

    static func load(_ provider: UsageProvider, context: LoadContext) async -> ProviderState {
        let started = Date()
        do {
            let reading = try await provider.load(context)
            History.record(reading, provider: provider.id)
            let summary = reading.windows
                .map { window -> String in
                    if window.isUncapped { return "\(window.short) \(window.detail ?? "on")" }
                    return "\(window.short) \(Int((window.used * 100).rounded()))%"
                }
                .joined(separator: ", ")
            Log.info("\(provider.id): \(summary.isEmpty ? "no windows" : summary) in \(seconds(since: started))")
            return ProviderState(
                id: provider.id,
                name: provider.name,
                kind: provider.kind,
                windows: reading.windows,
                capturedAt: reading.capturedAt,
                source: reading.source
            )
        } catch {
            Log.error("\(provider.id): \(error.localizedDescription)")
            return ProviderState(
                id: provider.id,
                name: provider.name,
                kind: provider.kind,
                error: error.localizedDescription,
                shortError: (error as? MeterError)?.shortMessage
            )
        }
    }
}

enum MeterError: LocalizedError {
    case noData(String)
    /// `short` is what the menu bar has room for, `detail` is what the panel says.
    case offline(short: String, detail: String)

    var errorDescription: String? {
        switch self {
        case .noData(let reason): return reason
        case .offline(_, let detail): return detail
        }
    }

    var shortMessage: String? {
        switch self {
        case .noData: return nil
        case .offline(let short, _): return short
        }
    }
}
