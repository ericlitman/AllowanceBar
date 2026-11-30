import XCTest
@testable import AgentMeter

final class MenuBarEntriesTests: XCTestCase {
    private let usage = ProviderUsage(
        planName: nil,
        windows: [UsageWindow(label: "5h", usedPercent: 50, resetsAt: nil)],
        asOf: nil
    )

    func testSeverityBelowSixtyIsNormal() {
        let state = ProviderState.ready(ProviderUsage(
            planName: nil,
            windows: [UsageWindow(label: "5h", usedPercent: 59.9, resetsAt: nil)],
            asOf: nil
        ))
        XCTAssertEqual(MenuBarTitleRenderer.severity(for: state, balanceThreshold: 5), .normal)
    }

    func testSeverityAtSixtyIsWarning() {
        let state = ProviderState.ready(ProviderUsage(
            planName: nil,
            windows: [UsageWindow(label: "5h", usedPercent: 60, resetsAt: nil)],
            asOf: nil
        ))
        XCTAssertEqual(MenuBarTitleRenderer.severity(for: state, balanceThreshold: 5), .warning)
    }

    func testSeverityAtEightyFiveIsCritical() {
        let state = ProviderState.ready(ProviderUsage(
            planName: nil,
            windows: [UsageWindow(label: "5h", usedPercent: 85, resetsAt: nil)],
            asOf: nil
        ))
        XCTAssertEqual(MenuBarTitleRenderer.severity(for: state, balanceThreshold: 5), .critical)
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

    func testDisabledWindowsDoNotRaiseSeverityAndAreAnnouncedAsDisabled() {
        let disabled = UsageWindow(label: "Disabled quota", usedPercent: 100, resetsAt: nil, isDisabled: true)
        let enabled = UsageWindow(label: "Available quota", usedPercent: 65, resetsAt: nil)
        let state = ProviderState.ready(ProviderUsage(planName: nil, windows: [disabled, enabled], asOf: nil))
        XCTAssertEqual(MenuBarTitleRenderer.severity(for: state, balanceThreshold: 5), .warning)
        XCTAssertEqual(state.usage?.worstWindow, enabled)

        let summary = MenuBarAccessibilitySummary.providerSegment(
            displayName: "Antigravity", state: state, countDirection: .used, balanceThreshold: 5, allWindows: true
        )
        XCTAssertTrue(summary.contains("Disabled quota, Disabled"))
        let disabledState = ProviderState.ready(ProviderUsage(planName: nil, windows: [disabled], asOf: nil))
        XCTAssertEqual(MenuBarTitleRenderer.severity(for: disabledState, balanceThreshold: 5), .normal)
        XCTAssertEqual(MenuBarAccessibilitySummary.providerSegment(
            displayName: "Antigravity", state: disabledState, countDirection: .used, balanceThreshold: 5
        ), "Antigravity: Disabled")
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
