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
    /// Length of the window, needed to tell how far through it we are.
    var period: TimeInterval? = nil
    /// Amounts worth showing instead of a percentage, like "$25.50 of $100.00".
    var detail: String?

    /// Whether the current average rate runs the allowance out before it resets.
    func pace(now: Date = Date()) -> Pace {
        // A window that refills at its next mark is not racing a reset, so the
        // average rate says nothing about running out.
        guard regenAmount == nil else { return .unknown }
        guard let resetsAt, let period, period > 0, used > 0 else { return .unknown }
        let start = resetsAt.addingTimeInterval(-period)
        let elapsed = now.timeIntervalSince(start)
        let resetIn = resetsAt.timeIntervalSince(now)

        // Too little of the window has passed for an average rate to mean anything.
        guard elapsed >= 30 * 60, elapsed < period, resetIn > 0 else { return .unknown }

        let rate = used / elapsed
        let secondsLeft = max(0, 1 - used) / rate
        return secondsLeft >= resetIn ? .lasting : .runningOut(secondsLeft)
    }
}

enum Pace: Equatable, Sendable {
    case unknown
    case lasting
    case runningOut(TimeInterval)
}

extension UsageWindow {
    /// Red is for two cases only: the allowance is nearly gone, or the current
    /// average rate runs it out before it resets.
    var needsAttention: Bool {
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
            let summary = reading.windows
                .map { "\($0.short) \(Int(($0.used * 100).rounded()))%" }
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
