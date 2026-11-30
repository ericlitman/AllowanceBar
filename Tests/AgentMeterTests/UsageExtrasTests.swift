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

    func testClaudeVersionUsesLeadingVersionAndFallsBackWhenUnavailable() {
        XCTAssertEqual(ClaudeProvider.cliVersion(from: "2.2.17 (Claude Code)\n"), "2.2.17")
        XCTAssertEqual(ClaudeProvider.cliVersion(from: nil), "2.1.332")
        XCTAssertEqual(ClaudeProvider.cliVersion(from: "error 2.2.17"), "2.1.332")
        XCTAssertEqual(ClaudeProvider.cliVersion(from: "2.2.17garbage"), "2.1.332")
        let output = CommandLocator.commandOutput(URL(fileURLWithPath: "/bin/sleep"), arguments: ["10"],
                                                  before: Date().addingTimeInterval(0.1))
        XCTAssertNil(output)
    }

    func testBankedResetsFromClaudeWithUTCOffsets() throws {
        let json = """
        {"cedar_ember":{"eligible":true,"grants":[
          {"resets_left":0,"starts_at":"2026-11-01T00:00:00+00:00","ends_at":"2026-12-16T04:59:00+00:00"},
          {"resets_left":1,"starts_at":"2026-11-15T00:00:00+00:00","ends_at":"2026-12-16T04:59:00+00:00",
           "label":"Weekly reset"}]}}
        """
        let response = try JSONDecoder().decode(ClaudeProvider.UsageResponse.self, from: Data(json.utf8))
        let usage = ClaudeProvider.usage(from: response, plan: nil, now: Date(timeIntervalSince1970: 1_795_953_600))
        XCTAssertEqual(usage.resetCreditExpirations, [Date(timeIntervalSince1970: 1_797_397_140)])
        let ineligible = #"{"cedar_ember":{"eligible":false,"ineligible_reason":"cli_version","grants":[]}}"#
        XCTAssertTrue(try claude(ineligible).resetCreditExpirations.isEmpty)
    }

    func testSonnetAndMalformedExtensionsLeaveOtherLimitsIntact() throws {
        let usage = try claude("""
        {"seven_day_sonnet":{"utilization":53},"extra_usage":"bad","cedar_ember":true,
         "limits":[{"kind":"weekly_scoped","scope":{"model":{"display_name":"sonnet"}},"percent":80}]}
        """)
        XCTAssertEqual(usage.windows.map(\.label), ["Weekly (Sonnet)"])
        XCTAssertEqual(usage.windows.first?.shortName, "Sonnet")
        XCTAssertEqual(usage.windows.first?.usedPercent, 53)
    }

    func testClaudeGrantsRespectDatesPauseAndEligibility() throws {
        let grants = """
        [true,{"resets_left":"x"},{"resets_left":10,"paused":true},{"resets_left":0},
         {"resets_left":1,"starts_at":"1970-01-01T00:16:41Z"},{"resets_left":5,"ends_at":"1970-01-01T00:16:40Z"},
         {"resets_left":9,"ends_at":"bad"},{"resets_left":1,"starts_at":"bad"},
         {"resets_left":2,"starts_at":"1970-01-01T00:16:40Z","ends_at":"1970-01-01T00:16:41Z"},
         {"resets_left":1,"ends_at":null}]
        """
        let json = #"{"cedar_ember":{"eligible":true,"grants":\#(grants)}}"#
        let end = now.addingTimeInterval(1)
        XCTAssertEqual(try claude(json).resetCreditExpirations, [end, end, nil])
        XCTAssertEqual(try claude(json.replacingOccurrences(of: "eligible\":true", with: "eligible\":false")).resetCreditExpirations, [])
    }

    func testClaudeCapsRecordsAndAvailableResets() throws {
        let grants = Array(repeating: "null", count: 199) + [#"{"resets_left":1}"#, #"{"resets_left":49}"#]
        XCTAssertEqual(try claude(#"{"cedar_ember":{"eligible":true,"grants":[\#(grants.joined(separator: ","))]}}"#)
            .resetCreditExpirations.count, 1)
        XCTAssertEqual(try claude(#"{"cedar_ember":{"eligible":true,"grants":[{"resets_left":1000000}]}}"#)
            .resetCreditExpirations.count, 50)
    }

    func testClaudeHeadersReuseExtrasForTheSameAccountUntilTheNextAnswer() async throws {
        let memory = ClaudeModelLimitMemory()
        let usage = try claude("""
        {"extra_usage":{"is_enabled":true,"utilization":45},
         "cedar_ember":{"eligible":true,"grants":[{"resets_left":2}]}}
        """)
        await memory.remember(usage, email: "a@example.com", now: now)
        let quota = ClaudeProxyQuota(observedAt: now, fiveHour: .init(usedPercent: 80), sevenDay: nil)
        let same = await memory.complete(quota, plan: nil, email: "A@example.com", now: now)
        XCTAssertTrue(same.isComplete)
        XCTAssertEqual(same.usage.extraUsage, usage.extraUsage)
        XCTAssertEqual(same.usage.resetCreditExpirations, [nil, nil])
        let other = await memory.complete(quota, plan: nil, email: "b@example.com", now: now)
        XCTAssertNil(other.usage.extraUsage)
        XCTAssertTrue(other.usage.resetCreditExpirations.isEmpty)
        await memory.remember(try claude("{}"), email: "a@example.com", now: now)
        let cleared = await memory.complete(quota, plan: nil, email: "a@example.com", now: now)
        XCTAssertNil(cleared.usage.extraUsage)
        XCTAssertTrue(cleared.usage.resetCreditExpirations.isEmpty)
    }

    func testBothCodexCreditFormatsSkipMalformedAndUnavailableEntries() throws {
        let credits = """
        {"credits":[7,{"status":"available","expiresAt":1000},{"status":"available","expires_at":"1970-01-01T00:16:41Z"},
         {"status":"spent"},{"status":"available","expires_at":null},{"status":"available","expiresAt":"broken"}]}
        """
        let expirations: [Date?] = [now, now.addingTimeInterval(1), nil]
        let proxy = try JSONDecoder().decode(CodexResetCredits.self, from: Data(credits.utf8))
        XCTAssertEqual(proxy.expirations, expirations)
        let json = #"{"result":{"rateLimits":{},"rateLimitResetCredits":\#(credits)}}"#
        let local = try XCTUnwrap(CodexAppServerClient.parseRateLimits(Data(json.utf8)))
        let reading = CodexAccountReading(email: nil, planType: nil, rateLimits: local)
        XCTAssertEqual(CodexAppServerClient.usage(from: reading, now: now).resetCreditExpirations, expirations)
    }

    func testCodexAdditionalLimitsSkipBadEntriesWithoutChangingMainLimits() throws {
        let json = """
        {"rate_limit":{"primary_window":{"used_percent":40,"limit_window_seconds":18000}},
         "additional_rate_limits":[false,{},{"limit_name":"X","rate_limit":true},
         {"metered_feature":"Feature","rate_limit":{"primary_window":"bad","secondary_window":{"used_percent":8}}},
         {"limit_name":"Review","metered_feature":"unused","rate_limit":{"primary_window":{"used_percent":90}}}]}
        """
        let usage = try CLIProxyAccountProvider.codexUsage(from: Data(json.utf8), fallbackPlan: nil, now: now)
        XCTAssertEqual(usage.windows.map(\.usedPercent), [40, 8, 90])
        XCTAssertEqual(usage.windows.map(\.groupName), [nil, "Feature", "Review"])
        XCTAssertEqual(usage.windows.first?.label, "5h limit")
    }

    func testResetCreditTextSkipsExpiredSortsAndTruncates() throws {
        let dates: [Date?] = [nil, now, now.addingTimeInterval(165_600), now.addingTimeInterval(180),
                              now.addingTimeInterval(3_780), now.addingTimeInterval(600)]
        let text = try XCTUnwrap(ResetCreditText(expirations: dates, now: now))
        XCTAssertEqual(text.durations, "3m · 10m · 1h 3m · 1d 22h · +1")
        XCTAssertEqual(text.exactDates.components(separatedBy: "\n").count, 5)
        XCTAssertTrue(text.exactDates.hasSuffix("No expiry"))
        XCTAssertEqual(ResetCreditText(expirations: [nil], now: now)?.durations, "No expiry")
        XCTAssertNil(ResetCreditText(expirations: [now], now: now))
    }

    func testResetCreditTextColorsExpiringCreditsByThreshold() throws {
        let hour: TimeInterval = 3600
        let day: TimeInterval = 24 * hour
        let dates: [Date?] = [
            now.addingTimeInterval(72 * hour - 60),
            now.addingTimeInterval(72 * hour),
            now.addingTimeInterval(10 * day - 60),
            now.addingTimeInterval(10 * day),
            nil,
        ]
        let text = try XCTUnwrap(ResetCreditText(expirations: dates, now: now))
        XCTAssertEqual(text.items.map(\.severity), [.critical, .warning, .warning, .normal, .normal])
        XCTAssertEqual(ResetCreditText(expirations: [nil], now: now)?.items.map(\.severity), [.normal])
    }

    func testRenewalHoverChoosesCancellationRenewalExpirationAndManualDate() throws {
        func parse(_ json: String) throws -> SubscriptionRenewalInfo {
            try JSONDecoder().decode(SubscriptionRenewalInfo.self, from: Data(json.utf8))
        }
        let manual = SubscriptionRenewal(anchorDate: now, platform: .chatgpt, remindDaysBefore: 0)
        let auto = try parse("""
        {"entitlement":{"renews_at":"2026-12-25T02:11:57+00:00","expires_at":"2026-12-25T08:11:57+00:00",
                        "billing_period":"monthly"}}
        """)
        let text = SubscriptionRenewalInfo.hoverText(auto: auto, manual: manual, now: now)
        XCTAssertEqual(text, "Renews " + (try XCTUnwrap(auto.renewsAt)).formatted(date: .abbreviated, time: .omitted) + " · Monthly")
        var canceled = auto
        canceled.cancelsAt = now
        XCTAssertEqual(SubscriptionRenewalInfo.hoverText(auto: canceled, manual: manual), "Cancels " + now.formatted(date: .abbreviated, time: .omitted))
        let expires = try parse(#"{"active_until":1000,"will_renew":false}"#)
        XCTAssertEqual(SubscriptionRenewalInfo.hoverText(auto: expires, manual: manual), "Expires " + now.formatted(date: .abbreviated, time: .omitted))
        XCTAssertEqual(try parse(#"{"active_until":1000,"will_renew":true}"#).renewsAt, now)
        XCTAssertEqual(SubscriptionRenewalInfo.hoverText(auto: nil, manual: manual, now: now), "Renews " + now.formatted(date: .abbreviated, time: .omitted))
    }

    func testKeychainWritesAndRemovalsUpdateTheCache() {
        let account = "test-" + UUID().uuidString
        defer { KeychainStore.delete(account) }
        XCTAssertTrue(KeychainStore.set("first", account: account))
        XCTAssertEqual(KeychainStore.cachedValue(account) { nil }, "first")
        XCTAssertTrue(KeychainStore.set("second", account: account))
        XCTAssertEqual(KeychainStore.get(account), "second")
        XCTAssertTrue(KeychainStore.delete(account))
        XCTAssertNil(KeychainStore.cachedValue(account) { nil })
    }

    func testResetCreditCacheExpiresAfterFifteenMinutesAndDropsFailedResults() async {
        let cache = CLIProxyLookupCache<[Date?]>(maxAge: 900, keepsLastValueOnFailure: false)
        let first = await cache.value(for: "a", now: now) { [nil] }
        let cached = await cache.value(for: "a", now: now.addingTimeInterval(899)) { [] }
        let expired = await cache.value(for: "a", now: now.addingTimeInterval(900)) { nil }
        XCTAssertEqual(first, [nil])
        XCTAssertEqual(cached, first)
        XCTAssertNil(expired)
    }

    func testConcurrentKeychainReadsShareOnlyPositiveAnswers() {
        let account = "test-" + UUID().uuidString
        defer { KeychainStore.resetCache() }
        XCTAssertNil(KeychainStore.cachedValue(account) { nil })
        var reads = 0
        DispatchQueue.concurrentPerform(iterations: 16) { _ in
            let value = KeychainStore.cachedValue(account) {
                reads += 1
                return "fixture"
            }
            XCTAssertEqual(value, "fixture")
        }
        XCTAssertEqual(reads, 1)
        KeychainStore.resetCache()
        XCTAssertNil(KeychainStore.cachedValue(account) { nil })
    }
}
