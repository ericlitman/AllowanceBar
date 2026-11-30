import XCTest
@testable import AgentMeter

final class UsageExtrasTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_000)

    private func claude(_ json: String) throws -> ProviderUsage {
        let response = try JSONDecoder().decode(ClaudeProvider.UsageResponse.self, from: Data(json.utf8))
        return ClaudeProvider.usage(from: response, plan: nil, now: now)
    }

    func testExtraUsageConvertsCentsAndHonorsReportedPercentage() throws {
        let usage = try claude("""
        {"extra_usage":{"is_enabled":true,"used_credits":1250,"monthly_limit":20000,"currency":"USD"}}
        """)
        XCTAssertEqual(usage.extraUsage?.usedPercent, 6.25)
        XCTAssertEqual(usage.extraUsage?.spendLabel, "$12.50 / $200")
        let reported = try claude("""
        {"extra_usage":{"is_enabled":true,"used_credits":0,"monthly_limit":null,"utilization":125}}
        """)
        XCTAssertEqual(reported.extraUsage?.usedPercent, 100)
        XCTAssertEqual(reported.extraUsage?.spendLabel, "$0")
        let disabled = try claude(#"{"extra_usage":{"is_enabled":false,"utilization":50}}"#)
        XCTAssertNil(disabled.extraUsage)
        XCTAssertNil(try claude(#"{"extra_usage":{"is_enabled":true,"monthly_limit":0}}"#).extraUsage)
        XCTAssertEqual(BalanceInfo.credits(27340).display, "27,340 credits")
    }

    func testOutOfCreditsKeepsTheConfiguredExtraUsageCap() throws {
        let json = """
        {"extra_usage":{"is_enabled":false,"monthly_limit":20000,"used_credits":0.0,
         "utilization":0.0,"currency":"USD","disabled_reason":"out_of_credits",
         "user_disabled":false,"credits_ever_enabled":true}}
        """
        let extra = try XCTUnwrap(claude(json).extraUsage)
        XCTAssertEqual(extra.spendLabel, "$0 / $200")
        XCTAssertEqual(extra.usedPercent, 0)
        XCTAssertNil(try claude(json.replacingOccurrences(of: #""user_disabled":false"#,
                                                          with: #""user_disabled":true"#)).extraUsage)
        let unconfigured = """
        {"extra_usage":{"is_enabled":false,"monthly_limit":null,"used_credits":null,"user_disabled":false}}
        """
        XCTAssertNil(try claude(unconfigured).extraUsage)
    }

    func testExtraUsageShowsTheConfiguredCapWhenSpendIsUnknown() throws {
        let usage = try claude("""
        {"extra_usage":{"is_enabled":true,"used_credits":null,"monthly_limit":20000,"utilization":10}}
        """)
        let label = try XCTUnwrap(usage.extraUsage?.spendLabel)
        XCTAssertTrue(label.contains("$200"))
    }

    func testClaudeHeadersReuseExtrasWithoutBackdatingTheLimits() async throws {
        let memory = ClaudeModelLimitMemory()
        let usage = try claude("""
        {"extra_usage":{"is_enabled":true,"utilization":45}}
        """)
        await memory.remember(usage, email: "a@example.com", now: now)
        let quota = ClaudeProxyQuota(observedAt: now, fiveHour: .init(usedPercent: 80), sevenDay: nil)
        let same = await memory.complete(quota, plan: nil, email: "A@example.com", now: now)
        XCTAssertTrue(same.isComplete)
        XCTAssertEqual(same.usage.extraUsage, usage.extraUsage)
        let later = now.addingTimeInterval(ClaudeModelLimitMemory.maxAge)
        let freshHeaders = ClaudeProxyQuota(observedAt: later, fiveHour: .init(usedPercent: 90), sevenDay: nil)
        let fresh = await memory.complete(freshHeaders, plan: nil, email: "a@example.com", now: later)
        XCTAssertFalse(fresh.isComplete)
        XCTAssertEqual(fresh.usage.extraUsage, usage.extraUsage)
        XCTAssertEqual(fresh.usage.asOf, freshHeaders.observedAt)
        let other = await memory.complete(quota, plan: nil, email: "b@example.com", now: now)
        XCTAssertNil(other.usage.extraUsage)
        await memory.remember(try claude("{}"), email: "a@example.com", now: now)
        let cleared = await memory.complete(quota, plan: nil, email: "a@example.com", now: now)
        XCTAssertNil(cleared.usage.extraUsage)
    }
}
