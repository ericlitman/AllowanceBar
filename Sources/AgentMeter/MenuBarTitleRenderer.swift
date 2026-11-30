import AppKit

enum MenuBarSeverity {
    case normal, warning, critical, stale

    var symbolName: String? {
        switch self {
        case .warning: UsageMeterSeverity.warning.symbolName
        case .critical: UsageMeterSeverity.critical.symbolName
        case .normal, .stale: nil
        }
    }
}

@MainActor
enum MenuBarTitleRenderer {
    nonisolated static func severity(
        for state: ProviderState,
        balanceThreshold: Double,
        allWindows: Bool = true,
        now: Date = Date()
    ) -> MenuBarSeverity {
        switch state {
        case .stale:
            return .stale
        case .loading:
            return .normal
        case .error:
            return .critical
        case .ready(let usage):
            let severities = usage.menuWindows(allWindows: allWindows, now: now).lazy.map { $0.severity(now: now) }
            if let worst = severities.max() {
                return menuBarSeverity(from: worst)
            }
            if let balance = usage.balance, balance.kind == .remaining {
                return balance.remaining < balanceThreshold ? .warning : .normal
            }
            return .normal
        }
    }

    static func nsColor(for severity: MenuBarSeverity) -> NSColor {
        switch severity {
        case .normal: .labelColor
        case .warning: .systemOrange
        case .critical: .systemRed
        case .stale: .secondaryLabelColor
        }
    }

    nonisolated private static func menuBarSeverity(from meter: UsageMeterSeverity) -> MenuBarSeverity {
        switch meter {
        case .normal: .normal
        case .warning: .warning
        case .critical: .critical
        }
    }

    static func image(
        entries: [MenuBarEntry],
        accessibilityDescription: String,
        differentiateWithoutColor: Bool = NSWorkspace.shared.accessibilityDisplayShouldDifferentiateWithoutColor
    ) -> NSImage {
        let font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        let attributed = NSMutableAttributedString()
        for (index, entry) in entries.enumerated() {
            if index > 0 {
                attributed.append(NSAttributedString(
                    string: " · ",
                    attributes: [.font: font, .foregroundColor: NSColor.tertiaryLabelColor]
                ))
            }
            let color = nsColor(for: entry.severity)
            let emphasized = entry.severity == .warning || entry.severity == .critical
            attributed.append(NSAttributedString(
                string: entry.text,
                attributes: [
                    .font: emphasized ? NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .semibold) : font,
                    .foregroundColor: color,
                ]
            ))
            if differentiateWithoutColor,
               let symbol = symbolImage(for: entry.severity, color: color, pointSize: font.pointSize - 1) {
                let attachment = NSTextAttachment()
                attachment.image = symbol
                attachment.bounds = CGRect(
                    x: 0, y: ((font.capHeight - symbol.size.height) / 2).rounded(),
                    width: symbol.size.width, height: symbol.size.height
                )
                attributed.append(NSAttributedString(string: "\u{2009}", attributes: [.font: font]))
                attributed.append(NSAttributedString(attachment: attachment))
            }
        }
        let size = attributed.size()
        let image = NSImage(size: NSSize(width: ceil(size.width), height: ceil(size.height)), flipped: false) { _ in
            attributed.draw(at: .zero)
            return true
        }
        image.isTemplate = false
        image.accessibilityDescription = accessibilityDescription
        return image
    }

    private static func symbolImage(for severity: MenuBarSeverity, color: NSColor, pointSize: CGFloat) -> NSImage? {
        guard let name = severity.symbolName else { return nil }
        let configuration = NSImage.SymbolConfiguration(pointSize: pointSize, weight: .semibold)
            .applying(NSImage.SymbolConfiguration(paletteColors: [color]))
        return NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(configuration)
    }

    /// Fill fractions of the three meter bars, matching the app icon.
    nonisolated static let iconBarFills: [CGFloat] = [0.84, 0.57, 0.30]

    /// Icon-only menu bar style: three allowance meters, like the app icon.
    /// Normal and stale states are template images, so macOS tints them for
    /// light and dark menu bars; warning and critical keep their color.
    static func iconImage(
        severity: MenuBarSeverity,
        accessibilityDescription: String,
        differentiateWithoutColor: Bool = NSWorkspace.shared.accessibilityDisplayShouldDifferentiateWithoutColor
    ) -> NSImage {
        let barWidth: CGFloat = 16
        let barHeight: CGFloat = 3
        let gap: CGFloat = 2
        let count = CGFloat(iconBarFills.count)
        let barStackHeight = count * barHeight + (count - 1) * gap
        let tint: NSColor? = switch severity {
        case .warning, .critical: nsColor(for: severity)
        case .normal, .stale: nil
        }
        let symbol = differentiateWithoutColor
            ? tint.flatMap { symbolImage(for: severity, color: $0, pointSize: 11) }
            : nil
        let size = NSSize(
            width: barWidth + (symbol.map { ceil($0.size.width) + gap } ?? 0),
            height: max(barStackHeight, ceil(symbol?.size.height ?? 0))
        )
        let opacity: CGFloat = severity == .stale ? 0.5 : 1

        let image = NSImage(size: size, flipped: true) { _ in
            let color = tint ?? .black
            for (index, fill) in iconBarFills.enumerated() {
                let y = (size.height - barStackHeight) / 2 + CGFloat(index) * (barHeight + gap)
                let radius = barHeight / 2
                let track = NSRect(x: 0, y: y, width: barWidth, height: barHeight)
                color.withAlphaComponent(0.35 * opacity).setFill()
                NSBezierPath(roundedRect: track, xRadius: radius, yRadius: radius).fill()
                let filled = NSRect(x: 0, y: y, width: (barWidth * fill).rounded(), height: barHeight)
                color.withAlphaComponent(opacity).setFill()
                NSBezierPath(roundedRect: filled, xRadius: radius, yRadius: radius).fill()
            }
            if let symbol {
                let bounds = NSRect(
                    x: barWidth + gap, y: (size.height - symbol.size.height) / 2,
                    width: symbol.size.width, height: symbol.size.height
                )
                symbol.draw(in: bounds, from: .zero, operation: .sourceOver, fraction: 1,
                            respectFlipped: true, hints: nil)
            }
            return true
        }
        image.isTemplate = tint == nil
        image.accessibilityDescription = accessibilityDescription
        return image
    }
}
