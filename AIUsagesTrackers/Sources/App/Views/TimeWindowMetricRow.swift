import SwiftUI
import AIUsagesTrackersLib

/// Displays a time-window metric: name, gauge bar with theoretical marker,
/// percentage, remaining time, and next reset date.
struct TimeWindowMetricRow: View {
    let name: String
    let resetAt: ISODate?
    let windowDuration: DurationMinutes
    let usagePercent: UsagePercent
    /// Sibling metrics of the same account, used to detect that another
    /// window is capped (in which case this one won't open on next request).
    var siblingMetrics: [UsageMetric] = []

    // Matches GaugeBar's height so rows stay aligned.
    private static let supersededGaugeHeight: CGFloat = 6
    private static let supersededStrokeWidth: CGFloat = 1
    private static let supersededDash: [CGFloat] = [3, 2]

    var body: some View {
        // TimelineView re-renders every minute so remaining time and theoretical
        // consumption stay accurate even when no network refresh occurs.
        TimelineView(.periodic(from: .now, by: 60)) { context in
            content(now: context.date)
        }
    }

    @ViewBuilder
    private func content(now: Date) -> some View {
        // Single source of truth shared with MenuBarSegmentResolver — see
        // TimeWindowVisualState. Do NOT recompute isUnknown / tier locally.
        let state = TimeWindowVisualState(
            resetAt: resetAt,
            windowDuration: windowDuration,
            usagePercent: usagePercent,
            now: now
        )
        let saturatedWindow = state.isUnknown
            ? saturatedTimeWindowName(in: siblingMetrics, now: now)
            : nil

        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(name)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                Spacer()
                if saturatedWindow != nil {
                    // Not missing data: the window is known to be inactive.
                    Text("n/a")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.tertiary)
                } else {
                    Text(state.isUnknown ? "???" : "\(usagePercent.rawValue)%")
                        .font(.system(size: 11, weight: .semibold).monospacedDigit())
                }
            }

            if saturatedWindow != nil {
                // An empty gauge would read as "0% used"; a dashed outline
                // reads as "this meter is switched off".
                Capsule()
                    .strokeBorder(style: StrokeStyle(lineWidth: Self.supersededStrokeWidth, dash: Self.supersededDash))
                    .foregroundStyle(.tertiary)
                    .frame(height: Self.supersededGaugeHeight)
            } else {
                GaugeBar(
                    actual: state.actualFraction,
                    theoretical: state.elapsedFraction,
                    tier: state.tier
                )
            }

            if let saturatedWindow {
                Text("\(saturatedWindow) limit reached — requests are billed as extra usage, no window applies until it resets.")
                    .font(.system(size: 10))
                    .italic()
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else if state.isUnknown {
                // No window opened yet: percent and reset time have no
                // denominator to anchor them, so we explain the state in
                // plain text rather than echoing "???" on every field.
                Text("Window opens with your next request — usage and reset time will appear then.")
                    .font(.system(size: 10))
                    .italic()
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                HStack {
                    Text(formatRemainingTime(resetAt: resetAt!, now: now))
                        .font(.system(size: 10).monospacedDigit())
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text("resets \(formatResetDate(resetAt!, now: now))")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                }
            }
        }
    }
}
