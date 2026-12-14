import XCTest
@testable import AgentMeter

final class DisplayWindowOrderTests: XCTestCase {
    private let hour: TimeInterval = 3_600
    private let week: TimeInterval = 7 * 86_400

    func testDisplayWindowsPutsWeeklyBeforeFiveHourAndSupplementalLastWhilePreservingProviderOrder() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let usage = ProviderUsage(
            planName: "Max",
            windows: [
                UsageWindow(label: "5h limit", usedPercent: 50, resetsAt: now.addingTimeInterval(2 * hour), duration: 5 * hour),
                UsageWindow(label: "Weekly limit", usedPercent: 50, resetsAt: now.addingTimeInterval(5 * 86_400), duration: week),
                UsageWindow(label: "Weekly (Opus)", usedPercent: 20, resetsAt: now.addingTimeInterval(5 * 86_400), duration: week, shortName: "Opus"),
                UsageWindow(label: "Weekly (Fable)", usedPercent: 30, resetsAt: now.addingTimeInterval(5 * 86_400), duration: week, shortName: "Fable"),
            ],
            asOf: now
        )

        XCTAssertEqual(
            usage.displayWindows.map(\.label),
            ["Weekly limit", "5h limit", "Weekly (Opus)", "Weekly (Fable)"]
        )
        XCTAssertEqual(
            usage.windows.map(\.label),
            ["5h limit", "Weekly limit", "Weekly (Opus)", "Weekly (Fable)"],
            "Raw provider order stays intact for schema v1 snapshots"
        )
        XCTAssertEqual(
            usage.worstWindow?.label,
            "5h limit",
            "Equal usage keeps the existing single-limit tie-break"
        )
        XCTAssertEqual(
            usage.menuWindows(allWindows: false).map(\.label),
            ["5h limit"]
        )
        XCTAssertEqual(
            usage.menuWindows(allWindows: true).map(\.label),
            ["Weekly limit", "5h limit", "Weekly (Opus)", "Weekly (Fable)"]
        )
    }

    func testDisplayWindowsKeepsGroupsInOrderAndSortsWeeklyFirstWithinEachGroup() {
        let usage = ProviderUsage(
            planName: "Google AI Ultra",
            windows: [
                UsageWindow(label: "Gemini · 5h limit", usedPercent: 10, resetsAt: nil, duration: 5 * hour),
                UsageWindow(label: "Gemini · Weekly limit", usedPercent: 40, resetsAt: nil, duration: week),
                UsageWindow(label: "Claude and GPT · 5h limit", usedPercent: 5, resetsAt: nil, duration: 5 * hour),
                UsageWindow(label: "Claude and GPT · Weekly limit", usedPercent: 18, resetsAt: nil, duration: week),
            ],
            asOf: Date()
        )

        XCTAssertEqual(
            usage.displayWindows.map(\.label),
            [
                "Gemini · Weekly limit",
                "Gemini · 5h limit",
                "Claude and GPT · Weekly limit",
                "Claude and GPT · 5h limit",
            ]
        )
    }

    func testAllLimitsMenuSummaryAndVoiceOverUseWeeklyFirstOrder() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let usage = ProviderUsage(
            planName: "Pro",
            windows: [
                UsageWindow(label: "5h limit", usedPercent: 8, resetsAt: now.addingTimeInterval(2 * hour), duration: 5 * hour),
                UsageWindow(label: "Weekly limit", usedPercent: 35, resetsAt: now.addingTimeInterval(5 * 86_400), duration: week),
            ],
            asOf: now
        )

        XCTAssertEqual(
            usage.menuSummary(direction: .used, allWindows: true, showsPace: false, now: now),
            "35% (8%)"
        )
        let spoken = MenuBarAccessibilitySummary.providerSegment(
            displayName: "Codex",
            state: .ready(usage),
            countDirection: .used,
            balanceThreshold: 5,
            allWindows: true,
            includesPace: false,
            now: now
        )
        XCTAssertEqual(spoken, "Codex: Weekly limit, 35% used; 5h limit, 8% used")
    }
}
