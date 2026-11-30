import XCTest
@testable import AgentMeter

final class UsageExtrasTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_000)

    private func claude(_ json: String) throws -> ProviderUsage {
        let response = try JSONDecoder().decode(ClaudeProvider.UsageResponse.self, from: Data(json.utf8))
        return ClaudeProvider.usage(from: response, plan: nil, now: now)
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
        let alternate = json.replacingOccurrences(of: "cedar_ember", with: "reset_credits")
        XCTAssertEqual(try claude(alternate).resetCreditExpirations, [end, end, nil])
        XCTAssertEqual(try claude(json.replacingOccurrences(of: "eligible\":true", with: "eligible\":false")).resetCreditExpirations, [])
    }

    func testClaudeCapsRecordsAndAvailableResets() throws {
        let grants = Array(repeating: "null", count: 199) + [#"{"resets_left":1}"#, #"{"resets_left":49}"#]
        XCTAssertEqual(try claude(#"{"cedar_ember":{"eligible":true,"grants":[\#(grants.joined(separator: ","))]}}"#)
            .resetCreditExpirations.count, 1)
        XCTAssertEqual(try claude(#"{"cedar_ember":{"eligible":true,"grants":[{"resets_left":1000000}]}}"#)
            .resetCreditExpirations.count, 50)
    }

    func testClaudeHeadersReuseResetCreditsForTheSameAccountUntilTheNextAnswer() async throws {
        let memory = ClaudeModelLimitMemory()
        let usage = try claude("""
        {"cedar_ember":{"eligible":true,"grants":[{"resets_left":2}]}}
        """)
        await memory.remember(usage, email: "a@example.com", now: now)
        let quota = ClaudeProxyQuota(observedAt: now, fiveHour: .init(usedPercent: 80), sevenDay: nil)
        let same = await memory.complete(quota, plan: nil, email: "A@example.com", now: now)
        XCTAssertTrue(same.isComplete)
        XCTAssertEqual(same.usage.resetCreditExpirations, [nil, nil])
        let other = await memory.complete(quota, plan: nil, email: "b@example.com", now: now)
        XCTAssertTrue(other.usage.resetCreditExpirations.isEmpty)
        await memory.remember(try claude("{}"), email: "a@example.com", now: now)
        let cleared = await memory.complete(quota, plan: nil, email: "a@example.com", now: now)
        XCTAssertTrue(cleared.usage.resetCreditExpirations.isEmpty)
    }

    func testExpiredRememberedClaudeCreditsDoNotBackdateFreshProxyUsage() async {
        let memory = ClaudeModelLimitMemory()
        let oldAnswer = now.addingTimeInterval(-ClaudeModelLimitMemory.maxAge - 1)
        var usage = ProviderUsage(planName: nil, windows: [], asOf: oldAnswer)
        usage.resetCreditExpirations = [now.addingTimeInterval(-1), now]
        await memory.remember(usage, email: "a@example.com", now: oldAnswer)

        let quota = ClaudeProxyQuota(observedAt: now, fiveHour: .init(usedPercent: 80), sevenDay: nil)
        let result = await memory.complete(quota, plan: nil, email: "a@example.com", now: now)

        XCTAssertEqual(result.usage.asOf, now)
        XCTAssertTrue(result.usage.resetCreditExpirations.isEmpty)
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

    func testResetCreditAccessibilityValueNamesExpirationSeverity() throws {
        let dates: [Date?] = [now.addingTimeInterval(3600), now.addingTimeInterval(5 * 86_400), nil]
        let text = try XCTUnwrap(ResetCreditText(expirations: dates, now: now))
        let values = text.accessibilityValue.components(separatedBy: "\n")
        XCTAssertEqual(values.count, 3)
        XCTAssertTrue(values[0].hasSuffix(L("expiring very soon")))
        XCTAssertTrue(values[1].hasSuffix(L("expiring soon")))
        XCTAssertEqual(values[2], L("No expiry"))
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
        let earlier = now.addingTimeInterval(-1)
        XCTAssertEqual(SubscriptionRenewalInfo.hoverText(auto: canceled, manual: manual, now: earlier), "Cancels " + now.formatted(date: .abbreviated, time: .omitted))
        let expires = try parse(#"{"active_until":1000,"will_renew":false}"#)
        XCTAssertEqual(SubscriptionRenewalInfo.hoverText(auto: expires, manual: manual, now: earlier), "Expires " + now.formatted(date: .abbreviated, time: .omitted))
        XCTAssertEqual(try parse(#"{"active_until":1000,"will_renew":true}"#).renewsAt, now)
        XCTAssertEqual(SubscriptionRenewalInfo.hoverText(auto: nil, manual: manual, now: now), "Renews " + now.formatted(date: .abbreviated, time: .omitted))
    }

    func testFlatSubscriptionDatesRequireAnExplicitRenewalStatus() throws {
        let decoder = JSONDecoder()
        for json in [
            #"{"active_until":1000}"#,
            #"{"active_until":1000,"will_renew":null}"#,
            #"{"active_until":1000,"will_renew":"false"}"#,
        ] {
            XCTAssertThrowsError(try decoder.decode(SubscriptionRenewalInfo.self, from: Data(json.utf8))) {
                guard case DecodingError.dataCorrupted = $0 else {
                    return XCTFail("Expected invalid subscription data for \(json), got \($0)")
                }
            }
        }

        let renewing = Data(#"{"active_until":1000,"will_renew":true}"#.utf8)
        let expiring = Data(#"{"active_until":1000,"will_renew":false}"#.utf8)
        XCTAssertEqual(
            try decoder.decode(SubscriptionRenewalInfo.self, from: renewing),
            SubscriptionRenewalInfo(renewsAt: now, expiresAt: now)
        )
        XCTAssertEqual(
            try decoder.decode(SubscriptionRenewalInfo.self, from: expiring),
            SubscriptionRenewalInfo(expiresAt: now)
        )
    }

    func testMalformedEntitlementDatesCannotBecomeDefiniteExpiry() throws {
        let decoder = JSONDecoder()
        for key in ["renews_at", "cancels_at"] {
            let json = """
            {"entitlement":{"has_active_subscription":true,"\(key)":"invalid","expires_at":2000}}
            """
            XCTAssertThrowsError(try decoder.decode(SubscriptionRenewalInfo.self, from: Data(json.utf8))) {
                guard case DecodingError.dataCorrupted(let context) = $0 else {
                    return XCTFail("Expected an invalid subscription date, got \($0)")
                }
                XCTAssertEqual(context.codingPath.map(\.stringValue), ["entitlement", key])
            }
        }
        let nullDates = Data(#"{"entitlement":{"renews_at":null,"cancels_at":null,"expires_at":2000}}"#.utf8)
        XCTAssertEqual(
            try decoder.decode(SubscriptionRenewalInfo.self, from: nullDates),
            SubscriptionRenewalInfo(expiresAt: Date(timeIntervalSince1970: 2000))
        )
    }

    @MainActor
    func testInactiveChatGPTSubscriptionSuppressesUnconfirmedManualRenewal() throws {
        let json = Data(#"{"entitlement":{"has_active_subscription":false,"expires_at":2000}}"#.utf8)
        let automatic = try JSONDecoder().decode(SubscriptionRenewalInfo.self, from: json)
        XCTAssertTrue(automatic.isInactive)
        XCTAssertNil(automatic.expiresAt)

        let suite = "RenewalTrackerTests.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        var tracker = RenewalTracker(defaults: defaults)

        for platform in [SubscriptionRenewal.Platform.chatgpt, .apple, .google] {
            let manual = SubscriptionRenewal(anchorDate: now, platform: platform, remindDaysBefore: 1)
            XCTAssertNil(SubscriptionRenewalInfo.hoverText(auto: automatic, manual: manual, now: now))
            let presentation = ProviderModule.renewalPresentation(automatic: automatic, manual: manual, now: now)
            XCTAssertNil(presentation.text)
            XCTAssertNil(presentation.manual)
            XCTAssertNil(SubscriptionRenewalInfo.effectiveRenewal(auto: automatic, manual: manual, now: now))
            XCTAssertNil(tracker.pendingNotification(
                providerID: "codex", renewal: manual, automatic: automatic, now: now
            ))
        }
    }

    func testRenewalHoverFallsBackToManualWhenRenewalPassesBeforeExpiration() {
        let manualDate = now.addingTimeInterval(86_400)
        let manual = SubscriptionRenewal(anchorDate: manualDate, platform: .chatgpt, remindDaysBefore: 0)
        let automatic = SubscriptionRenewalInfo(renewsAt: now, expiresAt: now.addingTimeInterval(3600))

        XCTAssertNil(SubscriptionRenewalInfo.hoverText(auto: automatic, manual: nil, now: now))
        XCTAssertEqual(
            SubscriptionRenewalInfo.hoverText(auto: automatic, manual: manual, now: now),
            String(format: L("Renews %@"), manualDate.formatted(date: .abbreviated, time: .omitted))
        )
    }

    @MainActor
    func testAutomaticCancellationHidesManualRenewalRowUntilCancellationPasses() {
        let manual = SubscriptionRenewal(anchorDate: now, platform: .chatgpt, remindDaysBefore: 0)
        let cancellation = now.addingTimeInterval(1)
        let automatic = SubscriptionRenewalInfo(cancelsAt: cancellation)

        XCTAssertNil(ProviderModule.renewalPresentation(automatic: automatic, manual: manual, now: now).manual)
        XCTAssertEqual(ProviderModule.renewalPresentation(automatic: automatic, manual: manual, now: cancellation).manual, manual)
    }

    @MainActor
    func testConfirmedNonChatGPTBillingUsesManualRenewalInHoverAndRow() {
        let automatic = SubscriptionRenewalInfo(renewsAt: now.addingTimeInterval(3600))
        let manualDate = now.addingTimeInterval(86_400)
        let expected = String(format: L("Renews %@"), manualDate.formatted(date: .abbreviated, time: .omitted))

        for platform in [SubscriptionRenewal.Platform.apple, .google] {
            var manual = SubscriptionRenewal(
                anchorDate: manualDate, platform: platform, confirmedAt: now, remindDaysBefore: 0
            )
            XCTAssertEqual(SubscriptionRenewalInfo.hoverText(auto: automatic, manual: manual, now: now), expected)
            let presentation = ProviderModule.renewalPresentation(automatic: automatic, manual: manual, now: now)
            XCTAssertEqual(presentation.text, expected)
            XCTAssertEqual(presentation.manual, manual)

            let inactive = SubscriptionRenewalInfo(isInactive: true)
            XCTAssertEqual(SubscriptionRenewalInfo.hoverText(auto: inactive, manual: manual, now: now), expected)
            let inactivePresentation = ProviderModule.renewalPresentation(automatic: inactive, manual: manual, now: now)
            XCTAssertEqual(inactivePresentation.text, expected)
            XCTAssertEqual(inactivePresentation.manual, manual)

            manual.confirmedAt = nil
            let unconfirmed = ProviderModule.renewalPresentation(automatic: automatic, manual: manual, now: now)
            XCTAssertNil(unconfirmed.manual)
            XCTAssertEqual(unconfirmed.text, SubscriptionRenewalInfo.hoverText(auto: automatic, manual: nil, now: now))
        }
    }

    func testCancellationAndExpirySuppressManualRenewalReminder() {
        let suite = "RenewalTrackerTests.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let renewal = SubscriptionRenewal(anchorDate: now, platform: .chatgpt, remindDaysBefore: 1)
        let later = now.addingTimeInterval(3600)
        var tracker = RenewalTracker(defaults: defaults)

        for automatic in [
            SubscriptionRenewalInfo(renewsAt: later, cancelsAt: later),
            SubscriptionRenewalInfo(expiresAt: later),
        ] {
            XCTAssertNil(tracker.pendingNotification(providerID: "codex", renewal: renewal, automatic: automatic, now: now))
        }
        for (index, automatic) in [
            SubscriptionRenewalInfo(cancelsAt: now),
            SubscriptionRenewalInfo(expiresAt: now.addingTimeInterval(-1)),
        ].enumerated() {
            XCTAssertEqual(
                tracker.pendingNotification(
                    providerID: "elapsed-\(index)", renewal: renewal, automatic: automatic, now: now
                )?.date,
                now
            )
        }
    }

    func testConfirmedAppStoreRenewalsKeepTheirManualReminder() {
        let suite = "RenewalTrackerTests.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        var tracker = RenewalTracker(defaults: defaults)
        let later = now.addingTimeInterval(3600)

        for platform in [SubscriptionRenewal.Platform.apple, .google] {
            let renewal = SubscriptionRenewal(
                anchorDate: now, platform: platform, confirmedAt: now, remindDaysBefore: 1
            )
            for (index, automatic) in [
                SubscriptionRenewalInfo(cancelsAt: later),
                SubscriptionRenewalInfo(expiresAt: later),
                SubscriptionRenewalInfo(isInactive: true),
            ].enumerated() {
                XCTAssertEqual(
                    tracker.pendingNotification(
                        providerID: "\(platform)-\(index)", renewal: renewal, automatic: automatic, now: now
                    ),
                    SubscriptionRenewalInfo.ResolvedRenewal(date: now, platform: platform, confirmedAt: now)
                )
            }
        }
    }

    @MainActor
    func testAutomaticChatGPTRenewalSetsTheReminderTimeAndPlatform() throws {
        let suite = "RenewalTrackerTests.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: 0))
        var tracker = RenewalTracker(defaults: defaults)
        let manual = SubscriptionRenewal(anchorDate: now, platform: .apple, remindDaysBefore: 1)
        let automaticDate = now.addingTimeInterval(3 * 86_400)
        let automatic = SubscriptionRenewalInfo(renewsAt: automaticDate, expiresAt: automaticDate)
        let reminderDate = try XCTUnwrap(manual.reminderDate(for: automaticDate, calendar: calendar))

        XCTAssertNil(tracker.pendingNotification(
            providerID: "codex", renewal: manual, automatic: automatic, now: now, calendar: calendar
        ))
        let renewal = try XCTUnwrap(tracker.pendingNotification(
            providerID: "codex", renewal: manual, automatic: automatic, now: reminderDate, calendar: calendar
        ))
        XCTAssertEqual(renewal.date, automaticDate)
        XCTAssertEqual(renewal.platform, .chatgpt)

        let provider = CodexProvider()
        let notification = NotificationManager.renewalNotification(provider: provider, renewal: renewal)
        XCTAssertEqual(notification.content.body, String(
            format: L("%@ renews %@ via %@."),
            provider.displayName, automaticDate.formatted(date: .abbreviated, time: .omitted), L("ChatGPT")
        ))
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
}
