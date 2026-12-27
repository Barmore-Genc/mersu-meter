import Foundation

/// How fast one window is being spent, in the terms an automation needs to
/// pace itself: what it is spending now, what the app's own average says, what
/// it may spend to still last until the window resets, and when the allowance
/// would run out at the recent rate.
struct WindowRate: Sendable {
    /// Percent of the window's allowance per hour, measured over the lookback
    /// from the samples the meter recorded.
    var recentPercentPerHour: Double?
    /// Money per hour over the same span, when the window is measured in money.
    var recentAmountPerHour: Double?
    /// What the recent rate was measured over, and from how many samples.
    var recentSeconds: TimeInterval?
    var recentSamples: Int?
    /// The rate since the window opened, which is what the app's pace warning uses.
    var averagePercentPerHour: Double?
    /// The fastest rate that still leaves the window unexhausted at its reset.
    var safePercentPerHour: Double?
    var runsOutInSeconds: TimeInterval?
    var runsOutAt: Date?
    /// Whether the recent rate alone gets the window to its reset.
    var lastsUntilReset: Bool?
}

extension WindowRate {
    init(window: UsageWindow, provider: String, samples: [UsageSample], now: Date, lookback: TimeInterval) {
        let series = samples.filter { $0.provider == provider && $0.window == window.id && $0.at <= now }
        let percent = window.isUncapped
            ? nil
            : Rate.trend(series.map { (at: $0.at, value: $0.used) }, endingAt: now, lookback: lookback)
        let amount = window.spent == nil
            ? nil
            : Rate.trend(series.compactMap { sample in
                sample.spent.map { (at: sample.at, value: $0) }
            }, endingAt: now, lookback: lookback)

        if let percent {
            recentPercentPerHour = percent.perHour * 100
            recentSeconds = percent.seconds
            recentSamples = percent.samples
        }
        if let amount {
            recentAmountPerHour = amount.perHour
            if recentPercentPerHour == nil {
                recentSeconds = amount.seconds
                recentSamples = amount.samples
            }
        }

        averagePercentPerHour = window.averagePercentPerHour(now: now)

        let resetIn = window.resetsAt.map { $0.timeIntervalSince(now) }
        if !window.isUncapped, window.regenAmount == nil, let resetIn, resetIn > 0 {
            safePercentPerHour = max(0, 1 - window.used) * 100 / resetIn * 3600
        }

        if let rate = recentPercentPerHour, rate > 0, !window.isUncapped {
            let seconds = max(0, 1 - window.used) * 100 / rate * 3600
            runsOutInSeconds = seconds
            runsOutAt = now.addingTimeInterval(seconds)
        }

        if !window.isUncapped, window.regenAmount == nil, let resetIn, resetIn > 0, recentPercentPerHour != nil {
            lastsUntilReset = runsOutInSeconds.map { $0 >= resetIn } ?? true
        }
    }
}

enum Rate {
    /// A slope through a run of samples: how much the value moves per hour, and
    /// what that was measured over.
    struct Trend: Sendable {
        let perHour: Double
        let seconds: TimeInterval
        let samples: Int
    }

    /// The slope of `points` across the lookback, in the value's own unit per
    /// hour. Usage inside a window only rises, so a drop is a reset or a
    /// regeneration step rather than negative spending, and the measurement
    /// starts over at the last one.
    static func trend(
        _ points: [(at: Date, value: Double)],
        endingAt now: Date,
        lookback: TimeInterval
    ) -> Trend? {
        let cutoff = now.addingTimeInterval(-lookback)
        let recent = points
            .filter { $0.at >= cutoff && $0.at <= now }
            .sorted { $0.at < $1.at }
        guard recent.count >= 2 else { return nil }

        var start = recent.count - 1
        while start > 0, recent[start].value >= recent[start - 1].value {
            start -= 1
        }
        guard start < recent.count - 1 else { return nil }

        let first = recent[start]
        let last = recent[recent.count - 1]
        let span = last.at.timeIntervalSince(first.at)
        guard span > 0 else { return nil }
        return Trend(
            perHour: (last.value - first.value) / span * 3600,
            seconds: span,
            samples: recent.count - start
        )
    }
}
