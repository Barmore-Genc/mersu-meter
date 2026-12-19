import SwiftUI

struct PanelView: View {
    @ObservedObject var store: Store
    var openSettings: () -> Void

    private var warning: Color { Color(nsColor: store.warningColor) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if store.states.isEmpty {
                Text("No providers configured.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }

            ForEach(store.states) { state in
                ProviderBlock(state: state, warning: warning)
            }

            if let banner = store.banner {
                Text(banner)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Divider()

            HStack(spacing: 10) {
                Text(store.lastRefresh.map { "Updated \(ageText($0))" } ?? "Updating…")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)

                Spacer()

                Button {
                    store.refresh(.refreshButton)
                } label: {
                    RefreshGlyph(spinning: store.refreshing)
                }
                .buttonStyle(.borderless)
                .help("Refresh")

                Button(action: openSettings) {
                    Image(systemName: "gearshape")
                }
                .buttonStyle(.borderless)
                .help("Settings")
            }
        }
        .padding(16)
        .frame(width: 320)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.primary.opacity(0.08)))
    }
}

/// Turns the arrow by the clock rather than by an animation, so it spins as long
/// as a refresh runs and stops the moment it ends.
private struct RefreshGlyph: View {
    let spinning: Bool
    @State private var startedAt = Date()

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30, paused: !spinning)) { context in
            Image(systemName: "arrow.clockwise")
                .rotationEffect(.degrees(angle(at: context.date)))
        }
        .onChange(of: spinning) { _, isSpinning in
            if isSpinning { startedAt = Date() }
        }
    }

    private func angle(at date: Date) -> Double {
        guard spinning else { return 0 }
        let turns = date.timeIntervalSince(startedAt) / 0.8
        return turns.truncatingRemainder(dividingBy: 1) * 360
    }
}

private struct ProviderBlock: View {
    let state: ProviderState
    let warning: Color

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(alignment: .firstTextBaseline) {
                Text(state.name)
                    .font(.system(size: 13, weight: .semibold))
                Spacer()
                if let captured = state.capturedAt {
                    Text(state.source.map { "\($0), \(ageText(captured))" } ?? ageText(captured))
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)
                }
            }

            if let error = state.error {
                Text(error)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            ForEach(state.windows) { window in
                WindowRow(window: window, warning: warning)
            }
        }
    }
}

private struct WindowRow: View {
    let window: UsageWindow
    let warning: Color

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline) {
                Text(window.label)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                Spacer()
                if !window.isUncapped {
                    Text(percentText(window.used))
                        .font(.system(size: 11, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(window.needsAttention ? warning : .primary)
                }
            }

            if !window.isUncapped {
                UsageBar(used: window.used, needsAttention: window.needsAttention, warning: warning)
            }

            if let caption {
                Text(caption)
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
            }
        }
    }

    private var caption: String? {
        var parts: [String] = []
        if let detail = window.detail { parts.append(detail) }
        if let regen = window.regenAmount, let date = window.resetsAt {
            let amount = percentText(regen)
            if date.timeIntervalSinceNow <= 0 {
                parts.append("Regens \(amount) now")
            } else {
                parts.append("Regens \(amount) in \(timeUntilText(date))")
            }
        } else if let date = window.resetsAt {
            parts.append(resetText(date))
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

private struct UsageBar: View {
    let used: Double
    let needsAttention: Bool
    let warning: Color

    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.primary.opacity(0.12))
                Capsule()
                    .fill(needsAttention ? warning : Color.accentColor)
                    .frame(width: max(2, geometry.size.width * min(max(used, 0), 1)))
            }
        }
        .frame(height: 5)
    }
}
