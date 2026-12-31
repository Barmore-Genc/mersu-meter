import SwiftUI

struct UsageChartView: View {
    @ObservedObject var store: Store

    @State private var samples: [UsageSample] = []
    @State private var startDate: Date?
    @State private var endDate: Date?
    @State private var resolution: ChartResolution = .perSample
    @State private var accumulation: ChartAccumulation = .cumulative
    @State private var logScale = false
    @State private var hidden: Set<String> = []
    @State private var derived = Derived()

    /// Everything the chart needs from the samples and the controls, kept apart
    /// from the view so moving the mouse over the plot does not rebuild it.
    private struct Derived {
        var catalog: [ChartSeries] = []
        var points: [String: [ChartPoint]] = [:]
        var drawPoints: [String: [ChartPoint]] = [:]
        var colors: [String: Color] = [:]
        var from = Date()
        var to = Date().addingTimeInterval(3600)
    }

    private struct ChartGroup: Identifiable {
        let id: String
        let name: String
        var items: [ChartItem]
    }

    var body: some View {
        VStack(spacing: 0) {
            controls
            Divider()
            HStack(spacing: 0) {
                seriesSidebar
                    .frame(width: 230)
                Divider()
                chartPanel
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(minWidth: 760, minHeight: 460)
        .onAppear { reload() }
        .onChange(of: store.lastRefresh) { _, _ in reload() }
        .onChange(of: resolution) { _, _ in rebuild() }
        .onChange(of: accumulation) { _, _ in rebuild() }
        .onChange(of: startDate) { _, _ in rebuild() }
        .onChange(of: endDate) { _, _ in rebuild() }
    }

    // MARK: - Controls

    private var controls: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text("From")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                DatePicker("From", selection: startBinding, in: availableRange, displayedComponents: .date)
                    .labelsHidden()
                Text("To")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                DatePicker("To", selection: endBinding, in: availableRange, displayedComponents: .date)
                    .labelsHidden()
                Spacer()
                Button {
                    reload()
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.borderless)
                .help("Read the history again")
            }

            HStack(spacing: 10) {
                Picker("Points", selection: $resolution) {
                    Text("Per sample").tag(ChartResolution.perSample)
                    Text("Per day").tag(ChartResolution.perDay)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 180)
                .help("Per sample plots every reading. Per day plots one point a day: the last reading of the day, or what the day used.")

                Picker("Values", selection: $accumulation) {
                    Text("Cumulative").tag(ChartAccumulation.cumulative)
                    Text("Added").tag(ChartAccumulation.increments)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 180)
                .help("Cumulative shows the level each reading reported. Added draws a column for how much was used since the reading before it, or during each day.")

                Picker("Y axis", selection: $logScale) {
                    Text("Linear").tag(false)
                    Text("Log").tag(true)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 130)
                .help("Log spreads out small values, which is easier to read when usage starts near zero.")

                Spacer()
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private var startBinding: Binding<Date> {
        Binding(
            get: { startDate ?? defaultStart },
            set: { startDate = $0 }
        )
    }

    private var endBinding: Binding<Date> {
        Binding(
            get: { endDate ?? Date() },
            set: { endDate = $0 }
        )
    }

    private var defaultStart: Date {
        let now = Date()
        let weekAgo = now.addingTimeInterval(-History.week)
        guard let earliest = samples.first?.at else { return weekAgo }
        return max(earliest, weekAgo)
    }

    private var availableRange: ClosedRange<Date> {
        let now = Date()
        let earliest = samples.first?.at ?? now.addingTimeInterval(-History.week)
        let lower = min(earliest, defaultStart)
        return lower...max(now, lower.addingTimeInterval(3600))
    }

    // MARK: - Series list

    private var groups: [ChartGroup] {
        var groups: [ChartGroup] = []
        for series in derived.catalog where !(derived.points[series.id] ?? []).isEmpty {
            let item = ChartItem(
                id: series.id,
                name: series.name,
                windowName: series.windowName,
                unit: series.unit,
                color: derived.colors[series.id] ?? ChartPalette.color(at: 0),
                points: derived.points[series.id] ?? [],
                drawPoints: derived.drawPoints[series.id] ?? []
            )
            if groups.last?.id == series.provider {
                groups[groups.count - 1].items.append(item)
            } else {
                groups.append(ChartGroup(id: series.provider, name: series.providerName, items: [item]))
            }
        }
        return groups
    }

    private var visibleItems: [ChartItem] {
        groups.flatMap(\.items).filter { !hidden.contains($0.id) }
    }

    private var seriesSidebar: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                if groups.isEmpty {
                    Text("No samples in this range.")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                ForEach(groups) { group in
                    VStack(alignment: .leading, spacing: 3) {
                        Toggle(isOn: providerBinding(group)) {
                            Text(group.name)
                                .font(.system(size: 11, weight: .semibold))
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        .toggleStyle(.checkbox)

                        ForEach(group.items) { item in
                            Toggle(isOn: itemBinding(item.id)) {
                                HStack(spacing: 5) {
                                    Circle()
                                        .fill(item.color)
                                        .frame(width: 7, height: 7)
                                    Text(item.windowName)
                                        .font(.system(size: 11))
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                }
                            }
                            .toggleStyle(.checkbox)
                            .padding(.leading, 14)
                        }
                    }
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func providerBinding(_ group: ChartGroup) -> Binding<Bool> {
        Binding(
            get: { group.items.contains { !hidden.contains($0.id) } },
            set: { show in
                for item in group.items {
                    if show {
                        hidden.remove(item.id)
                    } else {
                        hidden.insert(item.id)
                    }
                }
            }
        )
    }

    private func itemBinding(_ id: String) -> Binding<Bool> {
        Binding(
            get: { !hidden.contains(id) },
            set: { show in
                if show {
                    hidden.remove(id)
                } else {
                    hidden.insert(id)
                }
            }
        )
    }

    // MARK: - Plot

    private var axis: ChartAxis {
        let values = visibleItems.flatMap { $0.points.map(\.value) }
        if logScale {
            let positives = values.filter { $0 > 0 }
            guard let low = positives.min(), let high = positives.max() else {
                return .linear(top: 1)
            }
            return .logarithmic(low: low, high: high)
        }
        return .linear(top: max(values.max() ?? 0, 1))
    }

    /// One unit when every visible series is measured the same way, which lets
    /// the axis labels carry it. Nil when percent and money are mixed.
    private var axisUnit: ChartUnit? {
        let units = Set(visibleItems.map(\.unit))
        return units.count == 1 ? units.first : nil
    }

    private var chartPanel: some View {
        Group {
            if visibleItems.isEmpty {
                emptyState
            } else {
                ChartPlot(
                    items: visibleItems,
                    from: derived.from,
                    to: derived.to,
                    axis: axis,
                    axisUnit: axisUnit,
                    bars: accumulation == .increments
                )
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var emptyState: some View {
        let nothing = groups.isEmpty
        return VStack(spacing: 6) {
            Text(nothing ? "No samples in this range" : "Every series is hidden")
                .font(.system(size: 13, weight: .medium))
            Text(nothing
                ? "Meter records a sample each time it reads, every minute while the numbers move. History is kept for two weeks."
                : "Tick a provider or a window on the left to show it.")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 320)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Data

    private func reload() {
        samples = History.samples(since: .distantPast)
        rebuild()
    }

    private func rebuild() {
        let now = Date()
        let catalog = ChartData.series(from: samples, states: store.states)
        let range = effectiveRange(now: now)
        var colors: [String: Color] = [:]
        var points: [String: [ChartPoint]] = [:]
        var drawPoints: [String: [ChartPoint]] = [:]
        for (index, series) in catalog.enumerated() {
            colors[series.id] = ChartPalette.color(at: index)
            let plotted = series.points(
                from: range.from,
                to: range.to,
                resolution: resolution,
                accumulation: accumulation
            )
            guard !plotted.isEmpty else { continue }
            points[series.id] = plotted
            drawPoints[series.id] = ChartData.thinned(plotted)
        }
        derived = Derived(
            catalog: catalog,
            points: points,
            drawPoints: drawPoints,
            colors: colors,
            from: range.from,
            to: range.to
        )
    }

    private func effectiveRange(now: Date) -> (from: Date, to: Date) {
        let calendar = Calendar.current
        var from = calendar.startOfDay(for: startDate ?? defaultStart)
        var to = calendar.startOfDay(for: endDate ?? now).addingTimeInterval(86_400)
        if to < from { swap(&from, &to) }
        to = min(to, now)
        if to.timeIntervalSince(from) < 60 {
            from = to.addingTimeInterval(-3600)
        }
        if from >= to { from = to.addingTimeInterval(-3600) }
        return (from, to)
    }
}

struct ChartItem: Identifiable {
    let id: String
    let name: String
    let windowName: String
    let unit: ChartUnit
    let color: Color
    let points: [ChartPoint]
    let drawPoints: [ChartPoint]
}

enum ChartPalette {
    private static let colors: [Color] = [
        Color(red: 0.16, green: 0.50, blue: 0.97),
        Color(red: 0.90, green: 0.36, blue: 0.20),
        Color(red: 0.13, green: 0.68, blue: 0.38),
        Color(red: 0.60, green: 0.32, blue: 0.89),
        Color(red: 0.92, green: 0.62, blue: 0.10),
        Color(red: 0.06, green: 0.66, blue: 0.72),
        Color(red: 0.86, green: 0.28, blue: 0.60),
        Color(red: 0.40, green: 0.50, blue: 0.18),
        Color(red: 0.35, green: 0.42, blue: 0.85),
        Color(red: 0.76, green: 0.44, blue: 0.30),
    ]

    static func color(at index: Int) -> Color {
        colors[index % colors.count]
    }
}

/// The plot itself. Everything is drawn into one Canvas, so the grid, the lines
/// and the tooltip share the same geometry and the tooltip follows the mouse
/// without any layout work.
private struct ChartPlot: View {
    let items: [ChartItem]
    let from: Date
    let to: Date
    let axis: ChartAxis
    let axisUnit: ChartUnit?
    /// Columns for usage added since the point before, lines for the level.
    let bars: Bool

    @State private var hover: CGPoint?

    private static let leftInset: CGFloat = 54
    private static let rightInset: CGFloat = 14
    private static let topInset: CGFloat = 12
    private static let bottomInset: CGFloat = 28

    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "HH:mm"
        return formatter
    }()

    private static let dayFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "d MMM"
        return formatter
    }()

    private static let hoverFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "EEE d MMM HH:mm"
        return formatter
    }()

    var body: some View {
        Canvas { context, size in
            draw(&context, size: size)
        }
        .contentShape(Rectangle())
        .onContinuousHover { phase in
            switch phase {
            case .active(let point):
                hover = point
            case .ended:
                hover = nil
            }
        }
    }

    private func draw(_ context: inout GraphicsContext, size: CGSize) {
        let plot = CGRect(
            x: Self.leftInset,
            y: Self.topInset,
            width: max(10, size.width - Self.leftInset - Self.rightInset),
            height: max(10, size.height - Self.topInset - Self.bottomInset)
        )
        let span = max(to.timeIntervalSince(from), 1)
        let ticks = ChartTimeTicks.ticks(from: from, to: to)

        for tick in axis.ticks {
            guard let y = yPosition(tick, in: plot) else { continue }
            guard y >= plot.minY - 0.5, y <= plot.maxY + 0.5 else { continue }
            if tick != axis.min {
                context.stroke(
                    line(from: CGPoint(x: plot.minX, y: y), to: CGPoint(x: plot.maxX, y: y)),
                    with: .color(Color.primary.opacity(0.08)),
                    lineWidth: 1
                )
            }
            context.draw(
                Text(yLabel(tick)).font(.system(size: 10)).foregroundStyle(.secondary),
                at: CGPoint(x: plot.minX - 6, y: y),
                anchor: .trailing
            )
        }

        let xFormatter = ticks.format == "HH:mm" ? Self.timeFormatter : Self.dayFormatter
        for date in ticks.dates {
            let x = xPosition(date, in: plot, span: span)
            guard x >= plot.minX - 0.5, x <= plot.maxX + 0.5 else { continue }
            context.stroke(
                line(from: CGPoint(x: x, y: plot.minY), to: CGPoint(x: x, y: plot.maxY)),
                with: .color(Color.primary.opacity(0.06)),
                lineWidth: 1
            )
            // The first and last labels sit against the edge of the plot, so
            // they turn inward rather than run off it.
            let edge: CGFloat = 26
            let anchor: UnitPoint
            let labelX: CGFloat
            if x > plot.maxX - edge {
                anchor = .topTrailing
                labelX = min(x, plot.maxX)
            } else if x < plot.minX + edge {
                anchor = .topLeading
                labelX = max(x, plot.minX)
            } else {
                anchor = .top
                labelX = x
            }
            context.draw(
                Text(xFormatter.string(from: date)).font(.system(size: 10)).foregroundStyle(.secondary),
                at: CGPoint(x: labelX, y: plot.maxY + 6),
                anchor: anchor
            )
        }

        var frame = Path()
        frame.move(to: CGPoint(x: plot.minX, y: plot.minY))
        frame.addLine(to: CGPoint(x: plot.minX, y: plot.maxY))
        frame.addLine(to: CGPoint(x: plot.maxX, y: plot.maxY))
        context.stroke(frame, with: .color(Color.primary.opacity(0.22)), lineWidth: 1)

        for (index, item) in items.enumerated() {
            let points = item.drawPoints
            guard !points.isEmpty else { continue }
            if bars {
                drawBars(item, points: points, plot: plot, span: span, index: index, count: items.count, context: &context)
                continue
            }
            var path = Path()
            var started = false
            for point in points {
                guard let position = pointPosition(point, plot: plot, span: span) else { continue }
                if started {
                    path.addLine(to: position)
                } else {
                    path.move(to: position)
                    started = true
                }
            }
            context.stroke(
                path,
                with: .color(item.color),
                style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round)
            )
            if points.count <= 120 {
                for point in points {
                    guard let position = pointPosition(point, plot: plot, span: span) else { continue }
                    let dot = CGRect(x: position.x - 2.5, y: position.y - 2.5, width: 5, height: 5)
                    context.fill(Path(ellipseIn: dot), with: .color(item.color))
                }
            }
        }

        if let hover, plot.insetBy(dx: -4, dy: -4).contains(hover) {
            drawHover(&context, plot: plot, span: span, hover: hover)
        }
    }

    private func drawHover(_ context: inout GraphicsContext, plot: CGRect, span: TimeInterval, hover: CGPoint) {
        let fraction = Double((hover.x - plot.minX) / plot.width)
        let date = from.addingTimeInterval(min(max(fraction, 0), 1) * span)

        var rows: [(item: ChartItem, point: ChartPoint)] = []
        for item in items {
            if let point = nearest(in: item.points, to: date) { rows.append((item, point)) }
        }
        guard !rows.isEmpty else { return }
        rows.sort { $0.point.value > $1.point.value }

        context.stroke(
            line(from: CGPoint(x: hover.x, y: plot.minY), to: CGPoint(x: hover.x, y: plot.maxY)),
            with: .color(Color.primary.opacity(0.28)),
            style: StrokeStyle(lineWidth: 1, dash: [3, 3])
        )

        for row in rows {
            guard let position = pointPosition(row.point, plot: plot, span: span) else { continue }
            var center = position.x
            if bars, let itemIndex = items.firstIndex(where: { $0.id == row.item.id }) {
                center += barGeometry(
                    points: row.item.drawPoints,
                    plot: plot,
                    span: span,
                    index: itemIndex,
                    count: items.count
                ).offset
            }
            let dot = CGRect(x: center - 3.5, y: position.y - 3.5, width: 7, height: 7)
            context.fill(Path(ellipseIn: dot), with: .color(row.item.color))
        }

        let width: CGFloat = 210
        let rowHeight: CGFloat = 15
        let height = 30 + CGFloat(rows.count) * rowHeight
        var x = hover.x + 14
        if x + width > plot.maxX - 2 { x = hover.x - 14 - width }
        x = max(plot.minX + 2, min(x, plot.maxX - width - 2))
        var y = hover.y - height / 2
        y = max(plot.minY + 2, min(y, plot.maxY - height - 2))
        let box = CGRect(x: x, y: y, width: width, height: height)
        let background = Path(roundedRect: box, cornerRadius: 6)
        context.fill(background, with: .color(Color(nsColor: .windowBackgroundColor)))
        context.stroke(background, with: .color(Color.primary.opacity(0.18)), lineWidth: 1)

        context.draw(
            Text(Self.hoverFormatter.string(from: date))
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(.secondary),
            at: CGPoint(x: box.minX + 8, y: box.minY + 8),
            anchor: .topLeading
        )

        for (index, row) in rows.enumerated() {
            let rowY = box.minY + 24 + CGFloat(index) * rowHeight
            let swatch = CGRect(x: box.minX + 8, y: rowY + rowHeight / 2 - 3, width: 6, height: 6)
            context.fill(Path(ellipseIn: swatch), with: .color(row.item.color))
            let name = row.item.name.count > 22 ? String(row.item.name.prefix(21)) + "…" : row.item.name
            context.draw(
                Text(name).font(.system(size: 10)).foregroundStyle(.primary),
                at: CGPoint(x: box.minX + 19, y: rowY + rowHeight / 2),
                anchor: .leading
            )
            context.draw(
                Text(row.item.unit.text(row.point.value))
                    .font(.system(size: 10).monospacedDigit())
                    .foregroundStyle(.primary),
                at: CGPoint(x: box.maxX - 8, y: rowY + rowHeight / 2),
                anchor: .trailing
            )
        }
    }

    /// One column per point, rising from the bottom of the plot. Columns are
    /// as wide as the closest pair of points allows and no wider than a comfortable
    /// block, so a day's column reads as a bar while a minute's readings sit next
    /// to each other as one filled band.
    private func drawBars(
        _ item: ChartItem,
        points: [ChartPoint],
        plot: CGRect,
        span: TimeInterval,
        index: Int,
        count: Int,
        context: inout GraphicsContext
    ) {
        let geometry = barGeometry(points: points, plot: plot, span: span, index: index, count: count)

        var path = Path()
        for point in points {
            guard let top = yPosition(point.value, in: plot) else { continue }
            let height = plot.maxY - top
            guard height > 0.5 else { continue }
            let center = xPosition(point.at, in: plot, span: span) + geometry.offset
            path.addRect(CGRect(x: center - geometry.width / 2, y: top, width: geometry.width, height: height))
        }

        var clipped = context
        clipped.clip(to: Path { $0.addRect(plot) })
        clipped.fill(path, with: .color(item.color))
    }

    /// How wide a column is and how far its series sits from the time it stands
    /// for. Series share the space a gap leaves between readings, side by side,
    /// so columns that fall at the same moment do not hide each other.
    private func barGeometry(
        points: [ChartPoint],
        plot: CGRect,
        span: TimeInterval,
        index: Int,
        count: Int
    ) -> (width: CGFloat, offset: CGFloat) {
        var gap = CGFloat.greatestFiniteMagnitude
        if points.count > 1 {
            var previous = xPosition(points[0].at, in: plot, span: span)
            for point in points.dropFirst() {
                let x = xPosition(point.at, in: plot, span: span)
                let distance = x - previous
                if distance > 0.5, distance < gap { gap = distance }
                previous = x
            }
        }
        let series = CGFloat(max(count, 1))
        let slot: CGFloat = gap.isFinite ? min(max(gap * 0.8, 1.5), 44) : min(8 * series, 44)
        let width = max(1, slot / series)
        let offset = (CGFloat(index) - (series - 1) / 2) * width
        return (width, offset)
    }

    private func line(from start: CGPoint, to end: CGPoint) -> Path {
        var path = Path()
        path.move(to: start)
        path.addLine(to: end)
        return path
    }

    private func yPosition(_ value: Double, in plot: CGRect) -> CGFloat? {
        guard let fraction = axis.fraction(value) else { return nil }
        let clamped = min(max(fraction, 0), 1)
        return plot.maxY - CGFloat(clamped) * plot.height
    }

    private func xPosition(_ date: Date, in plot: CGRect, span: TimeInterval) -> CGFloat {
        let fraction = date.timeIntervalSince(from) / span
        return plot.minX + CGFloat(min(max(fraction, 0), 1)) * plot.width
    }

    private func pointPosition(_ point: ChartPoint, plot: CGRect, span: TimeInterval) -> CGPoint? {
        guard let y = yPosition(point.value, in: plot) else { return nil }
        return CGPoint(x: xPosition(point.at, in: plot, span: span), y: y)
    }

    private func yLabel(_ value: Double) -> String {
        if let axisUnit { return axisUnit.text(value) }
        return shortText(value, places: 2)
    }

    private func nearest(in points: [ChartPoint], to date: Date) -> ChartPoint? {
        guard !points.isEmpty else { return nil }
        var low = 0
        var high = points.count - 1
        while low < high {
            let mid = (low + high) / 2
            if points[mid].at < date {
                low = mid + 1
            } else {
                high = mid
            }
        }
        var best = points[low]
        if low > 0, abs(points[low - 1].at.timeIntervalSince(date)) < abs(best.at.timeIntervalSince(date)) {
            best = points[low - 1]
        }
        return best
    }
}
