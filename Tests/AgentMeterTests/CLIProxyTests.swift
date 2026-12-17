import XCTest
@testable import AgentMeter

/// Answers like a CLIProxyAPI management API with two Claude logins.
private final class MockCLIProxyServer {
    private let lock = NSLock()
    private var log: [String] = []
    private var apiCallBodies: [[String: Any]] = []
    var responses: [String: (Int, String)] = [:]
    var transportError: URLError?
    var upstreamStatus = 200
    /// Overrides `upstreamStatus` for plan lookups only.
    var planStatus: Int?
    /// Overrides the status of Anthropic's usage answer, through the proxy or direct.
    var claudeUsageStatus: Int?
    var extendedUsageStatus: Int?
    var codexDetailsStatus = 200
    private(set) var directRequests: [URLRequest] = []
    /// Headers of every upstream answer the proxy passes on.
    var upstreamHeader: [String: [String]] = [:]
    /// `quota` of the Main@Example.com Claude login, as JSON; empty for none.
    var mainQuota = ""
    /// Overrides Anthropic's usage answer, through the proxy or direct.
    var claudeUsageBody: String?
    /// Overrides the Claude profile, which names a Pro plan.
    var profileBody: String?

    func reset() {
        lock.lock()
        defer { lock.unlock() }
        log = []
        apiCallBodies = []
        responses = [:]
        transportError = nil
        upstreamStatus = 200
        planStatus = nil
        claudeUsageStatus = nil
        extendedUsageStatus = nil
        codexDetailsStatus = 200
        directRequests = []
        upstreamHeader = [:]
        mainQuota = ""
        claudeUsageBody = nil
        profileBody = nil
    }

    func requestLog() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return log
    }

    func lastAPICall() -> [String: Any]? {
        lock.lock()
        defer { lock.unlock() }
        return apiCallBodies.last
    }

    func apiCalls() -> [[String: Any]] {
        lock.lock()
        defer { lock.unlock() }
        return apiCallBodies
    }

    /// The api-call to an address containing `url`. Google plan and usage
    /// requests run side by side, so their order is not fixed.
    func apiCall(to url: String) -> [String: Any]? {
        apiCalls().first { ($0["url"] as? String)?.contains(url) == true }
    }

    func respond(to request: URLRequest) -> (Int, Data) {
        lock.lock()
        defer { lock.unlock() }
        let path = request.url?.path(percentEncoded: true) ?? ""
        let query = request.url?.query(percentEncoded: true).map { "?" + $0 } ?? ""
        log.append("\(request.httpMethod ?? "GET") \(request.url?.host ?? "")\(path)\(query)")
        if path.contains("/management/") {
            guard request.value(forHTTPHeaderField: "Authorization") == "Bearer mgmt-key" else {
                return (401, Data(#"{"error":"invalid management key"}"#.utf8))
            }
        }
        if let (status, body) = responses[path] { return (status, Data(body.utf8)) }
        switch path {
        case "/v8/management/credentials", "/v0/management/auth-files":
            return (200, Data("""
            {"files":[
              {"auth_index":"idx-main","type":"claude","provider":"claude","email":"Main@Example.com","disabled":false\(mainQuota.isEmpty ? "" : ",\"quota\":" + mainQuota)},
              {"auth_index":"idx-off","type":"claude","provider":"claude","email":"off@example.com","disabled":true},
              {"auth_index":"idx-codex","type":"codex","provider":"codex","email":"main@example.com","disabled":false,
               "id_token":{"chatgpt_account_id":"acct-123","plan_type":"plus"}},
              {"auth_index":"idx-codex-team","type":"codex","provider":"codex","email":"main@example.com","disabled":false,
               "id_token":{"chatgpt_account_id":"acct-team","plan_type":"team"}},
              {"auth_index":7,"type":"antigravity","provider":"antigravity","email":"ag@example.com","project_id":"proj-ag"},
              {"auth_index":"idx-gem","type":"gemini-cli","provider":"gemini-cli","email":"gem@example.com","project_id":"proj-gem"},
              {"auth_index":"idx-kimi","type":"kimi","provider":"kimi","email":"k@example.com","id_token":"not-an-object"}
            ]}
            """.utf8))
        case "/v8/management/requests/api-call", "/v0/management/api-call":
            let body = request.httpBodyStreamData() ?? request.httpBody ?? Data()
            let call = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
            apiCallBodies.append(call)
            let url = call["url"] as? String ?? ""
            var status = upstreamStatus
            let upstream: String
            if url.contains("/api/oauth/profile") {
                status = planStatus ?? status
                upstream = profileBody ?? #"{"account":{"has_claude_pro":true,"has_claude_max":false},"organization":{"organization_type":"claude_pro"}}"#
            } else if url.contains("daily-cloudcode-pa.googleapis.com/v1internal:loadCodeAssist") {
                // Antigravity: the subscription is the paid tier; the current tier still says free.
                status = planStatus ?? status
                upstream = #"{"currentTier":{"id":"free-tier","name":"Free"},"paidTier":{"id":"g1-pro-tier","name":"Google AI Pro"}}"#
            } else if url.contains("loadCodeAssist") {
                status = planStatus ?? status
                upstream = #"{"currentTier":{"id":"standard-tier"},"cloudaicompanionProject":"proj-gem"}"#
            } else if url.contains("api.anthropic.com") {
                let extended = url == ClaudeProvider.usageURL.absoluteString
                status = (extended ? extendedUsageStatus : nil) ?? claudeUsageStatus ?? status
                upstream = claudeUsageBody ?? #"{"five_hour":{"utilization":42.0}}"#
            } else if url.contains("/backend-api/subscriptions?") {
                status = codexDetailsStatus
                upstream = #"{"entitlement":{"renews_at":"2026-12-25T02:11:57+00:00","billing_period":"monthly"}}"#
            } else if url.contains("/wham/rate-limit-reset-credits") {
                status = codexDetailsStatus
                upstream = #"{"credits":[{"status":"available","expires_at":null}]}"#
            } else if url.contains("wham/usage") {
                upstream = """
                {"plan_type":"plus","rate_limit":{"allowed":true,"limit_reached":false,
                 "primary_window":{"used_percent":12,"limit_window_seconds":18000,"reset_at":1785902974},
                 "secondary_window":{"used_percent":40,"limit_window_seconds":604800,"reset_after_seconds":3600}},
                 "credits":{"has_credits":false}}
                """
            } else if url.contains("retrieveUserQuotaSummary") {
                // The first host fails, like a project that only one host serves.
                if url.contains("daily-cloudcode-pa.googleapis.com") { status = 404 }
                upstream = """
                {"groups":[
                  {"displayName":"Gemini Models","buckets":[
                    {"window":"weekly","displayName":"Weekly Limit Remaining","remainingFraction":0.5,"resetTime":"2026-11-10T00:00:00Z"},
                    {"window":"5h","displayName":"Five Hour Limit Remaining","remainingFraction":0.9,"resetTime":"2026-11-03T05:00:00Z"}]},
                  {"displayName":"Claude and GPT models","buckets":[
                    {"window":"5h","remainingFraction":"25%"}]}
                ]}
                """
            } else if url.contains("retrieveUserQuota") {
                upstream = #"{"buckets":[{"modelId":"gemini-2.5-pro","remainingFraction":0.75,"resetTime":"2026-11-04T00:00:00Z"}]}"#
            } else {
                upstream = "{}"
            }
            let wrapped: [String: Any] = ["status_code": status, "header": upstreamHeader, "body": upstream]
            return (200, try! JSONSerialization.data(withJSONObject: wrapped))
        case "/api/oauth/usage":
            directRequests.append(request)
            let extended = request.url == ClaudeProvider.usageURL
            if let claudeUsageStatus = (extended ? extendedUsageStatus : nil) ?? claudeUsageStatus, claudeUsageStatus != 200 {
                return (claudeUsageStatus, Data((claudeUsageBody ?? "{}").utf8))
            }
            return (200, Data((claudeUsageBody ?? #"{"five_hour":{"utilization":7.0}}"#).utf8))
        default:
            return (404, Data(#"{"error":"not_found"}"#.utf8))
        }
    }
}

private extension URLRequest {
    /// A management request as Allowance Bar sends it, for the mock server.
    static func management(_ path: String) -> URLRequest {
        var request = URLRequest(url: URL(string: "http://proxy.test/v0/management/\(path)")!)
        request.setValue("Bearer mgmt-key", forHTTPHeaderField: "Authorization")
        return request
    }

    /// URLSession moves bodies into a stream before URLProtocol sees them.
    func httpBodyStreamData() -> Data? {
        guard let stream = httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count > 0 else { break }
            data.append(buffer, count: count)
        }
        return data
    }
}

private final class MockCLIProxyURLProtocol: URLProtocol {
    static let server = MockCLIProxyServer()

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let (statusCode, data) = Self.server.respond(to: request)
        if let error = Self.server.transportError {
            client?.urlProtocol(self, didFailWithError: error)
            return
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: statusCode, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

final class CLIProxyTests: XCTestCase {
    private var directory: URL!
    private var session: URLSession!
    private let config = CLIProxyConfig(
        baseURL: URL(string: "http://proxy.test:8317")!,
        managementKey: "mgmt-key",
        claudeEmails: [:]
    )

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("CLIProxyTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockCLIProxyURLProtocol.self]
        session = URLSession(configuration: configuration)
        MockCLIProxyURLProtocol.server.reset()
    }

    override func tearDownWithError() throws {
        session.invalidateAndCancel()
        try? FileManager.default.removeItem(at: directory)
    }

    private func writeFile(_ name: String, _ json: String) throws -> String {
        let url = directory.appendingPathComponent(name)
        try Data(json.utf8).write(to: url)
        return url.path
    }

    private func makeProvider(
        id: String = "claude",
        expiresAt: Double,
        email: String? = "main@example.com",
        config: CLIProxyConfig?,
        cache: CLIProxyAccountCache = CLIProxyAccountCache(),
        rateLimits: ClaudeRateLimitGate = ClaudeRateLimitGate(),
        modelLimits: ClaudeModelLimitMemory = ClaudeModelLimitMemory()
    ) throws -> ClaudeProvider {
        let credentials = try writeFile(".credentials.json", """
        {"claudeAiOauth":{"accessToken":"local","refreshToken":"R0","expiresAt":\(expiresAt),"subscriptionType":"max"}}
        """)
        let accountInfo = try writeFile(".claude.json", email.map {
            #"{"oauthAccount":{"emailAddress":"\#($0)"}}"#
        } ?? "{}")
        return ClaudeProvider(
            id: id,
            credentialsPath: credentials,
            accountInfoPath: accountInfo,
            session: session,
            keychainReader: { _ in nil },
            proxyConfig: { config },
            proxyAccountCache: cache,
            proxyPlanCache: CLIProxyPlanCache(),
            rateLimits: rateLimits,
            usageRequests: ClaudeUsageRequests(),
            modelLimits: modelLimits
        )
    }

    /// A memory that saw a recent usage answer without per-model limits, so
    /// numbers from headers are complete.
    private func memoryWithoutModelLimits() async -> ClaudeModelLimitMemory {
        let memory = ClaudeModelLimitMemory()
        await memory.remember(ProviderUsage(planName: nil, windows: [], asOf: nil), email: "main@example.com")
        return memory
    }

    private static let usageWithFable = """
    {"five_hour":{"utilization":42.0},"seven_day":{"utilization":50.0},
     "limits":[{"kind":"weekly_scoped","percent":30,"scope":{"model":{"display_name":"Fable"}}}]}
    """

    func testExpiredLocalLoginUsesProxyLoginWithSameEmail() async throws {
        let provider = try makeProvider(expiresAt: 1, config: config)

        let usage = try await provider.fetch()

        XCTAssertEqual(usage.windows.map(\.usedPercent), [42])
        XCTAssertEqual(usage.planName, "Pro", "The login's profile, not the plan saved with the expired login")
        XCTAssertEqual(MockCLIProxyURLProtocol.server.requestLog(), [
            "GET proxy.test/v8/management/credentials",
            "POST proxy.test/v8/management/requests/api-call",
            "POST proxy.test/v8/management/requests/api-call",
        ])
        let urls = MockCLIProxyURLProtocol.server.apiCalls().compactMap { $0["url"] as? String }
        XCTAssertEqual(urls, [ClaudeProvider.profileURL.absoluteString, ClaudeProvider.usageURL.absoluteString])
        let call = try XCTUnwrap(MockCLIProxyURLProtocol.server.lastAPICall())
        XCTAssertEqual(call["auth_index"] as? String, "idx-main")
        XCTAssertEqual(call["url"] as? String, "https://api.anthropic.com/api/oauth/usage?cedar_ember=1")
        let header = try XCTUnwrap(call["header"] as? [String: String])
        XCTAssertEqual(header["Authorization"], "Bearer $TOKEN$", "The token must stay on the proxy")
        XCTAssertEqual(header["anthropic-beta"], ClaudeProvider.betaHeader)
    }

    func testLocalAccountReusesItsProxyAnswerUntilAnExplicitRefresh() async throws {
        let provider = try makeProvider(expiresAt: 1, config: config)

        _ = try await provider.fetch()
        _ = try await provider.fetch()
        XCTAssertEqual(MockCLIProxyURLProtocol.server.apiCalls().count, 2, "One plan and one usage request in two minutes")

        let usage = try await provider.fetch(forceRefresh: true)
        XCTAssertEqual(MockCLIProxyURLProtocol.server.apiCalls().count, 3, "Refresh asks for the usage again")
        XCTAssertEqual(usage.windows.map(\.usedPercent), [42])
    }

    func testValidLocalLoginWithoutProxyNumbersAsksAnthropicDirectly() async throws {
        let expiresAt = Date().addingTimeInterval(3_600).timeIntervalSince1970 * 1_000
        let provider = try makeProvider(expiresAt: expiresAt, config: config)

        let usage = try await provider.fetch()

        XCTAssertEqual(usage.windows.map(\.usedPercent), [7])
        XCTAssertEqual(MockCLIProxyURLProtocol.server.requestLog(), [
            "GET proxy.test/v8/management/credentials",
            "GET api.anthropic.com/api/oauth/usage?cedar_ember=1",
        ])
    }

    // MARK: - Numbers the proxy already has

    /// `quota` as CLIProxyAPI lists it: microseconds and a UTC offset.
    private func quotaJSON(observedAgo: TimeInterval, now: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: -6 * 3600)
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ss.SSSSSSxxxxx"
        let observed = formatter.string(from: now.addingTimeInterval(-observedAgo))
        let fiveHourReset = Int(now.addingTimeInterval(3_600).timeIntervalSince1970)
        let weekReset = Int(now.addingTimeInterval(86_400).timeIntervalSince1970)
        return """
        {"observed_at":"\(observed)","signals":{
          "Anthropic-Ratelimit-Unified-5h-Reset":"\(fiveHourReset)",
          "Anthropic-Ratelimit-Unified-5h-Status":"allowed",
          "Anthropic-Ratelimit-Unified-5h-Utilization":"0.56",
          "Anthropic-Ratelimit-Unified-7d-Reset":"\(weekReset)",
          "Anthropic-Ratelimit-Unified-7d-Status":"allowed_warning",
          "Anthropic-Ratelimit-Unified-7d-Utilization":"0.77"}}
        """
    }

    func testLoginListCarriesTheLimitsTheProxySaw() throws {
        MockCLIProxyURLProtocol.server.mainQuota = quotaJSON(observedAgo: 60)
        let data = MockCLIProxyURLProtocol.server.respond(to: URLRequest.management("auth-files")).1

        let logins = try CLIProxyClient.parseLogins(data)

        let quota = try XCTUnwrap(logins.first { $0.authIndex == "idx-main" }?.claudeQuota)
        XCTAssertEqual(quota.fiveHour?.usedPercent ?? 0, 56, accuracy: 0.001)
        XCTAssertEqual(quota.sevenDay?.usedPercent ?? 0, 77, accuracy: 0.001)
        XCTAssertTrue(quota.isFresh())
        XCTAssertNil(logins.first { $0.authIndex == "idx-off" }?.claudeQuota, "No message, no numbers")
    }

    func testProxyRowUsesRecentProxyNumbersWithoutAskingForUsage() async throws {
        MockCLIProxyURLProtocol.server.mainQuota = quotaJSON(observedAgo: 60)
        var row = proxyRow(CLIProxyLoginKey(kind: .claude, email: "main@example.com"))
        row.modelLimits = await memoryWithoutModelLimits()

        let usage = try await row.fetch()

        XCTAssertEqual(usage.windows.map { $0.usedPercent.rounded() }, [77, 56])
        XCTAssertEqual(usage.planName, "Pro")
        XCTAssertEqual(usage.asOf?.timeIntervalSinceNow ?? 0, -60, accuracy: 5, "The row shows when the proxy saw them")
        let urls = MockCLIProxyURLProtocol.server.apiCalls().compactMap { $0["url"] as? String }
        XCTAssertEqual(urls, [ClaudeProvider.profileURL.absoluteString], "Only the plan, never the usage endpoint")
    }

    func testProxyRowAsksAnthropicWhenTheProxyNumbersAreOld() async throws {
        MockCLIProxyURLProtocol.server.mainQuota = quotaJSON(observedAgo: ClaudeProxyQuota.maxAge + 60)

        let usage = try await proxyRow(CLIProxyLoginKey(kind: .claude, email: "main@example.com")).fetch()

        XCTAssertEqual(usage.windows.map(\.usedPercent), [42])
        XCTAssertNotNil(MockCLIProxyURLProtocol.server.apiCall(to: ClaudeProvider.usageURL.absoluteString))
    }

    func testLocalAccountUsesRecentProxyNumbersBeforeItsOwnLogin() async throws {
        MockCLIProxyURLProtocol.server.mainQuota = quotaJSON(observedAgo: 60)
        let expiresAt = Date().addingTimeInterval(3_600).timeIntervalSince1970 * 1_000
        let provider = try makeProvider(expiresAt: expiresAt, config: config, modelLimits: await memoryWithoutModelLimits())

        let usage = try await provider.fetch()

        XCTAssertEqual(usage.windows.map { $0.usedPercent.rounded() }, [77, 56])
        XCTAssertEqual(usage.planName, "Max", "Same account: Claude Code's saved plan")
        XCTAssertEqual(usage.accountEmail, "Main@Example.com")
        XCTAssertEqual(MockCLIProxyURLProtocol.server.requestLog(), ["GET proxy.test/v8/management/credentials"])
    }

    func testProxyRowAddsTheRememberedFableLimitToProxyNumbers() async throws {
        // Headers from another model's reply have no Fable limit: the first
        // refresh asks Anthropic, later ones add its Fable limit.
        MockCLIProxyURLProtocol.server.mainQuota = quotaJSON(observedAgo: 60)
        MockCLIProxyURLProtocol.server.claudeUsageBody = Self.usageWithFable
        let row = proxyRow(CLIProxyLoginKey(kind: .claude, email: "main@example.com"))

        let first = try await row.fetch(forceRefresh: true)
        let second = try await row.fetch(forceRefresh: true)

        XCTAssertEqual(first.windows.map(\.shortLabel), ["Week", "5h", "Fable"])
        XCTAssertEqual(first.windows.map(\.usedPercent), [50, 42, 30])
        XCTAssertEqual(second.windows.map(\.shortLabel), ["Week", "5h", "Fable"])
        XCTAssertEqual(second.windows.map { $0.usedPercent.rounded() }, [77, 56, 30], "Headers, then the remembered Fable limit")
        let usageCalls = MockCLIProxyURLProtocol.server.apiCalls().filter { ($0["url"] as? String) == ClaudeProvider.usageURL.absoluteString }
        XCTAssertEqual(usageCalls.count, 1)
    }

    func testLocalAccountAddsTheRememberedFableLimitToProxyNumbers() async throws {
        MockCLIProxyURLProtocol.server.mainQuota = quotaJSON(observedAgo: 60)
        MockCLIProxyURLProtocol.server.claudeUsageBody = Self.usageWithFable
        let expiresAt = Date().addingTimeInterval(3_600).timeIntervalSince1970 * 1_000
        let provider = try makeProvider(expiresAt: expiresAt, config: config)

        let first = try await provider.fetch()
        let second = try await provider.fetch()

        XCTAssertEqual(first.windows.map(\.usedPercent), [50, 42, 30], "This Mac's login answers first")
        XCTAssertEqual(second.windows.map { $0.usedPercent.rounded() }, [77, 56, 30])
        XCTAssertEqual(MockCLIProxyURLProtocol.server.requestLog().filter { $0.contains("oauth/usage") }.count, 1)
    }

    func testHeaderFableTakesTheEndpointsNameAndOldMemoryAsksAgain() async throws {
        let memory = ClaudeModelLimitMemory()
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let fable5 = ClaudeProvider.modelWeeklyWindow(model: "Fable 5", usedPercent: 30, resetsAt: start.addingTimeInterval(86_400))
        await memory.remember(ProviderUsage(planName: nil, windows: [fable5], asOf: start), email: "Main@Example.com", now: start)
        let quota = try XCTUnwrap(ClaudeProxyQuota(
            signals: [
                "anthropic-ratelimit-unified-7d-utilization": "0.5",
                "anthropic-ratelimit-unified-7d_oi-utilization": "0.4",
            ],
            observedAt: "2027-01-15T02:00:00Z"
        ))

        let fresh = await memory.complete(quota, plan: nil, email: "main@example.com", now: start.addingTimeInterval(60))
        let old = await memory.complete(quota, plan: nil, email: "main@example.com", now: start.addingTimeInterval(ClaudeModelLimitMemory.maxAge + 1))

        XCTAssertEqual(fresh.usage.windows.map(\.shortLabel), ["Week", "Fable 5"], "One Fable row, from the headers")
        XCTAssertEqual(fresh.usage.windows.last?.usedPercent ?? 0, 40, accuracy: 0.001)
        XCTAssertTrue(fresh.isComplete)
        XCTAssertFalse(old.isComplete, "Old per-model limits ask the usage endpoint again, also with Fable's headers")
    }

    func testFailedRequestsDateOldRememberedLimitsBack() async throws {
        let memory = ClaudeModelLimitMemory()
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let fable = ClaudeProvider.modelWeeklyWindow(model: "Fable", usedPercent: 30, resetsAt: start.addingTimeInterval(3 * 86_400))
        await memory.remember(ProviderUsage(planName: nil, windows: [fable], asOf: start), email: "main@example.com", now: start)
        let later = start.addingTimeInterval(2 * 3600)
        await memory.attempted(email: "main@example.com", now: later)
        // Seen by the proxy just before `later + 60 s`.
        let observed = "2027-01-15T10:00:30Z"
        let quota = try XCTUnwrap(ClaudeProxyQuota(
            signals: ["anthropic-ratelimit-unified-7d-utilization": "0.5"],
            observedAt: observed
        ))

        let numbers = await memory.complete(quota, plan: nil, email: "main@example.com", now: later.addingTimeInterval(60))

        XCTAssertTrue(numbers.isComplete, "The failed request waits 15 minutes")
        XCTAssertEqual(numbers.usage.windows.map(\.shortLabel), ["Week", "Fable"])
        XCTAssertEqual(numbers.usage.asOf, start, "Two-hour-old Fable numbers aren't shown as current")
    }

    func testLocalAccountRemembersUnderTheProxyLoginsEmail() async throws {
        // Claude Code's file names another email than the chosen proxy login.
        MockCLIProxyURLProtocol.server.mainQuota = quotaJSON(observedAgo: 60)
        let expiresAt = Date().addingTimeInterval(3_600).timeIntervalSince1970 * 1_000
        let provider = try makeProvider(expiresAt: expiresAt, email: "other@example.com", config: CLIProxyConfig(
            baseURL: config.baseURL,
            managementKey: config.managementKey,
            claudeEmails: ["claude": "main@example.com"]
        ))

        let first = try await provider.fetch()
        let second = try await provider.fetch()

        XCTAssertEqual(MockCLIProxyURLProtocol.server.requestLog().filter { $0.contains("oauth/usage") }.count, 1)
        XCTAssertEqual(first.accountEmail, second.accountEmail, "Its proxy row stays hidden after each usage request")
        XCTAssertEqual(first.accountEmail?.lowercased(), "main@example.com")
    }

    func testFailedUsageRequestKeepsProxyNumbersAndWaitsBeforeTheNext() async throws {
        MockCLIProxyURLProtocol.server.mainQuota = quotaJSON(observedAgo: 60)
        MockCLIProxyURLProtocol.server.claudeUsageStatus = 500
        let row = proxyRow(CLIProxyLoginKey(kind: .claude, email: "main@example.com"))

        let first = try await row.fetch(forceRefresh: true)
        let second = try await row.fetch(forceRefresh: true)

        XCTAssertEqual(first.windows.map { $0.usedPercent.rounded() }, [77, 56])
        XCTAssertEqual(second.windows.map { $0.usedPercent.rounded() }, [77, 56])
        let usageCalls = MockCLIProxyURLProtocol.server.apiCalls().filter { ($0["url"] as? String) == ClaudeProvider.usageURL.absoluteString }
        XCTAssertEqual(usageCalls.count, 1, "The second refresh doesn't ask again")
    }

    func testRateLimitedAccountStillShowsRecentProxyNumbers() async throws {
        MockCLIProxyURLProtocol.server.mainQuota = quotaJSON(observedAgo: 60)
        let rateLimits = ClaudeRateLimitGate()
        _ = await rateLimits.limited(ClaudeRateLimitGate.key(email: "main@example.com", fallback: ""), retryAfter: 600)
        let provider = try makeProvider(expiresAt: 1, config: config, rateLimits: rateLimits)

        let usage = try await provider.fetch()

        XCTAssertEqual(usage.windows.map { $0.usedPercent.rounded() }, [77, 56])
    }

    func testProxyNumbersMapLikeTheUsageEndpoint() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let quota = try XCTUnwrap(ClaudeProxyQuota(
            signals: [
                "anthropic-ratelimit-unified-5h-utilization": "0.3",
                "anthropic-ratelimit-unified-5h-reset": "\(Int(now.timeIntervalSince1970) - 10)",
                "ANTHROPIC-RATELIMIT-UNIFIED-7D-STATUS": "rejected",
                "anthropic-ratelimit-unified-7d-utilization": "0.98",
                "anthropic-ratelimit-unified-7d-reset": "\(Int(now.timeIntervalSince1970) + 3_600)",
            ],
            observedAt: "2027-01-15T02:00:00Z"
        ))

        let usage = quota.usage(plan: "pro", now: now)

        XCTAssertEqual(usage.windows.map(\.usedPercent), [100, 0], "A passed reset empties the window; rejected is full")
        XCTAssertEqual(usage.windows.map(\.resetsAt), [now.addingTimeInterval(3_600), nil])
        XCTAssertEqual(usage.planName, "Pro")
        XCTAssertNil(ClaudeProxyQuota(signals: [:], observedAt: "2027-01-15T02:00:00Z"), "No headers yet")
        XCTAssertNil(ClaudeProxyQuota(signals: ["anthropic-ratelimit-unified-5h-utilization": "0.3"], observedAt: nil))
        XCTAssertNotNil(ClaudeProxyQuota.date(fromISO8601: "2026-11-13T12:27:21.145256-06:00"))
        XCTAssertNotNil(ClaudeProxyQuota.date(fromISO8601: "2026-11-13T12:27:21.1452567-06:00"))
    }

    func testProxyNumbersIncludeFablesWeeklyLimit() throws {
        // Claude Code reads Fable's weekly limit from the `7d_oi` headers
        // ("seven_day_overage_included", its "Fable limit").
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let reset = Int(now.timeIntervalSince1970) + 86_400
        let quota = try XCTUnwrap(ClaudeProxyQuota(
            signals: [
                "Anthropic-Ratelimit-Unified-5h-Utilization": "0.18",
                "Anthropic-Ratelimit-Unified-7d-Utilization": "0.44",
                "Anthropic-Ratelimit-Unified-7d_oi-Utilization": "0.91",
                "Anthropic-Ratelimit-Unified-7d_oi-Reset": "\(reset)",
                "Anthropic-Ratelimit-Unified-7d_oi-Status": "allowed_warning",
            ],
            observedAt: "2027-01-15T02:00:00Z"
        ))

        let usage = quota.usage(plan: "pro", now: now)

        XCTAssertEqual(usage.windows.map(\.label), ["Weekly limit", "5h limit", "Weekly (Fable)"])
        XCTAssertEqual(usage.windows.map(\.shortLabel), ["Week", "5h", "Fable"])
        XCTAssertEqual(usage.windows[2].usedPercent, 91, accuracy: 0.001)
        XCTAssertEqual(usage.windows[2].resetsAt, Date(timeIntervalSince1970: TimeInterval(reset)))

        let rejected = try XCTUnwrap(ClaudeProxyQuota(
            signals: [
                "anthropic-ratelimit-unified-7d-utilization": "0.5",
                "anthropic-ratelimit-unified-7d_oi-status": "rejected",
            ],
            observedAt: "2027-01-15T02:00:00Z"
        ))
        XCTAssertEqual(rejected.usage(plan: nil, now: now).windows.last?.usedPercent, 100)
        XCTAssertNil(
            ClaudeProxyQuota(signals: ["anthropic-ratelimit-unified-7d_oi-utilization": "0.2"], observedAt: "2027-01-15T02:00:00Z"),
            "Fable's limit alone is not enough to replace the usage request"
        )
    }

    func testSlowProxyDoesNotHoldUpALocalAccount() async {
        let start = Date()
        let value = await Deadline.value(within: 0.1) { () async -> Int? in
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            return 1
        }
        XCTAssertNil(value)
        XCTAssertLessThan(Date().timeIntervalSince(start), 2)
        let quick = await Deadline.value(within: 5) { () async -> Int? in 2 }
        XCTAssertEqual(quick, 2)
    }

    func testChosenProxyLoginOverridesEmailMatch() async throws {
        var chosen = config
        chosen.claudeEmails = ["claude": "off@example.com"]
        let provider = try makeProvider(expiresAt: 1, config: chosen)

        do {
            _ = try await provider.fetch()
            XCTFail("A turned-off proxy login must not be used")
        } catch let error as CLIProxyError {
            XCTAssertEqual(error, .loginDisabled)
        }
    }

    func testExtraAccountWithoutEmailDoesNotGuessALogin() async throws {
        let provider = try makeProvider(id: "claude:\(UUID().uuidString)", expiresAt: 1, email: nil, config: config)

        do {
            _ = try await provider.fetch()
            XCTFail("Without an email the extra account has no proxy login")
        } catch let error as CLIProxyError {
            XCTAssertEqual(error, .loginNotFound)
        }
    }

    func testRemoteManagementDisabledIsExplained() async throws {
        MockCLIProxyURLProtocol.server.responses["/v8/management/credentials"] = (403, #"{"error":"remote management disabled"}"#)
        let provider = try makeProvider(expiresAt: 1, config: config)

        do {
            _ = try await provider.fetch()
            XCTFail("A refused management request should fail")
        } catch let error as CLIProxyError {
            XCTAssertEqual(error, .remoteManagementDisabled)
        }
    }

    func testSignedOutProxyLoginIsReported() async throws {
        MockCLIProxyURLProtocol.server.upstreamStatus = 401
        let provider = try makeProvider(expiresAt: 1, config: config)

        do {
            _ = try await provider.fetch()
            XCTFail("Anthropic rejecting the proxy's token should fail")
        } catch let error as CLIProxyError {
            XCTAssertEqual(error, .loginSignedOut)
        }
    }

    func testWithoutProxyTheExpiredLoginStillAsksForClaudeCode() async throws {
        let provider = try makeProvider(expiresAt: 1, config: nil)

        do {
            _ = try await provider.fetch()
            XCTFail("Expected refreshRequired")
        } catch let error as ClaudeError {
            guard case .refreshRequired = error else { return XCTFail("Unexpected error: \(error)") }
        }
        XCTAssertEqual(MockCLIProxyURLProtocol.server.requestLog(), [])
    }

    func testProxyAccountMatching() {
        let accounts = [
            CLIProxyClient.Account(authIndex: "a", email: "one@example.com", disabled: true),
            CLIProxyClient.Account(authIndex: "b", email: "ONE@example.com", disabled: false),
        ]
        XCTAssertEqual(ClaudeProvider.proxyAccount(in: accounts, email: "one@EXAMPLE.com", isDefaultAccount: false)?.authIndex, "b")
        XCTAssertNil(ClaudeProvider.proxyAccount(in: accounts, email: "two@example.com", isDefaultAccount: true))
        XCTAssertNil(ClaudeProvider.proxyAccount(in: accounts, email: nil, isDefaultAccount: true))
        let single = [accounts[1]]
        XCTAssertEqual(ClaudeProvider.proxyAccount(in: single, email: nil, isDefaultAccount: true)?.authIndex, "b")
        XCTAssertNil(ClaudeProvider.proxyAccount(in: single, email: nil, isDefaultAccount: false))
    }

    func testServerAddressNormalization() {
        XCTAssertEqual(CLIProxyConfig.normalizedURL("")?.absoluteString, "http://127.0.0.1:8317")
        XCTAssertEqual(CLIProxyConfig.normalizedURL("mini.tailnet.ts.net:8317/")?.absoluteString, "http://mini.tailnet.ts.net:8317")
        XCTAssertEqual(CLIProxyConfig.normalizedURL("http://[::1]:8317")?.absoluteString, "http://[::1]:8317")
        XCTAssertEqual(CLIProxyConfig.normalizedURL(" https://proxy.example.com ")?.absoluteString, "https://proxy.example.com")
        XCTAssertNil(CLIProxyConfig.normalizedURL("ftp://proxy.example.com"))
    }

    func testPlainHTTPToOtherHostsIsRefusedSoTheKeyIsNeverSentInClearText() {
        XCTAssertNil(CLIProxyConfig.normalizedURL("proxy.example.com:8317"))
        XCTAssertNil(CLIProxyConfig.normalizedURL("http://192.168.1.20:8317"))
        XCTAssertNil(CLIProxyConfig.normalizedURL("http://100.101.2.3:8317"), "ISPs share 100.64.0.0/10 too")
        XCTAssertNil(CLIProxyConfig.normalizedURL("http://100.64.0.1.nip.io:8317"))
        XCTAssertNil(CLIProxyConfig.normalizedURL("http://mini.ts.net.example.com"))
    }

    func testProxyWithoutAKeyIsExplained() {
        XCTAssertEqual(CLIProxyError.from(statusCode: 403, message: "remote management key not set"), .keyNotSet)
        XCTAssertEqual(
            CLIProxyError.from(statusCode: 403, message: "IP banned due to too many failed attempts. Try again in 29m"),
            .tooManyAttempts
        )
    }

    func testRejectedKeyStopsFurtherProxyCallsUntilItChanges() async throws {
        let cache = CLIProxyAccountCache()
        var wrongKey = config
        wrongKey.managementKey = "wrong"
        let provider = try makeProvider(expiresAt: 1, config: wrongKey, cache: cache)

        for _ in 0..<3 {
            do {
                _ = try await provider.fetch()
                XCTFail("A wrong key should fail")
            } catch let error as CLIProxyError {
                XCTAssertEqual(error, .invalidKey)
            }
        }
        XCTAssertEqual(MockCLIProxyURLProtocol.server.requestLog().count, 1, "Only one failed key check reaches the proxy")

        let fixed = try makeProvider(expiresAt: 1, config: config, cache: cache)
        _ = try await fixed.fetch()
        XCTAssertEqual(MockCLIProxyURLProtocol.server.requestLog().count, 4, "The login list, its plan and its usage")
    }

    func testBanIsWaitedOutBeforeTryingAgain() async throws {
        let cache = CLIProxyAccountCache()
        let start = Date()
        let account = CLIProxyClient.Account(authIndex: "a", email: "a@example.com", disabled: false)
        _ = try? await cache.accounts(for: config, now: start) { throw CLIProxyError.tooManyAttempts }

        for offset in [60, CLIProxyAccountCache.banWait - 1] {
            do {
                _ = try await cache.accounts(for: config, now: start.addingTimeInterval(offset)) { [account] }
                XCTFail("The proxy must not be asked during its ban")
            } catch let error as CLIProxyError {
                XCTAssertEqual(error, .tooManyAttempts)
            }
        }
        let accounts = try await cache.accounts(for: config, now: start.addingTimeInterval(CLIProxyAccountCache.banWait + 1)) {
            [account]
        }
        XCTAssertEqual(accounts, [account])
    }

    func testAccountsShareOneLoginList() async throws {
        let cache = CLIProxyAccountCache()
        let main = try makeProvider(expiresAt: 1, config: config, cache: cache)
        var chosen = config
        chosen.claudeEmails = ["claude:extra": "main@example.com"]
        let extra = try makeProvider(id: "claude:extra", expiresAt: 1, config: chosen, cache: cache)

        _ = try await main.fetch()
        _ = try await extra.fetch()

        let lists = MockCLIProxyURLProtocol.server.requestLog().filter { $0.hasSuffix("/credentials") }
        XCTAssertEqual(lists.count, 1)
    }

    func testPlanComesFromTheProxyLoginWhenItIsAnotherAccount() async throws {
        var chosen = config
        chosen.claudeEmails = ["claude": "main@example.com"]
        let provider = try makeProvider(expiresAt: 1, email: "other@example.com", config: chosen)

        let usage = try await provider.fetch()

        XCTAssertEqual(usage.planName, "Pro", "Not the local login's Max plan")
        let call = try XCTUnwrap(MockCLIProxyURLProtocol.server.apiCall(to: ClaudeProvider.profileURL.absoluteString))
        XCTAssertEqual(call["auth_index"] as? String, "idx-main")
    }

    func testConfigNeedsAManagementKey() {
        let defaults = UserDefaults(suiteName: "CLIProxyTests-\(UUID().uuidString)")!
        XCTAssertNil(CLIProxyConfig.current(defaults: defaults, managementKey: { nil }))
        defaults.set(["claude": "main@example.com"], forKey: CLIProxyConfig.claudeEmailsDefaultsKey)
        let config = CLIProxyConfig.current(defaults: defaults, managementKey: { "k" })
        XCTAssertEqual(config?.baseURL.absoluteString, CLIProxyConfig.defaultURL)
        XCTAssertEqual(config?.claudeEmails, ["claude": "main@example.com"])
    }
    // MARK: - Every proxy login as its own row

    private func proxyRow(_ login: CLIProxyLoginKey, cache: CLIProxyAccountCache = CLIProxyAccountCache()) -> CLIProxyAccountProvider {
        var provider = CLIProxyAccountProvider(login: login)
        provider.session = session
        let config = config
        provider.proxyConfig = { config }
        provider.accountCache = cache
        provider.usageCache = CLIProxyUsageCache()
        provider.planCache = CLIProxyPlanCache()
        provider.claudeRateLimits = ClaudeRateLimitGate()
        provider.claudeUsageRequests = ClaudeUsageRequests()
        provider.modelLimits = ClaudeModelLimitMemory()
        return provider
    }

    func testClaudePlanIsAskedBeforeItsUsageNotNextToIt() async throws {
        _ = try await proxyRow(CLIProxyLoginKey(kind: .claude, email: "main@example.com")).fetch()

        let urls = MockCLIProxyURLProtocol.server.apiCalls().compactMap { $0["url"] as? String }
        XCTAssertEqual(urls, [ClaudeProvider.profileURL.absoluteString, ClaudeProvider.usageURL.absoluteString])
    }

    // MARK: - Claude accounts without a paid plan

    /// A canceled Pro: both flags false, the organization now `claude_free`.
    private static let freeProfile = """
    {"account":{"has_claude_pro":false,"has_claude_max":false},
     "organization":{"organization_type":"claude_free","subscription_status":"canceled"}}
    """

    /// Anthropic's refusal of a free account's usage request.
    private static let refusal = """
    {"type":"error","error":{"type":"permission_error","message":"OAuth authentication is currently not allowed for this organization."}}
    """

    func testFreeProxyLoginShowsANoteWithoutAskingForUsage() async throws {
        MockCLIProxyURLProtocol.server.profileBody = Self.freeProfile
        let row = proxyRow(CLIProxyLoginKey(kind: .claude, email: "main@example.com"))

        for force in [false, true] {
            let usage = try await row.fetch(forceRefresh: force)
            XCTAssertEqual(usage.planName, "Free")
            XCTAssertEqual(usage.windows, [])
            XCTAssertEqual(usage.note, L("Anthropic doesn't share Claude Code limits for free accounts"))
            XCTAssertEqual(usage.menuSummary(direction: .remaining), "–", "Nothing to show, and nothing wrong")
        }
        let urls = MockCLIProxyURLProtocol.server.apiCalls().compactMap { $0["url"] as? String }
        XCTAssertEqual(
            urls,
            [ClaudeProvider.profileURL.absoluteString, ClaudeProvider.profileURL.absoluteString],
            "The profile (again on Refresh), never the usage endpoint"
        )
    }

    func testExpiredLoginSavedAsMaxIsFreeWhenItsProfileSaysSo() async throws {
        MockCLIProxyURLProtocol.server.profileBody = Self.freeProfile
        let provider = try makeProvider(expiresAt: 1, config: config)

        let usage = try await provider.fetch()

        XCTAssertEqual(usage.planName, "Free", "Not the Max plan saved with the expired login")
        XCTAssertNotNil(usage.note)
        XCTAssertEqual(usage.accountEmail, "Main@Example.com", "So the duplicate proxy row stays hidden")
        XCTAssertNil(MockCLIProxyURLProtocol.server.apiCall(to: ClaudeProvider.usageURL.absoluteString))
    }

    func testRefusedUsageWaitsSixHoursThroughTheProxy() async throws {
        MockCLIProxyURLProtocol.server.claudeUsageStatus = 403
        MockCLIProxyURLProtocol.server.claudeUsageBody = Self.refusal
        let row = proxyRow(CLIProxyLoginKey(kind: .claude, email: "main@example.com"))
        let start = Date()

        for force in [false, true] {
            do {
                _ = try await row.fetch(forceRefresh: force)
                XCTFail("A refused login has no usage")
            } catch ClaudeError.usageUnavailable(let retryAt) {
                XCTAssertEqual(retryAt.timeIntervalSince(start), ClaudeRateLimitGate.unavailableWait, accuracy: 5)
            }
        }
        let usageCalls = MockCLIProxyURLProtocol.server.apiCalls().filter {
            ($0["url"] as? String) == ClaudeProvider.usageURL.absoluteString
        }
        XCTAssertEqual(usageCalls.count, 1, "Refresh waits too")
    }

    func testRefusedUsageWaitsSixHoursWithThisMacsLogin() async throws {
        MockCLIProxyURLProtocol.server.claudeUsageStatus = 403
        MockCLIProxyURLProtocol.server.claudeUsageBody = Self.refusal
        let provider = try makeProvider(expiresAt: Date().timeIntervalSince1970 * 1000 + 3_600_000, config: nil)

        for _ in 0..<2 {
            do {
                _ = try await provider.fetch()
                XCTFail("A refused login has no usage")
            } catch ClaudeError.usageUnavailable {}
        }
        XCTAssertEqual(MockCLIProxyURLProtocol.server.requestLog(), ["GET api.anthropic.com/api/oauth/usage?cedar_ember=1"])
    }

    func testExtendedUsageRetriesPlainWithTheLegacyUserAgentLocallyAndThroughProxy() async throws {
        let mock = MockCLIProxyURLProtocol.server
        for code in [400, 403] {
            mock.reset()
            mock.extendedUsageStatus = code
            let local = try makeProvider(expiresAt: Date().addingTimeInterval(3600).timeIntervalSince1970 * 1000,
                                         config: nil)
            let localUsage = try await local.fetch()
            XCTAssertEqual(localUsage.windows.first?.usedPercent, 7)
            let urls = [ClaudeProvider.usageURL, ClaudeProvider.plainUsageURL]
            let version = ClaudeProvider.detectedCLIVersion
            let agents = ["claude-cli/\(version) (external, cli)", "claude-code/\(version)"]
            XCTAssertEqual(mock.directRequests.compactMap(\.url), urls)
            XCTAssertEqual(mock.directRequests.compactMap { $0.value(forHTTPHeaderField: "User-Agent") }, agents)

            let proxy = proxyRow(CLIProxyLoginKey(kind: .claude, email: "main@example.com"))
            let proxyUsage = try await proxy.fetch()
            XCTAssertEqual(proxyUsage.windows.first?.usedPercent, 42)
            let calls = mock.apiCalls().filter { ($0["url"] as? String)?.contains("/oauth/usage") == true }
            XCTAssertEqual(calls.compactMap { $0["url"] as? String }, urls.map(\.absoluteString))
            XCTAssertEqual(calls.compactMap { ($0["header"] as? [String: String])?["User-Agent"] }, agents)
        }
        for code in [400, 403] {
            XCTAssertFalse(ClaudeProvider.retryPlainUsage(status: code, body: Data("missing user:profile".utf8)))
            XCTAssertFalse(ClaudeProvider.retryPlainUsage(status: code, body: Data(Self.refusal.utf8)))
        }
        XCTAssertFalse(ClaudeProvider.retryPlainUsage(status: 429, body: Data()))
    }

    func testOtherForbiddenAnswersDoNotWait() async throws {
        MockCLIProxyURLProtocol.server.claudeUsageStatus = 403
        MockCLIProxyURLProtocol.server.claudeUsageBody = "<html>Forbidden</html>"
        let provider = try makeProvider(expiresAt: Date().timeIntervalSince1970 * 1000 + 3_600_000, config: nil)

        for _ in 0..<2 {
            do {
                _ = try await provider.fetch()
                XCTFail("Expected an error")
            } catch ClaudeError.httpStatus(let code) {
                XCTAssertEqual(code, 403)
            }
        }
        XCTAssertEqual(MockCLIProxyURLProtocol.server.requestLog().count, 4, "Each refresh tries the extended and plain endpoints")
    }

    func testAnAccountsRowsShareOneUsageRequest() async throws {
        let requests = ClaudeUsageRequests()
        var local = try makeProvider(expiresAt: 1, config: config)
        local.usageRequests = requests
        var row = proxyRow(CLIProxyLoginKey(kind: .claude, email: "main@example.com"))
        row.claudeUsageRequests = requests
        row.planCache = local.proxyPlanCache
        row.claudeRateLimits = local.rateLimits

        let (localRow, proxyRow) = (local, row)
        async let fromLocal = localRow.fetch()
        async let fromRow = proxyRow.fetch()
        let (localUsage, rowUsage) = try await (fromLocal, fromRow)

        XCTAssertEqual(localUsage.windows.map(\.usedPercent), [42])
        XCTAssertEqual(rowUsage.windows.map(\.usedPercent), [42])
        let urls = MockCLIProxyURLProtocol.server.apiCalls().compactMap { $0["url"] as? String }
        XCTAssertEqual(urls.filter { $0 == ClaudeProvider.usageURL.absoluteString }.count, 1, "One request for both rows")
        XCTAssertEqual(urls.filter { $0 == ClaudeProvider.profileURL.absoluteString }.count, 1, "One plan request too")
    }

    func testRecentProxyNumbersBeatAFreePlan() async throws {
        MockCLIProxyURLProtocol.server.profileBody = Self.freeProfile
        MockCLIProxyURLProtocol.server.mainQuota = quotaJSON(observedAgo: 60)
        var row = proxyRow(CLIProxyLoginKey(kind: .claude, email: "main@example.com"))
        row.modelLimits = await memoryWithoutModelLimits()

        let usage = try await row.fetch()

        XCTAssertEqual(usage.windows.map { $0.usedPercent.rounded() }, [77, 56], "Messages went through, so it isn't free")
        XCTAssertNil(usage.note)
    }

    func testRefreshRechecksAFreePlan() async throws {
        MockCLIProxyURLProtocol.server.profileBody = Self.freeProfile
        let row = proxyRow(CLIProxyLoginKey(kind: .claude, email: "main@example.com"))
        _ = try await row.fetch()

        MockCLIProxyURLProtocol.server.profileBody = nil
        let usage = try await row.fetch(forceRefresh: true)

        XCTAssertEqual(usage.planName, "Pro", "The account subscribed again")
        XCTAssertEqual(usage.windows.map(\.usedPercent), [42])
    }

    func testThisMacsOwnTokenNeverUsesAProxiedAnswer() async throws {
        let requests = ClaudeUsageRequests()
        _ = try await requests.response(for: "account|main@example.com", maxAge: 0) {
            try JSONDecoder().decode(ClaudeProvider.UsageResponse.self, from: Data(#"{"five_hour":{"utilization":99.0}}"#.utf8))
        }
        var local = try makeProvider(expiresAt: Date().timeIntervalSince1970 * 1000 + 3_600_000, config: config)
        local.usageRequests = requests

        let usage = try await local.fetch()

        XCTAssertEqual(usage.windows.map(\.usedPercent), [7], "Its own answer, so a proxy failure can't reach it either")
    }

    func testExpiredLoginWithRecentProxyNumbersIsNotShownAsFree() async throws {
        MockCLIProxyURLProtocol.server.profileBody = Self.freeProfile
        MockCLIProxyURLProtocol.server.mainQuota = quotaJSON(observedAgo: 60)
        MockCLIProxyURLProtocol.server.claudeUsageBody = Self.usageWithFable
        let provider = try makeProvider(expiresAt: 1, config: config)

        let usage = try await provider.fetch()

        XCTAssertNil(usage.note, "Messages went through, so the cached free plan is out of date")
        XCTAssertFalse(usage.windows.isEmpty)
    }

    func testFreePlanNoteKeepsTheRememberedModelLimits() async throws {
        MockCLIProxyURLProtocol.server.profileBody = Self.freeProfile
        let memory = ClaudeModelLimitMemory()
        let fable = ClaudeProvider.modelWeeklyWindow(model: "Fable", usedPercent: 30, resetsAt: nil)
        await memory.remember(ProviderUsage(planName: nil, windows: [fable], asOf: Date()), email: "main@example.com")
        let provider = try makeProvider(expiresAt: 1, config: config, modelLimits: memory)

        let usage = try await provider.fetch()

        XCTAssertNotNil(usage.note)
        let quota = try XCTUnwrap(ClaudeProxyQuota(
            signals: ["anthropic-ratelimit-unified-7d-utilization": "0.5"],
            observedAt: "2027-01-15T02:00:00Z"
        ))
        let numbers = await memory.complete(quota, plan: nil, email: "main@example.com")
        XCTAssertEqual(numbers.usage.windows.map(\.shortLabel), ["Week", "Fable"], "The Fable limit is still remembered")
    }

    func testRateLimitedClaudeLoginWaitsBeforeAskingAgain() async throws {
        MockCLIProxyURLProtocol.server.claudeUsageStatus = 429
        MockCLIProxyURLProtocol.server.upstreamHeader = ["Retry-After": ["120"]]
        let provider = proxyRow(CLIProxyLoginKey(kind: .claude, email: "main@example.com"))
        let start = Date()

        for force in [false, true] {
            do {
                _ = try await provider.fetch(forceRefresh: force)
                XCTFail("A rate-limited login has no usage")
            } catch ClaudeError.rateLimited(let retryAt?) {
                XCTAssertEqual(retryAt.timeIntervalSince(start), 120, accuracy: 5, "Follows Retry-After")
            }
        }
        let urls = MockCLIProxyURLProtocol.server.apiCalls().compactMap { $0["url"] as? String }
        XCTAssertEqual(
            urls,
            [ClaudeProvider.profileURL.absoluteString, ClaudeProvider.usageURL.absoluteString],
            "No second usage request"
        )
    }

    func testRateLimitedLocalLoginWaitsBeforeAskingAgain() async throws {
        MockCLIProxyURLProtocol.server.claudeUsageStatus = 429
        let provider = try makeProvider(expiresAt: Date().timeIntervalSince1970 * 1000 + 3_600_000, config: config)

        for _ in 0..<2 {
            do {
                _ = try await provider.fetch()
                XCTFail("A rate-limited login has no usage")
            } catch ClaudeError.rateLimited(let retryAt) {
                XCTAssertNotNil(retryAt)
            }
        }
        XCTAssertEqual(MockCLIProxyURLProtocol.server.requestLog(), [
            "GET proxy.test/v8/management/credentials",
            "GET api.anthropic.com/api/oauth/usage?cedar_ember=1",
        ], "The login list has no numbers, and Anthropic is asked once")
    }

    func testLocalRateLimitAlsoHoldsTheSameAccountsProxyRow() async throws {
        MockCLIProxyURLProtocol.server.claudeUsageStatus = 429
        let gate = ClaudeRateLimitGate()
        let local = try makeProvider(
            expiresAt: Date().timeIntervalSince1970 * 1000 + 3_600_000,
            config: config,
            rateLimits: gate
        )
        do {
            _ = try await local.fetch()
            XCTFail("A rate-limited login has no usage")
        } catch ClaudeError.rateLimited {}

        var row = proxyRow(CLIProxyLoginKey(kind: .claude, email: "main@example.com"))
        row.claudeRateLimits = gate
        do {
            _ = try await row.fetch(forceRefresh: true)
            XCTFail("The same account waits through the proxy too")
        } catch ClaudeError.rateLimited {}
        XCTAssertTrue(MockCLIProxyURLProtocol.server.apiCalls().isEmpty, "Anthropic is not asked through the proxy")
    }

    func testProxyAnswerHeadersNeverBreakTheAnswer() throws {
        for header in [#""#, #","header":null"#, #","header":{"Retry-After":"120"}"#, #","header":{"Retry-After":["120"]}"#, #","header":7"#] {
            let json = #"{"status_code":429,"body":"{}"\#(header)}"#
            let answer = try JSONDecoder().decode(CLIProxyClient.APICallResponse.self, from: Data(json.utf8))
            XCTAssertEqual(answer.statusCode, 429)
            if header.contains("120") { XCTAssertEqual(answer.retryAfter, 120) } else { XCTAssertNil(answer.retryAfter) }
        }
    }

    func testRateLimitWaitDoublesAndEndsWithAGoodAnswer() async throws {
        let gate = ClaudeRateLimitGate()
        let now = Date(timeIntervalSince1970: 1_000_000)
        var waits: [TimeInterval] = []
        var time = now
        for _ in 0..<5 {
            guard case .rateLimited(let until?) = await gate.limited("a", retryAfter: nil, now: time) else {
                return XCTFail("Expected a retry time")
            }
            waits.append(until.timeIntervalSince(time))
            time = until
        }
        XCTAssertEqual(waits, [300, 600, 1200, 1800, 1800])

        do {
            try await gate.check("a", now: time.addingTimeInterval(-1))
            XCTFail("Still waiting")
        } catch ClaudeError.rateLimited {}
        try await gate.check("a", now: time)
        try await gate.check("b", now: now)

        await gate.succeeded("a")
        guard case .rateLimited(let until?) = await gate.limited("a", retryAfter: nil, now: now) else {
            return XCTFail("Expected a retry time")
        }
        XCTAssertEqual(until.timeIntervalSince(now), 300, "A good answer resets the backoff")
    }

    func testRetryAfterReadsSecondsAndDatesWithinBounds() async {
        let now = Date(timeIntervalSince1970: 1_785_000_000)
        XCTAssertEqual(ClaudeRateLimitGate.retryAfter("90", now: now), 90)
        XCTAssertEqual(ClaudeRateLimitGate.retryAfter(now.addingTimeInterval(240).httpDate, now: now), 240)
        XCTAssertNil(ClaudeRateLimitGate.retryAfter("soon", now: now))
        XCTAssertNil(ClaudeRateLimitGate.retryAfter(nil, now: now))

        let gate = ClaudeRateLimitGate()
        for (sent, used) in [(0.0, 60.0), (90, 90), (86_400, 3600)] {
            guard case .rateLimited(let until?) = await gate.limited("k\(sent)", retryAfter: sent, now: now) else {
                return XCTFail("Expected a retry time")
            }
            XCTAssertEqual(until.timeIntervalSince(now), used)
        }
    }

    func testDiscoveryChoosesTheManagementVersionForAPICalls() async throws {
        let server = MockCLIProxyURLProtocol.server
        let client = CLIProxyClient(config: config, session: session)
        for version in [CLIProxyClient.ManagementVersion.v8, .v0] {
            server.reset()
            if version == .v0 { server.responses["/v8/management/credentials"] = (404, "not found") }
            let accounts = try await client.logins(cache: CLIProxyAccountCache())
            let account = try XCTUnwrap(accounts.first { $0.kind == .codex })
            XCTAssertTrue(accounts.allSatisfy { $0.managementVersion == version })

            _ = try await client.codexUsage(account)

            XCTAssertEqual(server.requestLog(), version == .v8 ? [
                "GET proxy.test/v8/management/credentials",
                "POST proxy.test/v8/management/requests/api-call",
            ] : [
                "GET proxy.test/v8/management/credentials",
                "GET proxy.test/v0/management/auth-files",
                "POST proxy.test/v0/management/api-call",
            ])
            XCTAssertEqual(server.lastAPICall()?["auth_index"] as? String, "idx-codex")
        }
    }

    func testDiscoveryDoesNotRetryRejectedOrMalformedResponses() async throws {
        let server = MockCLIProxyURLProtocol.server
        let client = CLIProxyClient(config: config, session: session)
        let failures: [(Int, String, CLIProxyError)] = [
            (401, "{}", .invalidKey),
            (403, "{}", .invalidKey),
            (403, #"{"error":"IP banned"}"#, .tooManyAttempts),
            (429, "{}", .tooManyAttempts),
            (500, "{}", .httpStatus(500)),
            (200, #"{"status_code":404}"#, .badResponse),
            (200, "invalid", .badResponse),
        ]
        for (status, body, expected) in failures {
            server.reset()
            server.responses["/v8/management/credentials"] = (status, body)
            do {
                _ = try await client.logins(cache: CLIProxyAccountCache())
                XCTFail("Expected \(expected)")
            } catch let error as CLIProxyError {
                XCTAssertEqual(error, expected)
            }
            XCTAssertEqual(server.requestLog(), ["GET proxy.test/v8/management/credentials"])
        }
    }

    func testDiscoveryPreservesCancellationWithoutRetrying() async throws {
        let server = MockCLIProxyURLProtocol.server
        server.transportError = URLError(.cancelled)
        do {
            _ = try await CLIProxyClient(config: config, session: session).logins(cache: CLIProxyAccountCache())
            XCTFail("Expected cancellation")
        } catch is CancellationError {}
        XCTAssertEqual(server.requestLog(), ["GET proxy.test/v8/management/credentials"])
    }

    func testAPICallDoesNotRetryOnManagementOrUpstream404() async throws {
        let server = MockCLIProxyURLProtocol.server
        let client = CLIProxyClient(config: config, session: session)
        for outer in [true, false] {
            server.reset()
            let accounts = try await client.logins(cache: CLIProxyAccountCache())
            let account = try XCTUnwrap(accounts.first { $0.kind == .codex })
            if outer {
                server.responses["/v8/management/requests/api-call"] = (404, "{}")
            } else {
                server.upstreamStatus = 404
            }
            do {
                _ = try await client.codexUsage(account)
                XCTFail("Expected HTTP 404")
            } catch let error as CLIProxyError {
                XCTAssertEqual(error, outer ? .httpStatus(404) : .upstreamStatus(404))
            }
            XCTAssertEqual(server.requestLog(), [
                "GET proxy.test/v8/management/credentials",
                "POST proxy.test/v8/management/requests/api-call",
            ])
        }
    }

    func testLoginListKeepsEverySupportedKind() async throws {
        let logins = try await CLIProxyClient(config: config, session: session).logins(cache: CLIProxyAccountCache())

        XCTAssertEqual(logins.map(\.kind), [.claude, .claude, .codex, .codex, .antigravity, .gemini], "Kimi is not supported yet")
        let codex = try XCTUnwrap(logins.first { $0.kind == .codex })
        XCTAssertEqual(codex.chatgptAccountID, "acct-123")
        XCTAssertEqual(codex.planType, "plus")
        let antigravity = try XCTUnwrap(logins.first { $0.kind == .antigravity })
        XCTAssertEqual(antigravity.authIndex, "7")
        XCTAssertEqual(antigravity.projectID, "proj-ag")
    }

    func testRowsSkipTurnedOffLoginsAndKeepStableIDs() throws {
        let accounts = [
            CLIProxyClient.Account(kind: .gemini, authIndex: "g", email: "g@example.com", disabled: false, projectID: "p"),
            CLIProxyClient.Account(kind: .codex, authIndex: "c", email: "B@example.com", disabled: false),
            CLIProxyClient.Account(kind: .codex, authIndex: "c2", email: "a@example.com", disabled: false),
            CLIProxyClient.Account(kind: .claude, authIndex: "o", email: "off@example.com", disabled: true),
            CLIProxyClient.Account(kind: .codex, authIndex: "dup", email: "b@EXAMPLE.com", disabled: false),
        ]

        let keys = CLIProxyLoginKey.keys(from: accounts)

        XCTAssertEqual(keys.map(\.email), ["a@example.com", "B@example.com", "g@example.com"])
        let id = keys[1].providerID
        XCTAssertTrue(id.hasPrefix("codex:proxy-"))
        XCTAssertEqual(ProviderAccountConfig.baseProviderID(of: id), "codex")
        XCTAssertEqual(id, CLIProxyLoginKey(kind: .codex, email: "b@example.com").providerID, "Email case must not change the id")
        XCTAssertNotEqual(
            CLIProxyLoginKey(kind: .gemini, email: "g@example.com", projectID: "p").providerID,
            CLIProxyLoginKey(kind: .gemini, email: "g@example.com", projectID: "q").providerID,
            "Each Gemini project has its own quota"
        )
        XCTAssertEqual(
            CLIProxyLoginKey(kind: .codex, email: "x@example.com", projectID: "p"),
            CLIProxyLoginKey(kind: .codex, email: "x@example.com"),
            "Only Gemini keys use the project"
        )
        XCTAssertNotEqual(
            CLIProxyLoginKey(kind: .codex, email: "x@example.com", accountID: "personal").providerID,
            CLIProxyLoginKey(kind: .codex, email: "x@example.com", accountID: "team").providerID,
            "Each ChatGPT workspace has its own limits"
        )
        XCTAssertEqual(
            CLIProxyLoginKey(kind: .codex, email: "x@example.com", accountID: "w", planType: "plus").providerID,
            CLIProxyLoginKey(kind: .codex, email: "x@example.com", accountID: "w", planType: "pro").providerID,
            "A plan change keeps the row"
        )
        XCTAssertNil(CLIProxyLoginKey(kind: .claude, email: "x@example.com", accountID: "w").accountID)
    }

    func testCodexWorkspacesWithOneEmailGetTheirOwnRows() async throws {
        let accounts = try await CLIProxyClient(config: config, session: session).logins(cache: CLIProxyAccountCache())
        let keys = CLIProxyLoginKey.keys(from: accounts).filter { $0.kind == .codex }
        XCTAssertEqual(keys.map(\.accountID), ["acct-123", "acct-team"])
        let team = try XCTUnwrap(keys.last)

        let usage = try await proxyRow(team).fetch()

        XCTAssertEqual(usage.windows.count, 2)
        let call = try XCTUnwrap(MockCLIProxyURLProtocol.server.apiCall(to: CLIProxyClient.codexUsageURL))
        XCTAssertEqual(call["auth_index"] as? String, "idx-codex-team")
        XCTAssertEqual((call["header"] as? [String: String])?["Chatgpt-Account-Id"], "acct-team")
    }

    func testCodexLoginReadsChatGPTUsageThroughTheProxy() async throws {
        let provider = proxyRow(CLIProxyLoginKey(kind: .codex, email: "MAIN@example.com"))

        let usage = try await provider.fetch()

        XCTAssertEqual(usage.windows.map(\.usedPercent), [40, 12])
        XCTAssertEqual(usage.windows.map(\.duration), [7 * 24 * 3600, 5 * 3600])
        XCTAssertNotNil(usage.windows.first?.resetsAt)
        XCTAssertEqual(usage.windows.last?.resetsAt, Date(timeIntervalSince1970: 1785902974))
        XCTAssertEqual(usage.planName, CodexPlan.displayName("plus"))
        XCTAssertEqual(usage.accountEmail, "main@example.com")
        XCTAssertEqual(usage.subscriptionRenewal?.billingPeriod, "monthly")
        XCTAssertEqual(usage.resetCreditExpirations, [nil])
        XCTAssertEqual(provider.displayName, "Codex — MAIN@example.com")
        XCTAssertEqual(provider.shortCode, "CxM")
        let call = try XCTUnwrap(MockCLIProxyURLProtocol.server.apiCall(to: CLIProxyClient.codexUsageURL))
        XCTAssertEqual(call["auth_index"] as? String, "idx-codex")
        XCTAssertEqual(call["url"] as? String, CLIProxyClient.codexUsageURL)
        let header = try XCTUnwrap(call["header"] as? [String: String])
        XCTAssertEqual(header["Authorization"], "Bearer $TOKEN$", "The token must stay on the proxy")
        XCTAssertEqual(header["Chatgpt-Account-Id"], "acct-123")
        XCTAssertNil(call["data"], "A GET sends no body")
    }

    func testProxyQuotaNumbersAcceptZeroAndOneAndRejectBooleans() throws {
        let cases: [(json: String, value: Double?)] = [("0", 0), ("1", 1), ("true", nil), ("false", nil)]
        for (json, value) in cases {
            let wham = Data("""
            {"rate_limit":{"primary_window":{"used_percent":\(json),"limit_window_seconds":18000}},
             "credits":{"has_credits":true,"unlimited":false,"balance":27339.98}}
            """.utf8)
            let codex = try CLIProxyAccountProvider.codexUsage(from: wham, fallbackPlan: nil, now: Date())
            XCTAssertEqual(codex.windows.map(\.usedPercent), value.map { [$0] } ?? [], json)
            XCTAssertEqual(codex.balance?.display, "27,339.98 credits")
            XCTAssertEqual(codex.balance?.shortDisplay, "27340 credits")

            let quota = Data("""
            {"groups":[{"displayName":"Gemini Models","buckets":[{"window":"weekly","remainingFraction":\(json)}]}]}
            """.utf8)
            let ag = try CLIProxyAccountProvider.antigravityUsage(from: quota, now: Date())
            XCTAssertEqual(ag.windows.map(\.usedPercent), value.map { [(1 - $0) * 100] } ?? [], json)
        }
    }

    func testDisabledAntigravityBucketKeepsItsGroupAndDescriptionAndCannotTriggerAlerts() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let reset = ISO8601DateFormatter().string(from: now.addingTimeInterval(9000))
        let data = Data("""
        {"groups":[{"displayName":"Gemini Models","buckets":[
          {"window":"weekly","remainingFraction":1},
          {"window":"5h","remainingFraction":0.1,"resetTime":"\(reset)","disabled":true,"description":"Weekly quota reached"}]},
          {"displayName":"Claude and GPT models","buckets":[{"window":"5h","remainingFraction":0.8},{"window":"weekly","remainingFraction":0.9}]}]}
        """.utf8)
        let usage = try CLIProxyAccountProvider.antigravityUsage(from: data, now: now)
        XCTAssertEqual(usage.windows.map(\.groupName), ["Gemini", "Gemini", "Claude & GPT", "Claude & GPT"])
        XCTAssertEqual(usage.windows.map(\.shortName), ["Week", "5h", "Week", "5h"])
        let disabled = try XCTUnwrap(usage.windows.dropFirst().first)
        XCTAssertTrue(disabled.isDisabled)
        XCTAssertTrue(disabled.tooltip(pace: nil, direction: .remaining, now: now).contains("Weekly quota reached"))
        XCTAssertNil(disabled.pace(now: now))
        XCTAssertNil(CountDirection.remaining.paceMarkerPercent(for: disabled, now: now))
        XCTAssertEqual(disabled.menuLabel(direction: .remaining, showsPace: true, now: now), "—")
        XCTAssertEqual(disabled.barPercent(direction: .remaining), 0)
        XCTAssertEqual(usage.worstWindow?.label, "Claude and GPT · 5h limit")

        let suite = "CLIProxyTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        var thresholds = ThresholdTracker(defaults: defaults)
        var pace = PaceTracker(defaults: defaults)
        XCTAssertTrue(thresholds.crossings(providerID: "antigravity", usage: usage, threshold: 85, now: now).isEmpty)
        XCTAssertTrue(pace.alerts(providerID: "antigravity", usage: usage, now: now).isEmpty)
    }

    func testCodexDetailsUseWorkspaceHeadersAndIndependentRefreshIntervals() async throws {
        let mock = MockCLIProxyURLProtocol.server
        let account = CLIProxyClient.Account(kind: .codex, authIndex: "details", email: "e@example.com",
                                             disabled: false, chatgptAccountID: "a/b &c")
        let client = CLIProxyClient(config: config, session: session)
        let renewalCache = CLIProxyLookupCache<SubscriptionRenewalInfo>()
        let creditCache = CLIProxyLookupCache<[Date?]>(maxAge: 900)
        let renewal = await client.codexRenewal(account, cache: renewalCache)
        XCTAssertEqual(renewal?.billingPeriod, "monthly")
        _ = await client.codexRenewal(account, cache: renewalCache)
        let credits = await client.codexResetCredits(account, forceRefresh: false, cache: creditCache)
        XCTAssertEqual(credits, [nil])
        _ = await client.codexResetCredits(account, forceRefresh: false, cache: creditCache)
        _ = await client.codexResetCredits(account, forceRefresh: true, cache: creditCache)
        let calls = mock.apiCalls()
        XCTAssertEqual(calls.count, 3)
        let url = try XCTUnwrap(calls[0]["url"] as? String)
        XCTAssertEqual(URLComponents(string: url)?.queryItems, [.init(name: "account_id", value: account.chatgptAccountID)])
        for call in calls {
            let headers = try XCTUnwrap(call["header"] as? [String: String])
            XCTAssertEqual(headers["Chatgpt-Account-Id"], account.chatgptAccountID)
            XCTAssertEqual(headers["Accept"], "application/json")
            XCTAssertEqual(headers["User-Agent"], CLIProxyClient.codexUserAgent)
            XCTAssertEqual(headers["Authorization"], "Bearer $TOKEN$")
        }
        let headers = try XCTUnwrap(calls[1]["header"] as? [String: String])
        XCTAssertEqual(headers["OpenAI-Beta"], "codex-1")
        XCTAssertEqual(headers["originator"], "Codex Desktop")
    }

    func testCodexOptionalEndpointFailuresKeepUsage() async throws {
        MockCLIProxyURLProtocol.server.codexDetailsStatus = 500
        let account = CLIProxyClient.Account(kind: .codex, authIndex: "a", email: "e@example.com",
                                             disabled: false, chatgptAccountID: UUID().uuidString)
        let usage = try await CLIProxyAccountProvider.usage(for: account, client: .init(config: config, session: session),
                                                            now: Date())
        XCTAssertNil(usage.subscriptionRenewal)
        XCTAssertTrue(usage.resetCreditExpirations.isEmpty)
        XCTAssertEqual(usage.windows.map(\.usedPercent), [40, 12])
    }

    @MainActor
    func testHiddenCodexProxySuppliesRenewalToItsLocalWorkspace() async throws {
        let suite = "CLIProxyTests.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsStore(defaults: defaults)
        let id = "acct-team"
        let local = LocalAccountStub(id: "codex", email: nil, accountID: id)
        settings.localAccountIDs[local.id] = id
        let account = CLIProxyClient.Account(kind: .codex, authIndex: "a", email: "main@example.com",
                                             disabled: false, chatgptAccountID: id)
        var proxy = proxyRow(CLIProxyLoginKey(account: account))
        let isolated = CLIProxyConfig(baseURL: URL(string: "http://local-proxy.test:8317")!,
                                      managementKey: config.managementKey, claudeEmails: [:])
        proxy.proxyConfig = { isolated }
        let store = UsageStore(settings: settings, providers: [local, proxy])
        let deadline = Date().addingTimeInterval(3)
        while store.subscriptionRenewal(for: local) == nil {
            guard Date() < deadline else { return XCTFail("Missing local renewal") }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(store.visibleProviders.map(\.id), ["codex"])
        XCTAssertEqual(store.subscriptionRenewal(for: local)?.billingPeriod, "monthly")
        XCTAssertEqual(MockCLIProxyURLProtocol.server.apiCalls().count, 1)
    }

    func testCodexBlockedWindowWithoutPercentCountsAsFull() throws {
        let data = Data(#"{"rate_limit":{"limit_reached":true,"primary_window":{"limit_window_seconds":18000}}}"#.utf8)

        let usage = try CLIProxyAccountProvider.codexUsage(from: data, fallbackPlan: "pro", now: Date())

        XCTAssertEqual(usage.windows.map(\.usedPercent), [100])
        XCTAssertEqual(usage.planName, CodexPlan.displayName("pro"))
    }

    func testPooledQuotaEncodesPluginAndIndexUnderTheConfiguredBasePath() async throws {
        let server = MockCLIProxyURLProtocol.server
        let config = CLIProxyConfig(
            baseURL: URL(string: "http://proxy.test:8317/edge/proxy")!,
            managementKey: "mgmt-key",
            claudeEmails: [:]
        )
        server.responses["/edge/proxy/v8/management/credentials"] = (200, """
        {"files":[{"auth_index":"a+b/c?d&e=f% g","provider":"agy-pool","email":"ag@example.com",
                   "quota_plugin_id":"  pool+v/1?x&y=z% ~._-  "}]}
        """)
        let path = "/edge/proxy/v8/management/plugins/pool%2Bv%2F1%3Fx%26y%3Dz%25%20~._-/quota"
        server.responses[path] = (200, """
        {"groups":[{"displayName":"Gemini Models","buckets":[
          {"window":"5h","remainingFraction":0},{"window":"weekly","remainingFraction":1},
          {"window":"daily","remainingFraction":true},{"window":"daily","remainingFraction":false}
        ]}]}
        """)
        var row = proxyRow(CLIProxyLoginKey(kind: .antigravity, email: "ag@example.com"))
        row.proxyConfig = { config }

        let usage = try await row.fetch()

        XCTAssertEqual(usage.accountEmail, "ag@example.com")
        XCTAssertNil(usage.planName)
        XCTAssertEqual(usage.windows.map(\.usedPercent), [0, 100])
        XCTAssertEqual(usage.windows.map(\.duration), [7 * 24 * 3600, 5 * 3600])
        XCTAssertEqual(server.requestLog(), [
            "GET proxy.test/edge/proxy/v8/management/credentials",
            "GET proxy.test\(path)?auth_index=a%2Bb%2Fc%3Fd%26e%3Df%25%20g",
        ])
        XCTAssertTrue(server.apiCalls().isEmpty)
    }

    func testOnlyPluginQuotaAllowsMissingGroups() async throws {
        let server = MockCLIProxyURLProtocol.server
        server.responses["/v8/management/credentials"] = (200, """
        {"files":[{"auth_index":"idx","type":"antigravity","email":"ag@example.com",
                   "project_id":"project","quota_plugin_id":"agy-pool"}]}
        """)
        server.responses["/v8/management/plugins/agy-pool/quota"] = (200, "{}")
        let usage = try await proxyRow(CLIProxyLoginKey(kind: .antigravity, email: "ag@example.com")).fetch()

        XCTAssertTrue(usage.windows.isEmpty)
        XCTAssertNil(usage.planName)
        XCTAssertEqual(server.requestLog(), [
            "GET proxy.test/v8/management/credentials",
            "GET proxy.test/v8/management/plugins/agy-pool/quota?auth_index=idx",
        ])
        for body in ["{}", #"{"groups":null}"#, #"{"groups":{}}"#] {
            XCTAssertThrowsError(try CLIProxyAccountProvider.antigravityUsage(from: Data(body.utf8), now: Date())) {
                XCTAssertEqual($0 as? CLIProxyError, .badResponse)
            }
        }
    }

    func testPluginErrorsNeverFallBackToGoogleOrLegacyManagement() async throws {
        let server = MockCLIProxyURLProtocol.server
        let failures: [(Int, String, CLIProxyError)] = [
            (404, "{}", .httpStatus(404)),
            (401, "{}", .invalidKey),
            (403, #"{"error":"IP banned"}"#, .tooManyAttempts),
            (429, "{}", .tooManyAttempts),
            (200, #"{"groups":null}"#, .badResponse),
            (200, #"{"groups":{}}"#, .badResponse),
            (200, "invalid", .badResponse),
        ]
        for (status, body, expected) in failures {
            server.reset()
            server.responses["/v8/management/credentials"] = (200, """
            {"files":[{"auth_index":"idx","type":"agy-pool","email":"ag@example.com",
                       "project_id":"project","quota_plugin_id":"agy-pool"}]}
            """)
            server.responses["/v8/management/plugins/agy-pool/quota"] = (status, body)
            do {
                _ = try await proxyRow(CLIProxyLoginKey(kind: .antigravity, email: "ag@example.com")).fetch()
                XCTFail("Expected \(expected)")
            } catch let error as CLIProxyError {
                XCTAssertEqual(error, expected)
            }
            XCTAssertEqual(server.requestLog(), [
                "GET proxy.test/v8/management/credentials",
                "GET proxy.test/v8/management/plugins/agy-pool/quota?auth_index=idx",
            ])
        }
    }

    func testPooledLoginWithoutPluginIDNeverAsksGoogleEvenWithAProject() async throws {
        let server = MockCLIProxyURLProtocol.server
        for fields in [#""provider":"agy-pool""#, #""type":" AGY_POOL ","quota_plugin_id":"   ""#] {
            server.reset()
            server.responses["/v8/management/credentials"] = (200, """
            {"files":[{"auth_index":"idx",\(fields),"email":"ag@example.com","project_id":"project"}]}
            """)
            do {
                _ = try await proxyRow(CLIProxyLoginKey(kind: .antigravity, email: "ag@example.com")).fetch()
                XCTFail("A pooled login needs a quota plugin")
            } catch let error as CLIProxyError {
                XCTAssertEqual(error, .badResponse)
            }
            XCTAssertEqual(server.requestLog(), ["GET proxy.test/v8/management/credentials"])
        }
    }

    func testSameEmailPrefersEnabledPluginForDiscoveryUsageAndPriority() async throws {
        let server = MockCLIProxyURLProtocol.server
        let native = #"{"type":"antigravity","email":"AG@example.com","auth_index":"native","priority":9,"project_id":"p"}"#
        let pooled = #"{"type":"agy-pool","email":"ag@example.com","auth_index":"pool","priority":2,"quota_plugin_id":"agy-pool"}"#
        let disabled = #"{"type":"agy-pool","email":"Ag@example.com","auth_index":"off","priority":7,"quota_plugin_id":"agy-pool","disabled":true}"#
        let login = CLIProxyLoginKey(kind: .antigravity, email: "ag@example.com")
        for pair in [[native, pooled], [pooled, native]] {
            server.reset()
            let files = ([disabled] + pair).joined(separator: ",")
            server.responses["/v8/management/credentials"] = (200, #"{"files":[\#(files)]}"#)
            server.responses["/v8/management/plugins/agy-pool/quota"] = (200, #"{"groups":[]}"#)
            let cache = CLIProxyAccountCache()
            let accounts = try await CLIProxyClient(config: config, session: session).logins(cache: cache)

            XCTAssertEqual(CLIProxyLoginKey.keys(from: accounts), [login])
            let priority = ProxyPriority(kind: .antigravity, priority: 2, place: 2, loginCount: 2)
            XCTAssertEqual(ProxyPriority.of(login, in: accounts), priority)
            XCTAssertEqual(ProxyPriority.of(login, in: Array(accounts.reversed())), priority)
            let withoutPool = accounts.filter { $0.authIndex != "pool" }
            XCTAssertEqual(withoutPool.preferredAccount(for: login)?.authIndex, "native")
            let usage = try await proxyRow(login, cache: cache).fetch()
            XCTAssertEqual(usage.accountEmail, login.email)
            XCTAssertEqual(server.requestLog(), [
                "GET proxy.test/v8/management/credentials",
                "GET proxy.test/v8/management/plugins/agy-pool/quota?auth_index=pool",
            ])
        }
    }

    func testPluginQuotaPreservesConfiguredBaseURLQuery() async throws {
        let server = MockCLIProxyURLProtocol.server
        let config = CLIProxyConfig(
            baseURL: URL(string: "https://proxy.test/edge/proxy?tenant=team-a&mode=1")!,
            managementKey: "mgmt-key",
            claudeEmails: [:]
        )
        server.responses["/edge/proxy/v8/management/credentials"] = (200, """
        {"files":[{"auth_index":"idx-1","provider":"agy-pool","email":"ag@example.com","quota_plugin_id":"agy-pool"}]}
        """)
        server.responses["/edge/proxy/v8/management/plugins/agy-pool/quota"] = (200, #"{"groups":[]}"#)
        var row = proxyRow(CLIProxyLoginKey(kind: .antigravity, email: "ag@example.com"))
        row.proxyConfig = { config }

        _ = try await row.fetch()

        XCTAssertEqual(server.requestLog(), [
            "GET proxy.test/edge/proxy/v8/management/credentials?tenant=team-a&mode=1",
            "GET proxy.test/edge/proxy/v8/management/plugins/agy-pool/quota?tenant=team-a&mode=1&auth_index=idx-1",
        ])
    }

    func testPluginQuotaKeyRejectionAndBanStopFurtherRequests() async throws {
        let server = MockCLIProxyURLProtocol.server
        let cases: [(Int, String, CLIProxyError)] = [
            (401, "{}", .invalidKey),
            (429, "{}", .tooManyAttempts),
        ]
        for (status, body, expected) in cases {
            server.reset()
            server.responses["/v8/management/credentials"] = (200, """
            {"files":[
              {"auth_index":"idx-1","provider":"agy-pool","email":"a@example.com","quota_plugin_id":"agy-pool"},
              {"auth_index":"idx-2","provider":"agy-pool","email":"b@example.com","quota_plugin_id":"agy-pool"}
            ]}
            """)
            server.responses["/v8/management/plugins/agy-pool/quota"] = (status, body)
            let sharedCache = CLIProxyAccountCache()
            let first = proxyRow(CLIProxyLoginKey(kind: .antigravity, email: "a@example.com"), cache: sharedCache)
            let second = proxyRow(CLIProxyLoginKey(kind: .antigravity, email: "b@example.com"), cache: sharedCache)

            for row in [first, second] {
                do {
                    _ = try await row.fetch()
                    XCTFail("Expected \(expected)")
                } catch let error as CLIProxyError {
                    XCTAssertEqual(error, expected)
                }
            }
            XCTAssertEqual(server.requestLog(), [
                "GET proxy.test/v8/management/credentials",
                "GET proxy.test/v8/management/plugins/agy-pool/quota?auth_index=idx-1",
            ])
        }
    }

    func testNativeAntigravityWinsOverPooledLoginWithoutPluginID() async throws {
        let server = MockCLIProxyURLProtocol.server
        server.responses["/v8/management/credentials"] = (200, """
        {"files":[
          {"auth_index":"pool","type":"agy-pool","email":"ag@example.com","priority":1},
          {"auth_index":"7","type":"antigravity","email":"ag@example.com","priority":5,"project_id":"proj-ag"}
        ]}
        """)
        let login = CLIProxyLoginKey(kind: .antigravity, email: "ag@example.com")
        let cache = CLIProxyAccountCache()
        let accounts = try await CLIProxyClient(config: config, session: session).logins(cache: cache)

        XCTAssertEqual(accounts.preferredAccount(for: login)?.authIndex, "7")
        XCTAssertEqual(ProxyPriority.of(login, in: accounts), ProxyPriority(kind: .antigravity, priority: 5, place: 1, loginCount: 2))
        let usage = try await proxyRow(login, cache: cache).fetch()
        XCTAssertEqual(usage.planName, "Google AI Pro")
    }

    func testSwitchingBetweenNativeAndPooledQuotaDoesNotServeStaleUsageCache() async throws {
        let server = MockCLIProxyURLProtocol.server
        let login = CLIProxyLoginKey(kind: .antigravity, email: "ag@example.com")
        let sharedUsageCache = CLIProxyUsageCache()

        var nativeRow = proxyRow(login, cache: CLIProxyAccountCache())
        nativeRow.usageCache = sharedUsageCache
        let nativeUsage = try await nativeRow.fetch()
        XCTAssertEqual(nativeUsage.planName, "Google AI Pro")

        server.responses["/v8/management/credentials"] = (200, """
        {"files":[
          {"auth_index":"7","type":"antigravity","email":"ag@example.com","project_id":"proj-ag"},
          {"auth_index":"pool","type":"agy-pool","email":"ag@example.com","quota_plugin_id":"agy-pool"}
        ]}
        """)
        server.responses["/v8/management/plugins/agy-pool/quota"] = (200, """
        {"groups":[{"displayName":"Gemini Models","buckets":[{"window":"5h","remainingFraction":0.25}]}]}
        """)
        var pooledRow = proxyRow(login, cache: CLIProxyAccountCache())
        pooledRow.usageCache = sharedUsageCache
        let pooledUsage = try await pooledRow.fetch()
        XCTAssertNil(pooledUsage.planName)
        XCTAssertEqual(pooledUsage.windows.map(\.usedPercent), [75])
    }

    func testAntigravityLoginTriesTheNextHostAndNamesEachGroup() async throws {
        let provider = proxyRow(CLIProxyLoginKey(kind: .antigravity, email: "ag@example.com"))

        let usage = try await provider.fetch()

        XCTAssertEqual(usage.windows.map(\.label), [
            "Gemini · \(L("Weekly limit"))",
            "Gemini · \(L("5h limit"))",
            "Claude and GPT · \(L("5h limit"))",
        ])
        XCTAssertEqual(usage.windows.map(\.usedPercent).map { $0.rounded() }, [50, 10, 75])
        XCTAssertEqual(usage.windows.first?.duration, 7 * 24 * 3600)
        XCTAssertEqual(usage.planName, "Google AI Pro", "The paid tier's own name")
        let tier = try XCTUnwrap(MockCLIProxyURLProtocol.server.apiCall(to: CLIProxyClient.antigravityCodeAssistURL))
        XCTAssertEqual(tier["data"] as? String, CLIProxyClient.antigravityCodeAssistBody)
        XCTAssertEqual((tier["header"] as? [String: String])?["User-Agent"], CLIProxyClient.antigravityUserAgent)
        let calls = MockCLIProxyURLProtocol.server.apiCalls().filter {
            ($0["url"] as? String)?.contains("retrieveUserQuotaSummary") == true
        }
        XCTAssertEqual(calls.count, 2, "The second host answers")
        XCTAssertEqual(calls.last?["auth_index"] as? String, "7")
        let data = try XCTUnwrap(calls.last?["data"] as? String)
        XCTAssertEqual(try JSONSerialization.jsonObject(with: Data(data.utf8)) as? [String: String], ["project": "proj-ag"])
    }

    func testGeminiLoginAsksForItsProjectsQuota() async throws {
        let provider = proxyRow(CLIProxyLoginKey(kind: .gemini, email: "gem@example.com", projectID: "proj-gem"))

        let usage = try await provider.fetch()

        XCTAssertEqual(usage.windows.map(\.usedPercent), [25])
        XCTAssertEqual(usage.planName, "Paid")
        XCTAssertEqual(MockCLIProxyURLProtocol.server.apiCalls().count, 2)
        let quota = try XCTUnwrap(MockCLIProxyURLProtocol.server.apiCall(to: GeminiProvider.quotaURL.absoluteString))
        XCTAssertEqual(quota["data"] as? String, #"{"project":"proj-gem"}"#)
        let tier = try XCTUnwrap(MockCLIProxyURLProtocol.server.apiCall(to: GeminiProvider.loadCodeAssistURL.absoluteString))
        let body = try XCTUnwrap((tier["data"] as? String).flatMap {
            try JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any]
        })
        XCTAssertEqual(body["cloudaicompanionProject"] as? String, "proj-gem", "The tier of this login's project")
        XCTAssertEqual((body["metadata"] as? [String: String])?["duetProject"], "proj-gem")
    }

    func testRemovedOrTurnedOffLoginIsReported() async throws {
        for login in [
            CLIProxyLoginKey(kind: .codex, email: "gone@example.com"),
            CLIProxyLoginKey(kind: .claude, email: "off@example.com"),
        ] {
            do {
                _ = try await proxyRow(login).fetch()
                XCTFail("\(login.email) is not an enabled login")
            } catch let error as CLIProxyError {
                XCTAssertEqual(error, .loginRemoved)
            }
        }
    }

    func testRowReusesItsUsageUntilAnExplicitRefresh() async throws {
        let provider = proxyRow(CLIProxyLoginKey(kind: .claude, email: "main@example.com"))

        _ = try await provider.fetch()
        _ = try await provider.fetch()
        XCTAssertEqual(MockCLIProxyURLProtocol.server.apiCalls().count, 2, "Usage and plan")

        let usage = try await provider.fetch(forceRefresh: true)
        XCTAssertEqual(MockCLIProxyURLProtocol.server.apiCalls().count, 3, "The plan is reused")
        XCTAssertEqual(usage.planName, "Pro")
    }

    func testClaudeLoginReadsItsPlanFromItsProfile() async throws {
        let usage = try await proxyRow(CLIProxyLoginKey(kind: .claude, email: "main@example.com")).fetch()

        XCTAssertEqual(usage.planName, "Pro")
        let call = try XCTUnwrap(MockCLIProxyURLProtocol.server.apiCall(to: ClaudeProvider.profileURL.absoluteString))
        XCTAssertEqual(call["method"] as? String, "GET")
        let header = try XCTUnwrap(call["header"] as? [String: String])
        XCTAssertEqual(header["Authorization"], "Bearer $TOKEN$", "The token must stay on the proxy")
        XCTAssertEqual(header["anthropic-beta"], ClaudeProvider.betaHeader)
    }

    func testFailedPlanLookupStillShowsUsage() async throws {
        MockCLIProxyURLProtocol.server.planStatus = 500

        for login in [
            CLIProxyLoginKey(kind: .claude, email: "main@example.com"),
            CLIProxyLoginKey(kind: .gemini, email: "gem@example.com", projectID: "proj-gem"),
            CLIProxyLoginKey(kind: .antigravity, email: "ag@example.com"),
        ] {
            let usage = try await proxyRow(login).fetch()
            XCTAssertFalse(usage.windows.isEmpty, "\(login.kind) usage must not depend on the plan")
            XCTAssertNil(usage.planName)
        }

        var chosen = config
        chosen.claudeEmails = ["claude": "main@example.com"]
        let local = try makeProvider(expiresAt: 1, email: "other@example.com", config: chosen)
        let usage = try await local.fetch()
        XCTAssertEqual(usage.windows.map(\.usedPercent), [42])
        XCTAssertNil(usage.planName)
    }

    func testGeminiTierBodyNamesTheProjectOnlyWhenThereIsOne() throws {
        XCTAssertEqual(
            GeminiProvider.loadCodeAssistBody(project: nil),
            #"{"metadata":{"ideType":"GEMINI_CLI","pluginType":"GEMINI"}}"#,
            "Local accounts keep the Gemini CLI's body"
        )
        let body = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(GeminiProvider.loadCodeAssistBody(project: "p").utf8)) as? [String: Any]
        )
        XCTAssertEqual(body["cloudaicompanionProject"] as? String, "p")
        XCTAssertEqual(body["metadata"] as? [String: String], ["ideType": "GEMINI_CLI", "pluginType": "GEMINI", "duetProject": "p"])
    }

    func testClaudeProfilePlans() {
        func plan(_ json: String) -> String? { ClaudeProvider.plan(fromProfile: Data(json.utf8)) }
        // The real Pro profile seen through CLIProxyAPI, minus personal fields.
        XCTAssertEqual(plan(#"""
        {"account":{"has_claude_max":false,"has_claude_pro":true},
         "organization":{"organization_type":"claude_pro","rate_limit_tier":"default_claude_ai","subscription_status":"active"}}
        """#), "pro")
        XCTAssertEqual(plan(#"{"account":{"has_claude_max":true,"has_claude_pro":false},"organization":{"organization_type":"claude_max"}}"#), "max")
        XCTAssertEqual(
            plan(#"{"account":{"has_claude_max":true},"organization":{"organization_type":"claude_team","subscription_status":"active"}}"#),
            "team",
            "An active Team organization wins over a personal plan"
        )
        XCTAssertEqual(
            plan(#"{"account":{"has_claude_pro":true},"organization":{"organization_type":"claude_team","subscription_status":"canceled"}}"#),
            "pro"
        )
        XCTAssertEqual(plan(#"{"organization":{"organization_type":"claude_enterprise"}}"#), "enterprise")
        XCTAssertEqual(
            plan(#"{"account":{"has_claude_max":false,"has_claude_pro":false},"organization":{"organization_type":"claude_enterprise"}}"#),
            "enterprise",
            "The flags don't cover Enterprise"
        )
        XCTAssertEqual(
            plan(#"{"account":{"has_claude_max":false,"has_claude_pro":false},"organization":{"organization_type":"claude_pro","subscription_status":"canceled"}}"#),
            "free",
            "A canceled Pro is Free"
        )
        XCTAssertEqual(plan(#"{"organization":{"organization_type":"claude_max"}}"#), "max", "Without flags the type decides")
        XCTAssertEqual(plan(#"{"organization":{"organization_type":"something_new"},"account":{"has_claude_max":true}}"#), "max")
        XCTAssertEqual(plan(#"{"organization":{"organization_type":"api"},"account":{"has_claude_pro":false,"has_claude_max":false}}"#), "free")
        XCTAssertNil(plan(#"{"organization":{"organization_type":"api"}}"#))
        XCTAssertNil(plan("not json"))
    }

    func testGoogleTierNamesComeFromGoogle() {
        func plan(_ json: String) -> String? { GeminiProvider.tierInfo(from: Data(json.utf8)).planName }
        XCTAssertEqual(
            plan(#"{"currentTier":{"id":"free-tier","name":"Free"},"paidTier":{"id":"g1-pro-tier","name":"Google AI Pro"}}"#),
            "Google AI Pro",
            "A subscription is the paid tier, even when the current tier says free"
        )
        XCTAssertEqual(plan(#"{"current_tier":{"id":"free-tier"},"paid_tier":{"name":"Google AI Ultra"}}"#), "Google AI Ultra")
        XCTAssertEqual(plan(#"{"currentTier":{"id":"standard-tier","name":"Gemini Code Assist Standard"}}"#), "Gemini Code Assist Standard")
        XCTAssertEqual(plan(#"{"currentTier":{"id":"standard-tier"}}"#), "Paid", "Known ids without a name keep their label")
        XCTAssertEqual(plan(#"{"paidTier":{"id":"g1-new-tier"},"currentTier":{"id":"free-tier"}}"#), "g1-new-tier")
        XCTAssertEqual(plan(#"{"paidTier":{"name":"  "},"currentTier":{"id":"free-tier"}}"#), "Free")
        XCTAssertNil(plan(#"{"cloudaicompanionProject":"p"}"#))
    }

    func testPlanCacheKeepsAPlanForHoursAndRetriesFailuresSooner() async {
        let cache = CLIProxyPlanCache()
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let calls = LookupCounter()

        let first = await cache.value(for: "k", now: start) { await calls.answer("pro") }
        let reused = await cache.value(for: "k", now: start.addingTimeInterval(3600)) { await calls.answer("max") }
        XCTAssertEqual(first, "pro")
        XCTAssertEqual(reused, "pro")
        let lookups = await calls.count
        XCTAssertEqual(lookups, 1)

        let afterAge = start.addingTimeInterval(6 * 3600 + 1)
        let failed = await cache.value(for: "k", now: afterAge) { await calls.answer(nil) }
        XCTAssertEqual(failed, "pro", "A failed lookup keeps the last known plan")
        let soon = await cache.value(for: "k", now: afterAge.addingTimeInterval(60)) { await calls.answer("max") }
        XCTAssertEqual(soon, "pro", "No new lookup before the retry time")
        let retried = await cache.value(for: "k", now: afterAge.addingTimeInterval(CLIProxyPlanCache.retryAfter + 1)) {
            await calls.answer("max")
        }
        XCTAssertEqual(retried, "max")
        let total = await calls.count
        XCTAssertEqual(total, 3)
    }

    func testPlanAnswerIsKeptWhenTheCallerIsCancelled() async {
        let cache = CLIProxyPlanCache()
        let calls = LookupCounter()
        let caller = Task {
            await cache.value(for: "k") {
                try? await Task.sleep(nanoseconds: 50_000_000)
                return await calls.answer("pro")
            }
        }
        caller.cancel()
        _ = await caller.value

        let plan = await cache.value(for: "k") { await calls.answer("max") }
        XCTAssertEqual(plan, "pro", "A failed usage request must not throw away the plan")
        let lookups = await calls.count
        XCTAssertEqual(lookups, 1)
    }

    func testSignedOutCodexLoginIsReported() async throws {
        MockCLIProxyURLProtocol.server.upstreamStatus = 401

        do {
            _ = try await proxyRow(CLIProxyLoginKey(kind: .codex, email: "main@example.com")).fetch()
            XCTFail("ChatGPT rejecting the proxy's token should fail")
        } catch let error as CLIProxyError {
            XCTAssertEqual(error, .loginSignedOut)
        }
    }

    func testRowsFollowTheirProviderAndAntigravityFollowsGemini() {
        let logins = [
            CLIProxyLoginKey(kind: .claude, email: "c@example.com"),
            CLIProxyLoginKey(kind: .codex, email: "x@example.com"),
            CLIProxyLoginKey(kind: .antigravity, email: "a@example.com"),
            CLIProxyLoginKey(kind: .gemini, email: "g@example.com"),
        ]

        let ids = UsageStore.defaultProviders(extraAccounts: [], proxyLogins: logins).map(\.id)

        func index(_ id: String) -> Int { ids.firstIndex(of: id) ?? -1 }
        XCTAssertEqual(index(logins[1].providerID), index("codex") + 1)
        XCTAssertEqual(index(logins[0].providerID), index("claude") + 1)
        XCTAssertEqual(index(logins[3].providerID), index("gemini") + 1)
        XCTAssertEqual(index(logins[2].providerID), index("gemini") + 2)
        XCTAssertEqual(index("muse"), index("gemini") + 3)
        XCTAssertEqual(index("openrouter"), index("gemini") + 4)
    }

    func testDuplicateNeedsTheSameProviderAndEmail() {
        let local = [
            UsageStore.LocalAccount(providerID: "codex", name: "Codex", email: "Me@example.com"),
            UsageStore.LocalAccount(providerID: "claude:\(UUID().uuidString)", name: "Claude — Work", email: "work@example.com"),
        ]
        func duplicate(_ login: CLIProxyLoginKey) -> String? {
            UsageStore.localDuplicate(of: login, in: local, logins: [login])
        }

        XCTAssertEqual(duplicate(CLIProxyLoginKey(kind: .codex, email: "me@EXAMPLE.com")), "Codex")
        XCTAssertEqual(duplicate(CLIProxyLoginKey(kind: .claude, email: "work@example.com")), "Claude — Work")
        XCTAssertNil(duplicate(CLIProxyLoginKey(kind: .claude, email: "me@example.com")))
        XCTAssertNil(duplicate(CLIProxyLoginKey(kind: .antigravity, email: "me@example.com")))
    }

    func testCodexDuplicateAlsoNeedsTheSameWorkspacePlan() {
        let personal = CLIProxyLoginKey(kind: .codex, email: "me@example.com", accountID: "p", planType: "plus")
        let team = CLIProxyLoginKey(kind: .codex, email: "me@example.com", accountID: "t", planType: "team")
        let both = [personal, team]
        let local = [UsageStore.LocalAccount(providerID: "codex", name: "Codex", email: "me@example.com", planName: "Plus")]

        XCTAssertEqual(UsageStore.localDuplicate(of: personal, in: local, logins: both), "Codex")
        XCTAssertNil(UsageStore.localDuplicate(of: team, in: local, logins: both), "A team workspace is not the personal one")
        let loading = [UsageStore.LocalAccount(providerID: "codex", name: "Codex", email: "me@example.com")]
        XCTAssertNil(UsageStore.localDuplicate(of: personal, in: loading, logins: both), "With the plan unknown, either could be it")
        XCTAssertNil(UsageStore.localDuplicate(of: team, in: loading, logins: both))
        XCTAssertEqual(UsageStore.localDuplicate(of: team, in: loading, logins: [team]), "Codex")
    }

    @MainActor
    func testWorkspaceIDResolvesProxyNameAndPriorityDuringRefreshAndAtNextLaunch() async throws {
        let suite = "CLIProxyTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsStore(defaults: defaults)
        let login = CLIProxyLoginKey(kind: .codex, email: "proxy@example.com", accountID: "workspace")
        var proxy = CLIProxyAccountProvider(login: login)
        proxy.proxyConfig = { nil }
        let local = LocalAccountStub(id: "codex", email: nil, accountID: "WORKSPACE")
        let store = UsageStore(settings: settings, providers: [local, proxy])
        let deadline = Date().addingTimeInterval(3)
        while store.state(for: local.id).usage == nil {
            guard Date() < deadline else { return XCTFail("The local account never loaded") }
            try await Task.sleep(for: .milliseconds(1))
        }
        XCTAssertEqual(store.visibleProviders.map(\.id), [local.id])
        XCTAssertEqual(store.localDuplicateName(of: proxy), "Codex")
        XCTAssertEqual(store.resolvedAccountEmail(for: local), login.email)
        let group = try XCTUnwrap(ProviderGroup.groups([local, proxy]).first)
        XCTAssertEqual(store.accountLabels(for: group)[local.id]?.name, login.email)
        store.proxyAccounts = [
            .init(kind: .codex, authIndex: "a", email: login.email, disabled: false, chatgptAccountID: "workspace", priority: 2),
            .init(kind: .codex, authIndex: "b", email: login.email, disabled: false, chatgptAccountID: "other"),
        ]
        XCTAssertEqual(store.proxyPriority(for: local)?.place, 1)

        let restored = SettingsStore(defaults: defaults)
        let loading = UsageStore(settings: restored, providers: [local, proxy])
        XCTAssertEqual(restored.localAccountIDs[local.id], "WORKSPACE")
        XCTAssertEqual(loading.state(for: local.id), .loading)
        XCTAssertEqual(loading.visibleProviders.map(\.id), [local.id])
        XCTAssertEqual(loading.resolvedAccountEmail(for: local), login.email)
    }

    @MainActor
    func testCodexCreditsAreHiddenUntilEnabledAcrossMenuAndDetails() async throws {
        let suite = "CLIProxyTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsStore(defaults: defaults)
        let provider = LocalAccountStub(id: "codex", email: nil, balance: .credits(1))
        settings.setShowsInMenuBar(true, for: provider.id)
        let store = UsageStore(settings: settings, providers: [provider])
        let deadline = Date().addingTimeInterval(3)
        while store.state(for: provider.id).usage == nil {
            guard Date() < deadline else { return XCTFail("The local balance never loaded") }
            try await Task.sleep(for: .milliseconds(1))
        }
        XCTAssertFalse(settings.showsExtraUsage)
        XCTAssertFalse(settings.showsBalance(for: "codex:proxy-example"))
        XCTAssertTrue(settings.showsBalance(for: "openrouter"))
        XCTAssertNil(store.displayState(for: provider.id).usage?.balance)
        XCTAssertEqual(store.worstMenuBarSeverity, .normal)
        XCTAssertFalse(store.menuBarTitle.contains("credit"))
        XCTAssertFalse(store.menuBarAccessibilityDescription.contains("low balance"))
        XCTAssertFalse(store.compactEntries[0].summary.contains("credit"))

        settings.showsExtraUsage = true
        XCTAssertTrue(SettingsStore(defaults: defaults).showsExtraUsage)
        XCTAssertEqual(store.displayState(for: provider.id).usage?.balance?.remaining, 1)
        XCTAssertEqual(store.worstMenuBarSeverity, .warning)
        XCTAssertTrue(store.menuBarTitle.contains("1 credit"))
        XCTAssertTrue(store.menuBarAccessibilityDescription.contains("low balance"))
        XCTAssertEqual(store.compactEntries[0].summary, "1 credit")
    }

    @MainActor
    func testClaudeExtraUsageFollowsExistingCodexPreferenceAndKeepsResetCreditsVisible() async throws {
        let suite = "CLIProxyTests.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: "showsCodexCredits")
        let settings = SettingsStore(defaults: defaults)
        let extra = ExtraUsageInfo(used: 0, limit: 200, usedPercent: 0, currencyCode: "USD")
        let local = LocalAccountStub(id: "claude", email: nil, extra: extra)
        let store = UsageStore(settings: settings, providers: [local])
        let deadline = Date().addingTimeInterval(3)
        while store.state(for: local.id).usage == nil {
            guard Date() < deadline else { return XCTFail("Missing usage") }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(store.displayState(for: local.id).usage?.extraUsage, extra)
        settings.showsExtraUsage = false
        XCTAssertNil(store.displayState(for: local.id).usage?.extraUsage)
        XCTAssertEqual(store.displayState(for: local.id).usage?.resetCreditExpirations, [nil])
        XCTAssertEqual(store.state(for: local.id).usage?.extraUsage, extra)
        XCTAssertFalse(defaults.bool(forKey: "showsCodexCredits"))
    }

    @MainActor
    func testAntigravityClaudeAndGPTRowFollowsShowExtraUsageToggle() async throws {
        let suite = "CLIProxyTests.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsStore(defaults: defaults)
        let windows = [
            UsageWindow(label: "Gemini · 5h limit", usedPercent: 10, resetsAt: nil, shortName: "5h", groupName: "Gemini"),
            UsageWindow(label: "Gemini · Weekly limit", usedPercent: 20, resetsAt: nil, shortName: "Week", groupName: "Gemini"),
            UsageWindow(label: "Claude and GPT · 5h limit", usedPercent: 0, resetsAt: nil, shortName: "5h", groupName: "Claude & GPT"),
            UsageWindow(label: "Claude and GPT · Weekly limit", usedPercent: 15, resetsAt: nil, shortName: "Week", groupName: "Claude & GPT"),
        ]
        let ag = LocalAccountStub(id: "antigravity:proxy-test", email: "user@example.com", windows: windows)
        let store = UsageStore(settings: settings, providers: [ag])
        let deadline = Date().addingTimeInterval(3)
        while store.state(for: ag.id).usage == nil {
            guard Date() < deadline else { return XCTFail("Missing Antigravity usage") }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(store.displayState(for: ag.id).usage?.windows.map(\.groupName), ["Gemini", "Gemini"])
        settings.showsExtraUsage = true
        XCTAssertEqual(
            store.displayState(for: ag.id).usage?.windows.map(\.groupName),
            ["Gemini", "Gemini", "Claude & GPT", "Claude & GPT"]
        )
    }

    @MainActor
    func testProxyRowHidesBehindTheSameLocalAccountUnlessTurnedOn() async throws {
        let suite = "CLIProxyTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsStore(defaults: defaults)
        var proxy = CLIProxyAccountProvider(login: CLIProxyLoginKey(kind: .codex, email: "me@example.com"))
        proxy.proxyConfig = { nil }
        let local = LocalAccountStub(id: "codex", email: "ME@example.com")
        let store = UsageStore(settings: settings, providers: [local, proxy])

        let deadline = Date().addingTimeInterval(3)
        while store.state(for: "codex").usage == nil {
            guard Date() < deadline else { return XCTFail("The local account never loaded") }
            try await Task.sleep(nanoseconds: 1_000_000)
        }

        XCTAssertEqual(store.visibleProviders.map(\.id), ["codex"])
        XCTAssertEqual(store.localDuplicateName(of: proxy), "Codex")
        XCTAssertEqual(settings.localAccountEmails["codex"], "ME@example.com")
        settings.setMode(.on, for: proxy.id)
        XCTAssertEqual(store.visibleProviders.map(\.id), ["codex", proxy.id])
    }

    @MainActor
    func testRememberedEmailHidesTheProxyRowWhileTheLocalAccountLoads() {
        let suite = "CLIProxyTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsStore(defaults: defaults)
        settings.localAccountEmails = ["codex": "me@example.com"]
        var proxy = CLIProxyAccountProvider(login: CLIProxyLoginKey(kind: .codex, email: "me@example.com"))
        proxy.proxyConfig = { nil }
        let store = UsageStore(settings: settings, providers: [LocalAccountStub(id: "codex", email: nil, delay: 10), proxy])

        XCTAssertEqual(store.visibleProviders.map(\.id), ["codex"])
    }

    @MainActor
    func testProxyRowsStayOutOfTheMenuBarTitleUntilChosen() {
        let suite = "CLIProxyTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsStore(defaults: defaults)
        let id = CLIProxyLoginKey(kind: .codex, email: "me@example.com").providerID

        XCTAssertFalse(settings.showsInMenuBar(id))
        XCTAssertTrue(settings.showsInMenuBar("codex"))
        settings.setShowsInMenuBar(true, for: id)
        XCTAssertTrue(SettingsStore(defaults: defaults).showsInMenuBar(id))
    }

    @MainActor
    func testProxyRowsFillTheTitleWhenNoOtherRowIsInIt() {
        let suite = "CLIProxyTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsStore(defaults: defaults)
        var proxy = CLIProxyAccountProvider(login: CLIProxyLoginKey(kind: .codex, email: "me@example.com"))
        proxy.proxyConfig = { nil }
        let store = UsageStore(settings: settings, providers: [proxy])

        XCTAssertNotEqual(store.menuBarEntries.map(\.text), ["Allowance Bar"])
        settings.setShowsInMenuBar(false, for: proxy.id)
        XCTAssertEqual(store.menuBarEntries.map(\.text), ["Allowance Bar"], "A row the user took out stays out")
    }

    @MainActor
    func testDiagnosticsLeaveOutProxyEmails() {
        let proxy = CLIProxyAccountProvider(login: CLIProxyLoginKey(kind: .codex, email: "secret@example.com"))

        XCTAssertEqual(Diagnostics.diagnosticsName(of: proxy), "Codex via CLIProxyAPI")
        XCTAssertEqual(Diagnostics.diagnosticsName(of: LocalAccountStub(id: "codex", email: nil)), "Codex")
    }

    @MainActor
    func testLoginsPersistAcrossLaunches() {
        let suite = "CLIProxyTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let logins = [CLIProxyLoginKey(kind: .gemini, email: "g@example.com", projectID: "p")]

        SettingsStore(defaults: defaults).cliProxyLogins = logins

        XCTAssertEqual(SettingsStore(defaults: defaults).cliProxyLogins, logins)
    }

    func testParseLoginsDecodesV8SignInFieldsAndDefaultsV0() throws {
        let v8 = Data("""
        {"files":[
          {"auth_index":"a","type":"claude","email":"a@example.com",
           "requires_sign_in":true,"unavailable":true,"status":"  error  ",
           "access_token_expires_at":"2026-12-17T15:00:00.500000-06:00"},
          {"auth_index":"b","type":"codex","email":"b@example.com",
           "requires_sign_in":true,"unavailable":false,"status":"   ",
           "access_token_expires_at":"not-a-date"},
          {"auth_index":"c","type":"gemini-cli","email":"c@example.com",
           "access_token_expires_at":"2026-12-17T15:00:00.1234567-06:00"}
        ]}
        """.utf8)
        let v8Accounts = try CLIProxyClient.parseLogins(v8, managementVersion: .v8)
        XCTAssertEqual(v8Accounts.count, 3)
        XCTAssertTrue(v8Accounts[0].requiresSignIn)
        XCTAssertTrue(v8Accounts[0].unavailable)
        XCTAssertEqual(v8Accounts[0].status, "error")
        let expectedBase = try XCTUnwrap(ClaudeProxyQuota.date(fromISO8601: "2026-12-17T15:00:00-06:00"))
        XCTAssertEqual(try XCTUnwrap(v8Accounts[0].accessTokenExpiresAt).timeIntervalSince1970, expectedBase.timeIntervalSince1970 + 0.5, accuracy: 0.001)
        XCTAssertTrue(v8Accounts[1].requiresSignIn)
        XCTAssertFalse(v8Accounts[1].unavailable)
        XCTAssertNil(v8Accounts[1].status)
        XCTAssertNil(v8Accounts[1].accessTokenExpiresAt)
        XCTAssertNotNil(v8Accounts[2].accessTokenExpiresAt)

        let v0 = Data("""
        {"files":[{"auth_index":"c","type":"claude","email":"c@example.com"}]}
        """.utf8)
        let v0Accounts = try CLIProxyClient.parseLogins(v0, managementVersion: .v0)
        XCTAssertEqual(v0Accounts.count, 1)
        XCTAssertFalse(v0Accounts[0].requiresSignIn)
        XCTAssertFalse(v0Accounts[0].unavailable)
        XCTAssertNil(v0Accounts[0].status)
        XCTAssertNil(v0Accounts[0].accessTokenExpiresAt)
    }

    func testAccountIsSignedOutPredicate() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let cases: [(Bool, Bool, String?, Date?, Bool, String)] = [
            (true, true, nil, nil, true, "unavailable"),
            (true, false, "error", nil, true, "lowercase error status"),
            (true, false, "ERROR", nil, true, "uppercase ERROR status"),
            (true, false, " Error ", nil, true, "trimmed mixed-case error status"),
            (true, false, "active", now, true, "expiry equal to now"),
            (true, false, "active", now.addingTimeInterval(-1), true, "expiry before now"),
            (true, false, "active", now.addingTimeInterval(60), false, "unexpired active requiresSignIn"),
            (true, false, nil, nil, false, "nil status and expiry with requiresSignIn"),
            (false, true, "error", now.addingTimeInterval(-60), false, "requiresSignIn false ignores all signals"),
        ]
        for (requiresSignIn, unavailable, status, expiresAt, expected, label) in cases {
            let account = CLIProxyClient.Account(
                authIndex: "idx",
                email: "a@example.com",
                disabled: false,
                requiresSignIn: requiresSignIn,
                unavailable: unavailable,
                status: status,
                accessTokenExpiresAt: expiresAt
            )
            XCTAssertEqual(account.isSignedOut(at: now), expected, label)
        }
    }

    func testSignedOutProxyRowsThrowWithoutAPICallsAcrossProvidersCacheHeadersAndRateLimit() async throws {
        let server = MockCLIProxyURLProtocol.server
        let sharedUsageCache = CLIProxyUsageCache()
        let claudeLogin = CLIProxyLoginKey(kind: .claude, email: "main@example.com")

        var healthyClaude = proxyRow(claudeLogin, cache: CLIProxyAccountCache())
        healthyClaude.usageCache = sharedUsageCache
        _ = try await healthyClaude.fetch()
        XCTAssertEqual(server.apiCalls().count, 2)

        server.reset()
        let freshQuota = quotaJSON(observedAgo: 60)
        let pastExpiry = ISO8601DateFormatter.plain.string(from: Date().addingTimeInterval(-60))
        server.responses["/v8/management/credentials"] = (200, """
        {"files":[
          {"auth_index":"idx-claude","type":"claude","email":"main@example.com","requires_sign_in":true,"unavailable":true,"quota":\(freshQuota)},
          {"auth_index":"idx-codex","type":"codex","email":"codex@example.com","requires_sign_in":true,"status":"ERROR",
           "id_token":{"chatgpt_account_id":"acct-codex","plan_type":"plus"}},
          {"auth_index":"idx-gem","type":"gemini-cli","email":"gem@example.com","project_id":"proj-gem",
           "requires_sign_in":true,"access_token_expires_at":"\(pastExpiry)"},
          {"auth_index":"idx-ag","type":"agy-pool","email":"ag@example.com","quota_plugin_id":"agy-pool",
           "requires_sign_in":true,"unavailable":true}
        ]}
        """)
        let rateLimits = ClaudeRateLimitGate()
        _ = await rateLimits.limited(ClaudeRateLimitGate.key(email: "main@example.com", fallback: ""), retryAfter: 600)

        var signedOutClaude = proxyRow(claudeLogin, cache: CLIProxyAccountCache())
        signedOutClaude.usageCache = sharedUsageCache
        signedOutClaude.claudeRateLimits = rateLimits
        signedOutClaude.modelLimits = await memoryWithoutModelLimits()

        let rows: [CLIProxyAccountProvider] = [
            signedOutClaude,
            proxyRow(CLIProxyLoginKey(kind: .codex, email: "codex@example.com", accountID: "acct-codex")),
            proxyRow(CLIProxyLoginKey(kind: .gemini, email: "gem@example.com", projectID: "proj-gem")),
            proxyRow(CLIProxyLoginKey(kind: .antigravity, email: "ag@example.com")),
        ]
        for row in rows {
            do {
                _ = try await row.fetch()
                XCTFail("Expected loginSignedOut for \(row.login.kind)")
            } catch let error as CLIProxyError {
                XCTAssertEqual(error, .loginSignedOut, "Unexpected error for \(row.login.kind)")
            }
        }
        XCTAssertTrue(server.apiCalls().isEmpty)
        XCTAssertTrue(server.requestLog().allSatisfy { $0 == "GET proxy.test/v8/management/credentials" })
    }

    func testClaudeLocalFallbackThrowsSignedOutWithoutAPICallsWhileValidLocalTokenStillWorks() async throws {
        let server = MockCLIProxyURLProtocol.server
        let freshQuota = quotaJSON(observedAgo: 60)
        server.responses["/v8/management/credentials"] = (200, """
        {"files":[
          {"auth_index":"idx-main","type":"claude","email":"main@example.com",
           "requires_sign_in":true,"unavailable":true,"quota":\(freshQuota)}
        ]}
        """)

        let expired = try makeProvider(expiresAt: 1, config: config, modelLimits: await memoryWithoutModelLimits())
        do {
            _ = try await expired.fetch()
            XCTFail("Expected loginSignedOut")
        } catch let error as CLIProxyError {
            XCTAssertEqual(error, .loginSignedOut)
        }
        XCTAssertTrue(server.apiCalls().isEmpty)
        XCTAssertTrue(server.directRequests.isEmpty)

        server.reset()
        server.responses["/v8/management/credentials"] = (200, """
        {"files":[
          {"auth_index":"idx-main","type":"claude","email":"main@example.com",
           "requires_sign_in":true,"unavailable":true,"quota":\(freshQuota)}
        ]}
        """)
        let futureExpiry = Date().addingTimeInterval(3_600).timeIntervalSince1970 * 1_000
        let valid = try makeProvider(expiresAt: futureExpiry, config: config, modelLimits: await memoryWithoutModelLimits())
        let usage = try await valid.fetch()
        XCTAssertEqual(usage.windows.map(\.usedPercent), [7])
        XCTAssertTrue(server.apiCalls().isEmpty)
        XCTAssertEqual(server.directRequests.count, 1)
    }

    func testActiveUnexpiredRequiresSignInLoginStillRequestsProfileAndUsage() async throws {
        let server = MockCLIProxyURLProtocol.server
        let futureExpiry = ISO8601DateFormatter.plain.string(from: Date().addingTimeInterval(3_600))
        server.responses["/v8/management/credentials"] = (200, """
        {"files":[
          {"auth_index":"idx-main","type":"claude","email":"main@example.com",
           "requires_sign_in":true,"unavailable":false,"status":"active","access_token_expires_at":"\(futureExpiry)"}
        ]}
        """)

        let usage = try await proxyRow(CLIProxyLoginKey(kind: .claude, email: "main@example.com")).fetch()

        XCTAssertEqual(usage.planName, "Pro")
        XCTAssertEqual(usage.windows.map(\.usedPercent), [42])
        let urls = server.apiCalls().compactMap { $0["url"] as? String }
        XCTAssertEqual(urls, [ClaudeProvider.profileURL.absoluteString, ClaudeProvider.usageURL.absoluteString])
    }

    func testDuplicateSelectionPrefersSignedInMatchAndSignedOutPluginNeverFallsBackToNative() async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let claudeLogin = CLIProxyLoginKey(kind: .claude, email: "dup@example.com")
        let signedOutClaude = CLIProxyClient.Account(
            kind: .claude, authIndex: "bad", email: "dup@example.com", disabled: false,
            requiresSignIn: true, unavailable: true
        )
        let healthyClaude = CLIProxyClient.Account(
            kind: .claude, authIndex: "good", email: "dup@example.com", disabled: false
        )
        for pair in [[signedOutClaude, healthyClaude], [healthyClaude, signedOutClaude]] {
            XCTAssertEqual(pair.preferredAccount(for: claudeLogin, now: now)?.authIndex, "good")
            XCTAssertEqual(
                ClaudeProvider.proxyAccount(in: pair, email: "dup@example.com", isDefaultAccount: false, now: now)?.authIndex,
                "good"
            )
        }

        let agLogin = CLIProxyLoginKey(kind: .antigravity, email: "ag@example.com")
        let signedOutPlugin = CLIProxyClient.Account(
            kind: .antigravity, authIndex: "plugin-bad", email: "ag@example.com", disabled: false,
            quotaPluginID: "agy-pool", isPooled: true, requiresSignIn: true, unavailable: true
        )
        let healthyPlugin = CLIProxyClient.Account(
            kind: .antigravity, authIndex: "plugin-good", email: "ag@example.com", disabled: false,
            quotaPluginID: "agy-pool", isPooled: true
        )
        let healthyNative = CLIProxyClient.Account(
            kind: .antigravity, authIndex: "native", email: "ag@example.com", disabled: false,
            projectID: "proj-ag"
        )
        for pair in [[signedOutPlugin, healthyPlugin], [healthyPlugin, signedOutPlugin]] {
            XCTAssertEqual(pair.preferredAccount(for: agLogin, now: now)?.authIndex, "plugin-good")
        }
        for pair in [[signedOutPlugin, healthyNative], [healthyNative, signedOutPlugin]] {
            XCTAssertEqual(pair.preferredAccount(for: agLogin, now: now)?.authIndex, "plugin-bad")
        }

        let server = MockCLIProxyURLProtocol.server
        let pluginJSON = #"{"auth_index":"plugin-bad","type":"agy-pool","email":"ag@example.com","quota_plugin_id":"agy-pool","requires_sign_in":true,"unavailable":true}"#
        let nativeJSON = #"{"auth_index":"native","type":"antigravity","email":"ag@example.com","project_id":"proj-ag"}"#
        for pair in [[pluginJSON, nativeJSON], [nativeJSON, pluginJSON]] {
            server.reset()
            server.responses["/v8/management/credentials"] = (200, #"{"files":[\#(pair.joined(separator: ","))]}"#)
            do {
                _ = try await proxyRow(agLogin).fetch()
                XCTFail("Signed-out plugin must not fall back to native Google")
            } catch let error as CLIProxyError {
                XCTAssertEqual(error, .loginSignedOut)
            }
            XCTAssertTrue(server.apiCalls().isEmpty)
            XCTAssertEqual(server.requestLog(), ["GET proxy.test/v8/management/credentials"])
        }
    }

    func testSignedOutCodexRenewalReturnsNilWithoutAPICalls() async {
        let server = MockCLIProxyURLProtocol.server
        server.responses["/v8/management/credentials"] = (200, """
        {"files":[
          {"auth_index":"idx-codex","type":"codex","email":"codex@example.com",
           "requires_sign_in":true,"unavailable":true,
           "id_token":{"chatgpt_account_id":"acct-signed-out","plan_type":"plus"}}
        ]}
        """)
        let login = CLIProxyLoginKey(kind: .codex, email: "codex@example.com", accountID: "acct-signed-out")

        let renewal = await proxyRow(login).codexRenewal()

        XCTAssertNil(renewal)
        XCTAssertTrue(server.apiCalls().isEmpty)
        XCTAssertEqual(server.requestLog(), ["GET proxy.test/v8/management/credentials"])
    }
}

/// A local account that reports an email after an optional delay.
private struct LocalAccountStub: UsageProvider {
    let id: String
    let email: String?
    var accountID: String?
    var balance: BalanceInfo?
    var extra: ExtraUsageInfo?
    var windows: [UsageWindow] = []
    var delay: TimeInterval = 0
    var displayName: String { "Codex" }
    var shortCode: String { "Cx" }
    var isDetected: Bool { true }

    func fetch() async throws -> ProviderUsage {
        if delay > 0 { try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) }
        var usage = ProviderUsage(planName: nil, windows: windows, asOf: Date(), balance: balance, accountEmail: email, accountID: accountID)
        usage.extraUsage = extra
        if extra != nil { usage.resetCreditExpirations = [nil] }
        return usage
    }
}

private actor LookupCounter {
    private(set) var count = 0

    func answer(_ plan: String?) -> String? {
        count += 1
        return plan
    }
}

private extension Date {
    var httpDate: String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        return formatter.string(from: self)
    }
}
