import SwiftUI

struct SyntheticETAView: View {
    @ObservedObject var store: Store
    /// Nil until the slider is moved, so the default keeps following the reading.
    @State private var chosenTarget: Int?

    private var state: ProviderState? {
        store.states.first { $0.kind == "synthetic" }
    }

    private var window: UsageWindow? {
        state?.windows.first
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let window {
                content(window)
            } else if let error = state?.error {
                Text(error)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text("Waiting for Synthetic usage…")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }
        }
        .padding(20)
        .frame(width: 360, height: 200, alignment: .topLeading)
    }

    private func content(_ window: UsageWindow) -> some View {
        let target = chosenTarget ?? SyntheticQuota.defaultTarget(used: window.used)

        return VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline) {
                Text("Current usage")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                Spacer()
                Text(percentText(window.used))
                    .font(.system(size: 18, weight: .semibold))
                    .monospacedDigit()
            }

            UsageBar(
                used: window.used,
                needsAttention: window.needsAttention,
                warning: Color(nsColor: store.warningColor),
                height: 8
            )

            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("Target")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text("\(target)%")
                        .font(.system(size: 11, weight: .medium))
                        .monospacedDigit()
                }

                Slider(
                    value: Binding(
                        get: { Double(target) },
                        set: { chosenTarget = Int($0.rounded()) }
                    ),
                    in: 0...100,
                    step: 1
                )
                .labelsHidden()
            }

            TimelineView(.periodic(from: .now, by: 60)) { context in
                VStack(alignment: .leading, spacing: 4) {
                    Text(estimateText(for: window, target: target, now: context.date))
                        .font(.system(size: 20, weight: .semibold))
                        .monospacedDigit()
                    Text("Assuming no further usage.")
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)
                }
            }
        }
    }

    private func estimateText(for window: UsageWindow, target: Int, now: Date) -> String {
        if Double(target) >= window.used * 100 {
            return "Already below \(target)%"
        }
        if let eta = window.secondsToReach(targetPercent: target, now: now) {
            return "\(durationText(eta)) to \(target)%"
        }
        return "No estimate available"
    }
}
