import XCTest
@testable import AgentMeter

final class MenuBarEntriesTests: XCTestCase {
    private let usage = ProviderUsage(
        planName: nil,
        windows: [UsageWindow(label: "5h", usedPercent: 50, resetsAt: nil)],
        asOf: nil
    )

    func testSeverityBelowSeventyFiveIsNormal() {
        let state = ProviderState.ready(ProviderUsage(
            planName: nil,
            windows: [UsageWindow(label: "5h", usedPercent: 74.9, resetsAt: nil)],
            asOf: nil
        ))
        XCTAssertEqual(MenuBarTitleRenderer.severity(for: state, balanceThreshold: 5), .normal)
    }

    func testSeverityAtSeventyFiveIsWarning() {
        let state = ProviderState.ready(ProviderUsage(
            planName: nil,
            windows: [UsageWindow(label: "5h", usedPercent: 75, resetsAt: nil)],
            asOf: nil
        ))
        XCTAssertEqual(MenuBarTitleRenderer.severity(for: state, balanceThreshold: 5), .warning)
    }

    func testSeverityAtNinetyIsCritical() {
        let state = ProviderState.ready(ProviderUsage(
            planName: nil,
            windows: [UsageWindow(label: "5h", usedPercent: 90, resetsAt: nil)],
            asOf: nil
        ))
        XCTAssertEqual(MenuBarTitleRenderer.severity(for: state, balanceThreshold: 5), .critical)
    }

    func testMenuAndSpokenSummaryIdentifyTheAheadOfPaceWindow() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let normal = UsageWindow(label: "Weekly", usedPercent: 60, resetsAt: now.addingTimeInterval(20), duration: 100)
        let warning = UsageWindow(label: "Session", usedPercent: 40, resetsAt: now.addingTimeInterval(80), duration: 100)
        let usage = ProviderUsage(planName: nil, windows: [normal, warning], asOf: now)
        let state = ProviderState.ready(usage)
        XCTAssertEqual(usage.menuSummary(direction: .used, now: now), "40%")
        XCTAssertEqual(usage.menuSummary(direction: .used, allWindows: true, now: now), "60% (40%)")
        for allWindows in [false, true] {
            XCTAssertEqual(
                MenuBarTitleRenderer.severity(for: state, balanceThreshold: 5, allWindows: allWindows, now: now),
                .warning
            )
        }
        XCTAssertEqual(usage.worstWindow, normal)
        let spoken = MenuBarAccessibilitySummary.providerSegment(
            displayName: "Codex", state: state, countDirection: .used, balanceThreshold: 5, now: now
        )
        XCTAssertEqual(spoken, "Codex: 40% used, high usage")
    }

    func testStaleWinsOverHighPercent() {
        let state = ProviderState.stale(
            ProviderUsage(
                planName: nil,
                windows: [UsageWindow(label: "5h", usedPercent: 95, resetsAt: nil)],
                asOf: nil
            ),
            error: "offline",
            since: Date()
        )
        XCTAssertEqual(MenuBarTitleRenderer.severity(for: state, balanceThreshold: 5), .stale)
    }

    func testBalanceBelowThresholdIsWarning() {
        let state = ProviderState.ready(ProviderUsage(
            planName: nil,
            windows: [],
            asOf: nil,
            balance: BalanceInfo(remaining: 3, used: nil, currencySymbol: "$")
        ))
        XCTAssertEqual(MenuBarTitleRenderer.severity(for: state, balanceThreshold: 5), .warning)
    }

    func testLoadingIsNormalAndErrorIsCritical() {
        XCTAssertEqual(MenuBarTitleRenderer.severity(for: .loading, balanceThreshold: 5), .normal)
        XCTAssertEqual(MenuBarTitleRenderer.severity(for: .error("fail"), balanceThreshold: 5), .critical)
    }

    @MainActor
    func testIconIsTemplateUnlessWarningOrCritical() {
        for severity: MenuBarSeverity in [.normal, .stale] {
            let image = MenuBarTitleRenderer.iconImage(severity: severity, accessibilityDescription: "Usage")
            XCTAssertTrue(image.isTemplate, "\(severity) should follow the menu bar appearance")
        }
        for severity: MenuBarSeverity in [.warning, .critical] {
            let image = MenuBarTitleRenderer.iconImage(severity: severity, accessibilityDescription: "Usage")
            XCTAssertFalse(image.isTemplate, "\(severity) should keep its color")
        }
        let image = MenuBarTitleRenderer.iconImage(severity: .normal, accessibilityDescription: "Usage")
        XCTAssertEqual(image.accessibilityDescription, "Usage")
        XCTAssertGreaterThan(image.size.width, 0)
        XCTAssertGreaterThan(image.size.height, 0)
    }
}
