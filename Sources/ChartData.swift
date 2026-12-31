import Foundation

/// One point as the chart draws it, taken from a sample: whether every sample
/// is a point, or each day is one.
enum ChartResolution: String, CaseIterable, Sendable {
    case perSample
    case perDay
}

/// Whether a point is the usage level reported, or how much was added since
/// the point before it.
enum ChartAccumulation: String, CaseIterable, Sendable {
    case cumulative
    case increments
}

enum ChartUnit: Hashable, Sendable {
    case percent
    case money(String?)

    /// A value as a person reads it, like `38%` or `$12.34`. Trailing zeros are
    /// left off, so an axis reads `20%` and `$5`.
    func text(_ value: Double) -> String {
        text(value, places: 2)
    }

    private func text(_ value: Double, places: Int) -> String {
        switch self {
        case .percent:
            return shortText(value, places: places) + "%"
        case .money(let currency):
            let code = ((currency ?? "").isEmpty ? "USD" : currency!).uppercased()
            let amount = shortText(value, places: places)
            return code == "USD" ? "$\(amount)" : "\(amount) \(code)"
        }
    }
}

struct ChartPoint: Equatable, Sendable {
    let at: Date
    let value: Double
}

/// One window of one provider across the time it has samples for.
struct ChartSeries: Identifiable, Sendable {
    let provider: String
    let providerName: String
    let window: String
    let windowName: String
    let short: String
    let samples: [UsageSample]
    /// True when the window has no cap, so its value is money spent instead of
    /// a share of an allowance.
    let money: Bool
    let currency: String?

    var id: String { "\(provider)\u{1F}\(window)" }
    var name: String { "\(providerName) · \(windowName)" }
    var unit: ChartUnit { money ? .money(currency) : .percent }

    func value(of sample: UsageSample) -> Double {
        money ? (sample.spent ?? 0) : sample.used * 100
    }

    func points(
        from: Date,
        to: Date,
        resolution: ChartResolution,
        accumulation: ChartAccumulation,
        calendar: Calendar = .current
    ) -> [ChartPoint] {
        let inRange = samples.filter { $0.at >= from && $0.at <= to }
        guard !inRange.isEmpty else { return [] }

        switch (resolution, accumulation) {
        case (.perSample, .cumulative):
            return inRange.map { ChartPoint(at: $0.at, value: value(of: $0)) }
        case (.perSample, .increments):
            return increments(from: from, to: to).map { ChartPoint(at: $0.at, value: $0.value) }
        case (.perDay, .cumulative):
            // The last reading of each day is where that day ended.
            var points: [ChartPoint] = []
            var day: Date?
            for sample in inRange {
                let start = calendar.startOfDay(for: sample.at)
                let point = ChartPoint(at: sample.at, value: value(of: sample))
                if start == day, !points.isEmpty {
                    points[points.count - 1] = point
                } else {
                    points.append(point)
                    day = start
                }
            }
            return points
        case (.perDay, .increments):
            var points: [ChartPoint] = []
            var day: Date?
            for delta in increments(from: from, to: to) {
                let start = calendar.startOfDay(for: delta.at)
                if start == day, !points.isEmpty {
                    let last = points[points.count - 1]
                    points[points.count - 1] = ChartPoint(at: delta.at, value: last.value + delta.value)
                } else {
                    points.append(ChartPoint(at: delta.at, value: delta.value))
                    day = start
                }
            }
            return points
        }
    }

    /// How much each sample added over the one before it. A drop is a reset or
    /// a refill, not negative usage, so it adds nothing.
    private func increments(from: Date, to: Date) -> [(at: Date, value: Double)] {
        var deltas: [(at: Date, value: Double)] = []
        guard samples.count > 1 else { return deltas }
        for index in samples.indices.dropFirst() {
            let sample = samples[index]
            guard sample.at >= from, sample.at <= to else { continue }
            deltas.append((sample.at, max(0, value(of: sample) - value(of: samples[index - 1]))))
        }
        return deltas
    }
}

enum ChartData {
    /// Every window that has samples, with the names the app knows them by.
    static func series(from samples: [UsageSample], states: [ProviderState]) -> [ChartSeries] {
        var providerNames: [String: String] = [:]
        var providerOrder: [String: Int] = [:]
        var windowNames: [String: String] = [:]
        var windowOrder: [String: Int] = [:]
        for (index, state) in states.enumerated() {
            providerNames[state.id] = state.name
            providerOrder[state.id] = index
            for (windowIndex, window) in state.windows.enumerated() {
                let key = "\(state.id)\u{1F}\(window.id)"
                windowNames[key] = window.label
                windowOrder[key] = windowIndex
            }
        }

        var grouped: [String: [UsageSample]] = [:]
        for sample in samples {
            grouped["\(sample.provider)\u{1F}\(sample.window)", default: []].append(sample)
        }

        return grouped.map { key, rows -> ChartSeries in
            let first = rows[0]
            return ChartSeries(
                provider: first.provider,
                providerName: providerNames[first.provider] ?? first.provider,
                window: first.window,
                windowName: windowNames[key] ?? first.short,
                short: first.short,
                samples: rows.sorted { $0.at < $1.at },
                money: first.uncapped,
                currency: first.currency
            )
        }
        .sorted { lhs, rhs in
            let leftProvider = providerOrder[lhs.provider] ?? Int.max
            let rightProvider = providerOrder[rhs.provider] ?? Int.max
            if leftProvider != rightProvider { return leftProvider < rightProvider }
            if lhs.provider != rhs.provider { return lhs.provider < rhs.provider }
            let leftWindow = windowOrder[lhs.id] ?? Int.max
            let rightWindow = windowOrder[rhs.id] ?? Int.max
            if leftWindow != rightWindow { return leftWindow < rightWindow }
            return lhs.name < rhs.name
        }
    }

    /// Thins a long run of samples for drawing, keeping the low and high of
    /// each stretch so a spike between two kept points does not disappear. A
    /// two-week log is tens of thousands of points, most of them sharing a
    /// pixel, and the chart only has to draw the ones that show.
    static func thinned(_ points: [ChartPoint], limit: Int = 1200) -> [ChartPoint] {
        guard points.count > limit, limit >= 4 else { return points }
        let buckets = limit / 4
        let step = Double(points.count) / Double(buckets)
        var result: [ChartPoint] = []
        result.reserveCapacity(buckets * 4)
        for bucket in 0..<buckets {
            let start = Int(Double(bucket) * step)
            let end = min(points.count, max(start + 1, Int(Double(bucket + 1) * step)))
            guard start < end else { continue }
            var low = points[start]
            var high = points[start]
            for index in start..<end {
                let point = points[index]
                if point.value < low.value { low = point }
                if point.value > high.value { high = point }
            }
            var chosen = [points[start], low, high, points[end - 1]]
            chosen.sort { $0.at < $1.at }
            for point in chosen where result.last?.at != point.at {
                result.append(point)
            }
        }
        if let last = points.last, result.last?.at != last.at { result.append(last) }
        return result
    }
}

/// The Y axis of the chart: from zero up to the highest value, or from the
/// lowest value in view to the highest.
struct ChartAxis: Equatable, Sendable {
    let min: Double
    let max: Double
    let ticks: [Double]

    /// Where `value` sits, 0 at the bottom and 1 at the top.
    func fraction(_ value: Double) -> Double {
        guard max > min else { return 0 }
        return (value - min) / (max - min)
    }

    /// Zero up to a round step that covers `top`.
    static func full(top: Double, targetTicks: Int = 5) -> ChartAxis {
        let top = Swift.max(top, 1e-9)
        let step = niceStep(span: top, targetTicks: targetTicks)
        let maximum = ceil(top / step - 1e-9) * step
        return ChartAxis(min: 0, max: maximum, ticks: ticks(from: 0, through: maximum, step: step))
    }

    /// Only the stretch the values cover, rounded out to whole steps. No air is
    /// added around them, so values close to 100% still end on 100% instead of
    /// a step above it.
    static func focused(low: Double, high: Double, targetTicks: Int = 4) -> ChartAxis {
        var low = low
        var high = high
        if high - low < 1e-9 {
            let pad = Swift.max(abs(low) * 0.05, 0.5)
            low = Swift.max(0, low - pad)
            high += pad
        }
        let step = niceStep(span: high - low, targetTicks: targetTicks)
        let minimum = floor(low / step + 1e-9) * step
        var maximum = ceil(high / step - 1e-9) * step
        if maximum <= minimum { maximum = minimum + step }
        return ChartAxis(min: minimum, max: maximum, ticks: ticks(from: minimum, through: maximum, step: step))
    }

    private static func niceStep(span: Double, targetTicks: Int) -> Double {
        let rough = Swift.max(span, 1e-9) / Double(Swift.max(targetTicks, 1))
        let magnitude = pow(10, floor(log10(rough)))
        let residual = rough / magnitude
        if residual <= 1.5 { return magnitude }
        if residual <= 3 { return 2 * magnitude }
        if residual <= 7 { return 5 * magnitude }
        return 10 * magnitude
    }

    private static func ticks(from low: Double, through high: Double, step: Double) -> [Double] {
        guard step > 0, high >= low else { return [low] }
        var values: [Double] = []
        var tick = low
        while tick <= high + step * 1e-6, values.count < 200 {
            values.append(tick)
            tick += step
        }
        if let last = values.last, last < high - step * 1e-6 {
            values.append(high)
        }
        return values
    }
}

/// Where the time labels go along the bottom of the chart.
struct ChartTimeTicks: Sendable {
    let step: TimeInterval
    let dates: [Date]
    let format: String

    static func ticks(from: Date, to: Date, calendar: Calendar = .current) -> ChartTimeTicks {
        let span = max(to.timeIntervalSince(from), 60)
        let candidates: [(TimeInterval, String, Bool)] = [
            (60, "HH:mm", false),
            (120, "HH:mm", false),
            (300, "HH:mm", false),
            (900, "HH:mm", false),
            (1800, "HH:mm", false),
            (3600, "HH:mm", false),
            (2 * 3600, "HH:mm", false),
            (3 * 3600, "HH:mm", false),
            (6 * 3600, "HH:mm", false),
            (12 * 3600, "HH:mm", false),
            (86_400, "d MMM", true),
            (2 * 86_400, "d MMM", true),
            (3 * 86_400, "d MMM", true),
            (7 * 86_400, "d MMM", true),
        ]
        let choice = candidates.first { span / $0.0 <= 7 } ?? candidates[candidates.count - 1]
        var dates: [Date] = []
        if choice.2 {
            let days = max(1, Int((choice.0 / 86_400).rounded()))
            var day = calendar.startOfDay(for: from)
            while day <= to {
                if day >= from { dates.append(day) }
                day = calendar.date(byAdding: .day, value: days, to: day) ?? day.addingTimeInterval(choice.0)
            }
        } else {
            let step = choice.0
            let fromSeconds = from.timeIntervalSince1970
            let toSeconds = to.timeIntervalSince1970
            let offset = TimeInterval(calendar.timeZone.secondsFromGMT(for: from))
            var local = ceil((fromSeconds + offset) / step) * step - offset
            while local <= toSeconds {
                if local >= fromSeconds { dates.append(Date(timeIntervalSince1970: local)) }
                local += step
            }
        }
        return ChartTimeTicks(step: choice.0, dates: dates, format: choice.1)
    }
}
