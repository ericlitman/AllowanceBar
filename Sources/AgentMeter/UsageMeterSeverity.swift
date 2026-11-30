import Foundation

enum UsageMeterSeverity: Comparable {
    case normal, warning, critical

    nonisolated static func forWindow(_ window: UsageWindow, now: Date = Date()) -> Self {
        if let resetsAt = window.resetsAt, resetsAt <= now { return .normal }
        let severity = forPercent(window.usedPercent)
        if severity != .critical, let pace = window.pace(now: now) {
            return pace == .ahead && window.usedPercent >= 25 ? .warning : .normal
        }
        return severity
    }

    nonisolated static func forPercent(_ usedPercent: Double) -> Self {
        if usedPercent >= 90 { return .critical }
        return usedPercent >= 75 ? .warning : .normal
    }

    nonisolated var qualifier: String? {
        switch self {
        case .normal: return nil
        case .warning: return L("high usage")
        case .critical: return L("nearly used up")
        }
    }

    nonisolated var symbolName: String? {
        switch self {
        case .normal: return nil
        case .warning: return "exclamationmark.triangle.fill"
        case .critical: return "exclamationmark.octagon.fill"
        }
    }
}

import SwiftUI

extension UsageMeterSeverity {
    /// Meter fill: quiet when healthy, system orange and red otherwise.
    var color: Color {
        switch self {
        case .normal: return .meterNormal
        case .warning: return Color(nsColor: .systemOrange)
        case .critical: return Color(nsColor: .systemRed)
        }
    }

    /// Percent text tint; nil keeps the surrounding text color.
    var textColor: Color? {
        switch self {
        case .normal: return nil
        case .warning: return .warningText
        case .critical: return .criticalText
        }
    }
}

/// Horizontal usage bar. Drawn with SwiftUI shapes rather than a tinted
/// `ProgressView`: AppKit resolves the tint once, so `.primary` stayed black in
/// dark mode and colors went stale after an appearance change.
struct UsageMeterBar: View {
    /// 0...100.
    let percent: Double
    let severity: UsageMeterSeverity
    /// Even-pace position, 0...100 in the same units as `percent`: where the
    /// fill would end with even use across the window. Nil hides the marker.
    var paceMarkerPercent: Double? = nil
    /// The bar's thickness: its height, or its width when vertical.
    var height: CGFloat = 5
    /// Fills from the bottom up, as in the vertical nano panel.
    var vertical = false

    private func fraction(_ value: Double) -> CGFloat {
        CGFloat(min(1, max(0, value / 100)))
    }

    var body: some View {
        GeometryReader { proxy in
            let length = vertical ? proxy.size.height : proxy.size.width
            ZStack(alignment: vertical ? .bottom : .leading) {
                Capsule().fill(Color.meterTrack)
                Capsule()
                    .fill(severity.color)
                    .frame(width: vertical ? nil : length * fraction(percent),
                           height: vertical ? length * fraction(percent) : nil)
                if let paceMarkerPercent {
                    // Longer than the bar is thick, with a background-colored
                    // edge, so it stays visible on top of a fill of the same color.
                    let offset = length * fraction(paceMarkerPercent)
                    let along = min(max(offset, 2), max(2, length - 2))
                    Capsule()
                        .fill(.primary)
                        .frame(width: vertical ? height + 6 : 2, height: vertical ? 2 : height + 6)
                        .padding(vertical ? .vertical : .horizontal, 1)
                        .background(Capsule().fill(Color(nsColor: .windowBackgroundColor)))
                        .position(x: vertical ? proxy.size.width / 2 : along,
                                  y: vertical ? length - along : proxy.size.height / 2)
                }
            }
        }
        .frame(width: vertical ? height : nil, height: vertical ? nil : height)
        // Room for the pace marker on both sides of the bar.
        .padding(vertical ? .horizontal : .vertical, 2)
        .accessibilityHidden(true)
    }
}

extension CountDirection {
    /// Where the bar's fill would end with even use: the elapsed share in
    /// "% used" mode, the share of time left in "% left" mode.
    nonisolated func paceMarkerPercent(for window: UsageWindow, now: Date) -> Double? {
        window.elapsedFraction(now: now).map { displayPercent($0 * 100) }
    }
}

struct SeverityValueLabel: View {
    let text: String
    let symbolName: String?
    let tint: Color?
    var plainColor: Color = .primary
    var font: Font = .meterValue()
    var isStale = false
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiateWithoutColor

    var body: some View {
        HStack(spacing: 3) {
            Text(text).font(font)
            if let symbol = isStale ? "clock" : (differentiateWithoutColor ? symbolName : nil) {
                Image(systemName: symbol)
                    .font(.system(size: 10.5, weight: .semibold))
                    .accessibilityHidden(true)
            }
        }
        .foregroundStyle(tint ?? plainColor)
        .lineLimit(1)
        .fixedSize()
    }
}

extension UsageWindow {
    func severity(now: Date = Date()) -> UsageMeterSeverity {
        .forWindow(self, now: now)
    }
}
