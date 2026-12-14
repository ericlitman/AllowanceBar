import AppKit
import XCTest
@testable import AgentMeter

final class AccessibilityTests: XCTestCase {
    private let usage = ProviderUsage(
        planName: nil,
        windows: [UsageWindow(label: "5h", usedPercent: 25, resetsAt: nil)],
        asOf: nil
    )

    func testMenuBarSummaryIncludesAppNameAndProviders() {
        let summary = MenuBarAccessibilitySummary.build(
            providers: [
                .init(displayName: "Codex", state: .ready(usage)),
                .init(
                    displayName: "Cursor",
                    state: .ready(ProviderUsage(
                        planName: nil,
                        windows: [UsageWindow(label: "Monthly", usedPercent: 82, resetsAt: nil)],
                        asOf: nil
                    ))
                ),
            ],
            countDirection: .used,
            balanceThreshold: 5
        )

        XCTAssertTrue(summary.contains("Allowance Bar"))
        XCTAssertTrue(summary.contains("Codex"))
        XCTAssertTrue(summary.contains("25% used"))
        XCTAssertTrue(summary.contains("Cursor"))
        XCTAssertTrue(summary.contains("82% used"))
        XCTAssertTrue(summary.contains("high usage"))
    }

    func testMenuBarSummaryIncludesStaleQualifier() {
        let summary = MenuBarAccessibilitySummary.build(
            providers: [
                .init(
                    displayName: "Venice",
                    state: .stale(
                        ProviderUsage(
                            planName: nil,
                            windows: [],
                            asOf: nil,
                            balance: BalanceInfo(remaining: 12, used: nil, currencySymbol: "$")
                        ),
                        error: "offline",
                        since: Date()
                    )
                ),
            ],
            countDirection: .used,
            balanceThreshold: 5
        )

        XCTAssertTrue(summary.contains("Venice"))
        XCTAssertTrue(summary.contains("data is stale"))
    }

    func testMenuBarSummaryUsesRemainingDirection() {
        let summary = MenuBarAccessibilitySummary.build(
            providers: [
                .init(displayName: "Codex", state: .ready(usage)),
            ],
            countDirection: .remaining,
            balanceThreshold: 5
        )

        XCTAssertTrue(summary.contains("75% remaining"))
    }

    func testMenuBarSummaryIncludesLowBalanceQualifier() {
        let summary = MenuBarAccessibilitySummary.build(
            providers: [
                .init(
                    displayName: "OpenRouter",
                    state: .ready(ProviderUsage(
                        planName: nil,
                        windows: [],
                        asOf: nil,
                        balance: BalanceInfo(remaining: 3, used: nil, currencySymbol: "$")
                    ))
                ),
            ],
            countDirection: .used,
            balanceThreshold: 5
        )

        XCTAssertTrue(summary.contains("OpenRouter"))
        XCTAssertTrue(summary.contains("low balance"))
    }

    func testMenuBarSummaryErrorState() {
        let summary = MenuBarAccessibilitySummary.build(
            providers: [
                .init(displayName: "Claude", state: .error("network down")),
            ],
            countDirection: .used,
            balanceThreshold: 5
        )

        XCTAssertTrue(summary.contains("Claude"))
        XCTAssertTrue(summary.contains("error"))
    }

    func testMenuBarSummaryEmptyProvidersIsAppNameOnly() {
        let summary = MenuBarAccessibilitySummary.build(
            providers: [],
            countDirection: .used,
            balanceThreshold: 5
        )
        XCTAssertEqual(summary, "Allowance Bar")
    }

    func testUsageMeterSeverityQualifiers() {
        XCTAssertNil(UsageMeterSeverity.normal.qualifier)
        XCTAssertEqual(UsageMeterSeverity.warning.qualifier, "high usage")
        XCTAssertEqual(UsageMeterSeverity.critical.qualifier, "nearly used up")
    }

    @MainActor
    func testMenuBarValueShowsSeveritySymbolsOnlyWhenDifferentiatingWithoutColor() throws {
        let text = "Cx 95%"
        let font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .semibold)
        let width = ceil((text as NSString).size(withAttributes: [.font: font]).width)
        for severity: MenuBarSeverity in [.warning, .critical] {
            let entries: [MenuBarEntry] = [(text, severity, "codex")]
            let plain = MenuBarTitleRenderer.image(entries: entries, accessibilityDescription: "Usage",
                                                  differentiateWithoutColor: false)
            let withSymbol = MenuBarTitleRenderer.image(entries: entries, accessibilityDescription: "Usage",
                                                       differentiateWithoutColor: true)
            XCTAssertEqual(plain.size.width, width)
            XCTAssertGreaterThan(withSymbol.size.width, plain.size.width)
            try assertImageDrawsBeyond(withSymbol, width: plain.size.width)
            XCTAssertEqual(plain.accessibilityDescription, "Usage")
            XCTAssertEqual(withSymbol.accessibilityDescription, "Usage")
        }
    }

    @MainActor
    func testMenuBarIconShowsSeveritySymbolsOnlyWhenDifferentiatingWithoutColor() throws {
        for severity: MenuBarSeverity in [.normal, .stale, .warning, .critical] {
            let plain = MenuBarTitleRenderer.iconImage(severity: severity, accessibilityDescription: "Usage",
                                                      differentiateWithoutColor: false)
            let withSymbol = MenuBarTitleRenderer.iconImage(severity: severity, accessibilityDescription: "Usage",
                                                           differentiateWithoutColor: true)
            XCTAssertEqual(plain.size.width, 16)
            if severity == .warning || severity == .critical {
                XCTAssertGreaterThan(withSymbol.size.width, plain.size.width)
                try assertImageDrawsBeyond(withSymbol, width: plain.size.width)
            } else {
                XCTAssertEqual(withSymbol.size, plain.size)
            }
            XCTAssertEqual(withSymbol.accessibilityDescription, "Usage")
        }
    }

    @MainActor
    private func assertImageDrawsBeyond(_ image: NSImage, width: CGFloat) throws {
        let data = try XCTUnwrap(image.tiffRepresentation)
        let bitmap = try XCTUnwrap(NSBitmapImageRep(data: data))
        let startX = Int((width * CGFloat(bitmap.pixelsWide) / image.size.width).rounded(.up))
        for x in startX..<bitmap.pixelsWide {
            for y in 0..<bitmap.pixelsHigh {
                if let color = bitmap.colorAt(x: x, y: y), color.alphaComponent > 0.2 { return }
            }
        }
        XCTFail("The severity symbol did not draw beyond the original image bounds")
    }
}
