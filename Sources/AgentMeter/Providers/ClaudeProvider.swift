import CryptoKit
import Foundation
import LocalAuthentication
import Security

/// Claude Code usage from Anthropic's OAuth usage endpoint, authenticated with
/// the token that the Claude CLI stores locally (credentials file or Keychain).
///
/// The token is read fresh on each fetch and never refreshed or written back to
/// disk by this app. Claude Code owns renewal of its shared credentials. When
/// that login is missing or expired and a CLIProxyAPI server is set up, usage
/// comes through the proxy instead (`CLIProxyClient`).
struct ClaudeProvider: AccountConfigurableProvider {
    var id = "claude"
    var displayName = "Claude"
    var shortCode = "Cl"

    var credentialsPath = NSHomeDirectory() + "/.claude/.credentials.json"
    var keychainService = "Claude Code-credentials"
    /// Claude Code's account file; its email picks the matching proxy login.
    var accountInfoPath = NSHomeDirectory() + "/.claude.json"
    var session: URLSession = HTTP.session
    var keychainReader: @Sendable (String) async throws -> Data? = {
        try await ClaudeKeychainReader.read(service: $0)
    }
    var proxyConfig: @Sendable () -> CLIProxyConfig? = { CLIProxyConfig.current() }
    var proxyAccountCache: CLIProxyAccountCache = .shared
    var proxyPlanCache: CLIProxyPlanCache = .shared
    var rateLimits: ClaudeRateLimitGate = .shared
    /// The account's usage request, shared with its proxy row.
    var usageRequests: ClaudeUsageRequests = .shared
    /// Per-model limits (Fable) that the proxy's headers may lack.
    var modelLimits: ClaudeModelLimitMemory = .shared

    static let plainUsageURL = URL(string: "https://api.anthropic.com/api/oauth/usage")!
    static let usageURL = plainUsageURL.appending(queryItems: [URLQueryItem(name: "cedar_ember", value: "1")])
    static let detectedCLIVersion: String = {
        let deadline = Date().addingTimeInterval(2)
        let executable = CommandLocator.resolve("claude", before: deadline)
        let output = executable.flatMap { CommandLocator.commandOutput($0, arguments: ["--version"], before: deadline) }
        return cliVersion(from: output)
    }()
    static let usageUserAgent = "claude-cli/\(detectedCLIVersion) (external, cli)"
    /// The account profile Claude Code reads; it names the login's plan.
    static let profileURL = URL(string: "https://api.anthropic.com/api/oauth/profile")!
    static let betaHeader = "oauth-2025-04-20"
    static let userAgent = "claude-code/\(detectedCLIVersion)"

    static func cliVersion(from output: String?) -> String {
        let text = output?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let pattern = #"^[0-9]+\.[0-9]+\.[0-9]+(?:-[0-9A-Za-z.-]+)?(?:\+[0-9A-Za-z.-]+)?(?=\s|$)"#
        guard let range = text.range(of: pattern, options: .regularExpression) else { return "2.1.332" }
        return String(text[range])
    }

    var isDetected: Bool {
        FileManager.default.fileExists(atPath: credentialsPath)
            || Self.keychainItemExists(service: keychainService)
            || CLIProxyConfig.isConfigured
    }

    var dashboardURL: URL? {
        URL(string: "https://claude.ai/settings/usage")
    }

    func fetch() async throws -> ProviderUsage {
        try await fetch(forceRefresh: false)
    }

    /// `forceRefresh` (the Refresh button) skips the two-minute cache of
    /// answers read through the proxy; recent proxy numbers still come first.
    func fetch(forceRefresh: Bool) async throws -> ProviderUsage {
        let fromHeaders = await proxyNumbers()
        if let fromHeaders, fromHeaders.isComplete { return fromHeaders.usage }
        do {
            var usage = try await fetchUsage(forceRefresh: forceRefresh)
            // The proxy login's email when there is one, as with the proxy's
            // numbers: they look the memory up with it, and the duplicate
            // proxy row stays hidden. It may differ from Claude Code's email
            // (`cliProxyClaudeEmails`).
            if let email = fromHeaders?.usage.accountEmail { usage.accountEmail = email }
            // A free plan's note isn't an answer from Anthropic: it must not
            // replace the remembered per-model limits.
            if usage.note == nil { await modelLimits.remember(usage, email: usage.accountEmail) }
            return usage
        } catch {
            // Recent numbers from the proxy beat an error; only their
            // per-model limits may be old.
            guard let fromHeaders else { throw error }
            await modelLimits.attempted(email: fromHeaders.usage.accountEmail)
            return fromHeaders.usage
        }
    }

    /// The usage endpoint, with this Mac's login or through the proxy.
    private func fetchUsage(forceRefresh: Bool) async throws -> ProviderUsage {
        var plan: String?
        let localError: ClaudeError
        do {
            let creds = try await loadCredentials()
            plan = creds.subscriptionType
            guard !creds.isExpired else { throw ClaudeError.refreshRequired }
            let response = try await Self.fetchUsage(
                accessToken: creds.accessToken,
                session: session,
                rateLimits: rateLimits,
                key: ClaudeRateLimitGate.key(
                    email: Self.accountEmail(atPath: accountInfoPath),
                    fallback: "local|" + id
                )
            )
            var usage = Self.usage(from: response, plan: creds.subscriptionType, now: Date())
            usage.accountEmail = Self.accountEmail(atPath: accountInfoPath)
            return usage
        } catch let error as ClaudeError where error.proxyCanHelp {
            localError = error
        }
        guard let config = proxyConfig() else { throw localError }
        let client = CLIProxyClient(config: config, session: session, claudeRateLimits: rateLimits)
        let account = try await proxyLogin(client)
        // The login's profile names its plan now; the plan saved with an
        // expired login may be out of date (a canceled Pro still says "pro").
        // It describes the proxy login only if it is the same account.
        let localEmail = Self.accountEmail(atPath: accountInfoPath)
        let samePlan = localEmail.map { $0.caseInsensitiveCompare(account.email) == .orderedSame } ?? false
        // Asked before the usage, never next to it: two requests at once from
        // one login can trip Anthropic's rate limit. Kept for hours.
        let proxyPlan = await Self.currentPlan(of: account, client: client, cache: proxyPlanCache, forceRefresh: forceRefresh)
        // The login list's own numbers, also when `proxyNumbers` gave up
        // waiting for a slow proxy.
        if Self.showsAsFree(plan: proxyPlan, hasRecentNumbers: account.claudeQuota?.isFresh() == true) {
            return Self.freePlanUsage(email: account.email, now: Date())
        }
        // Like the proxy's own rows: one usage request per account every two
        // minutes, so a short refresh interval doesn't trip Anthropic's limit.
        let response = try await usageRequests.response(
            for: client.claudeRateLimitKey(account),
            maxAge: forceRefresh ? 0 : ClaudeUsageRequests.proxyMaxAge
        ) { try await client.claudeUsage(account) }
        var usage = Self.usage(from: response, plan: proxyPlan ?? (samePlan ? plan : nil), now: Date())
        usage.accountEmail = account.email
        return usage
    }

    /// The plan word of an account without a subscription.
    static let freePlan = "free"

    /// A proxy login's plan. Refresh asks again when it says free, so an
    /// account that subscribes again doesn't wait hours for its limits.
    static func currentPlan(
        of account: CLIProxyClient.Account,
        client: CLIProxyClient,
        cache: CLIProxyPlanCache,
        forceRefresh: Bool
    ) async -> String? {
        let plan = await client.plan(for: account, cache: cache)
        guard forceRefresh, plan == freePlan else { return plan }
        return await client.plan(for: account, cache: cache, recheck: true)
    }

    /// Whether an account with `plan` shows the free-plan note instead of
    /// asking for its usage. Recent numbers from the proxy win: they come
    /// from Claude Code messages, which a free account can't send, so the
    /// remembered plan is out of date.
    static func showsAsFree(plan: String?, hasRecentNumbers: Bool) -> Bool {
        plan == freePlan && !hasRecentNumbers
    }

    /// An account without a paid plan: Anthropic refuses its usage request
    /// and Claude Code's own requests, so it has no limits to show.
    static func freePlanUsage(email: String?, now: Date) -> ProviderUsage {
        var usage = ProviderUsage(planName: freePlan.capitalized, windows: [], asOf: now, accountEmail: email)
        usage.note = L("Anthropic doesn't share Claude Code limits for free accounts")
        return usage
    }

    // MARK: - CLIProxyAPI

    /// How long a local account waits for the proxy's login list before it
    /// reads its usage the usual way.
    static let proxyNumbersWait: TimeInterval = 3

    /// The limits CLIProxyAPI saw on this account's last message, when they
    /// are recent (`ClaudeProxyQuota`). They cost Anthropic nothing, so they
    /// come before this Mac's login and the proxy's usage request. Nil
    /// without a proxy, a matching login or recent numbers, and when the
    /// proxy answers slowly or fails: then the usual sources follow. Not
    /// `isComplete` when they may lack the account's Fable limit
    /// (`ClaudeModelLimitMemory`).
    func proxyNumbers(now: Date = Date()) async -> (usage: ProviderUsage, isComplete: Bool)? {
        guard let config = proxyConfig() else { return nil }
        let client = CLIProxyClient(config: config, session: session, claudeRateLimits: rateLimits)
        let provider = self
        guard let account = await Deadline.value(within: Self.proxyNumbersWait, {
            try? await provider.proxyLogin(client, now: now)
        }), let quota = account.claudeQuota, quota.isFresh(now: now) else {
            return nil
        }
        // Claude Code's saved plan describes the proxy login only when it is
        // the same account; otherwise the login's profile names it.
        let localEmail = Self.accountEmail(atPath: accountInfoPath)
        let sameAccount = localEmail.map { $0.caseInsensitiveCompare(account.email) == .orderedSame } ?? false
        // A valid saved login's plan is current; an expired one's may not be
        // (a canceled Pro still says "pro"), so its profile names it then.
        let saved = sameAccount ? try? await loadCredentials() : nil
        var plan = saved?.isExpired == false ? saved?.subscriptionType : nil
        if plan == nil {
            plan = await client.plan(for: account, cache: proxyPlanCache) ?? saved?.subscriptionType
        }
        var numbers = await modelLimits.complete(quota, plan: plan, email: account.email, now: now)
        numbers.usage.accountEmail = account.email
        return numbers
    }

    /// The proxy login that matches this account.
    func proxyLogin(_ client: CLIProxyClient, now: Date = Date()) async throws -> CLIProxyClient.Account {
        let config = client.config
        let accounts = try await client.claudeAccounts(cache: proxyAccountCache)
        let email = config.claudeEmails[id] ?? Self.accountEmail(atPath: accountInfoPath)
        guard let account = Self.proxyAccount(in: accounts, email: email, isDefaultAccount: id == "claude", now: now) else {
            throw CLIProxyError.loginNotFound
        }
        guard !account.disabled else { throw CLIProxyError.loginDisabled }
        guard !account.isSignedOut(at: now) else { throw CLIProxyError.loginSignedOut }
        return account
    }

    /// The plan in an account profile, in the words Claude Code saves for a
    /// local login ("pro", "max", "team", …), so both read alike. The profile
    /// has no display name, so this follows CLIProxyAPI's dashboard: an active
    /// Team organization, then the account's own Max or Pro, then Free when
    /// both flags say no. The organization type counts only for Enterprise,
    /// which the flags don't cover, and when the flags are missing: a
    /// canceled Pro can keep "claude_pro" with both flags false.
    static func plan(fromProfile data: Data) -> String? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let organization = json["organization"] as? [String: Any]
        let account = json["account"] as? [String: Any]
        let type = (organization?["organization_type"] as? String)?.lowercased()
        let status = (organization?["subscription_status"] as? String)?.lowercased()
        if type == "claude_team", status == "active" { return "team" }
        let hasMax = account?["has_claude_max"] as? Bool
        let hasPro = account?["has_claude_pro"] as? Bool
        if hasMax == true { return "max" }
        if hasPro == true { return "pro" }
        if type == "claude_enterprise" { return "enterprise" }
        if hasMax == false, hasPro == false { return "free" }
        if hasMax == nil, hasPro == nil, let type, type.hasPrefix("claude_") {
            let plan = String(type.dropFirst("claude_".count))
            if !plan.isEmpty, plan != "team" { return plan }
        }
        return nil
    }

    /// Matches by email, ignoring case. Without an email, only the default
    /// account may use a proxy that holds a single Claude login.
    static func proxyAccount(
        in accounts: [CLIProxyClient.Account],
        email: String?,
        isDefaultAccount: Bool,
        now: Date = Date()
    ) -> CLIProxyClient.Account? {
        if let email = email?.trimmingCharacters(in: .whitespaces), !email.isEmpty {
            let matches = accounts.filter { $0.email.caseInsensitiveCompare(email) == .orderedSame }
            return matches.first { !$0.disabled && !$0.isSignedOut(at: now) }
                ?? matches.first { !$0.disabled }
                ?? matches.first
        }
        guard isDefaultAccount, accounts.count == 1 else { return nil }
        return accounts.first
    }

    /// `oauthAccount.emailAddress` from Claude Code's account file. Holds no
    /// credentials.
    static func accountEmail(atPath path: String) -> String? {
        struct AccountFile: Decodable {
            struct OAuthAccount: Decodable { let emailAddress: String? }
            let oauthAccount: OAuthAccount?
        }
        guard let data = FileManager.default.contents(atPath: path),
              let file = try? JSONDecoder().decode(AccountFile.self, from: data) else {
            return nil
        }
        return file.oauthAccount?.emailAddress
    }

    // MARK: - Credentials

    struct Credentials {
        var accessToken: String
        var refreshToken: String
        var expiresAt: Date?
        var subscriptionType: String?

        var isExpired: Bool {
            guard let expiresAt else { return false }
            // Treat credentials as expired a minute early to avoid racing the usage request.
            return expiresAt.timeIntervalSinceNow < 60
        }
    }

    private struct CredentialsFile: Decodable {
        struct OAuth: Decodable {
            let accessToken: String
            let refreshToken: String?
            let expiresAt: Double?
            let subscriptionType: String?
        }
        let claudeAiOauth: OAuth
    }

    func loadCredentials() async throws -> Credentials {
        if let data = FileManager.default.contents(atPath: credentialsPath),
           let creds = Self.decodeCredentials(data) {
            return creds
        }
        let keychainData: Data?
        do {
            keychainData = try await keychainReader(keychainService)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw ClaudeError.keychainUnavailable
        }
        if let data = keychainData,
           let creds = Self.decodeCredentials(data) {
            return creds
        }
        throw ClaudeError.notSignedIn
    }

    static func decodeCredentials(_ data: Data) -> Credentials? {
        guard let file = try? JSONDecoder().decode(CredentialsFile.self, from: data),
              let refresh = file.claudeAiOauth.refreshToken else {
            return nil
        }
        let expiresAt = file.claudeAiOauth.expiresAt.map {
            // Anthropic stores expiry in milliseconds since epoch.
            Date(timeIntervalSince1970: $0 / 1000)
        }
        return Credentials(
            accessToken: file.claudeAiOauth.accessToken,
            refreshToken: refresh,
            expiresAt: expiresAt,
            subscriptionType: file.claudeAiOauth.subscriptionType
        )
    }

    static func retryPlainUsage(status: Int, body: Data) -> Bool {
        guard status == 400 || status == 403 else { return false }
        let message = String(decoding: body, as: UTF8.self)
        return !message.contains("permission_error") && !message.contains("user:profile")
    }

    // MARK: - Networking

    /// Usage for one login. After a 429, `rateLimits` keeps `key` from
    /// asking again for a while.
    static func fetchUsage(
        accessToken: String,
        session: URLSession = HTTP.session,
        rateLimits: ClaudeRateLimitGate = .shared,
        key: String
    ) async throws -> UsageResponse {
        try await rateLimits.check(key)
        func send(_ url: URL, agent: String) async throws -> (Data, HTTPURLResponse) {
            var request = URLRequest(url: url)
            request.timeoutInterval = 20
            request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            request.setValue(betaHeader, forHTTPHeaderField: "anthropic-beta")
            request.setValue(agent, forHTTPHeaderField: "User-Agent")
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else { throw ClaudeError.badResponse }
            return (data, http)
        }
        var (data, http) = try await send(usageURL, agent: usageUserAgent)
        if retryPlainUsage(status: http.statusCode, body: data) {
            (data, http) = try await send(plainUsageURL, agent: userAgent)
        }
        if http.statusCode == 401 { throw ClaudeError.notSignedIn }
        if http.statusCode == 403, ClaudeRateLimitGate.isRefusal(data) {
            throw await rateLimits.unavailable(key)
        }
        if http.statusCode == 429 {
            let wait = ClaudeRateLimitGate.retryAfter(http.value(forHTTPHeaderField: "Retry-After"))
            throw await rateLimits.limited(key, retryAfter: wait)
        }
        guard http.statusCode == 200 else { throw ClaudeError.httpStatus(http.statusCode) }
        let usage = try JSONDecoder().decode(UsageResponse.self, from: data)
        await rateLimits.succeeded(key)
        return usage
    }

    // MARK: - Response mapping

    /// Windows are keyed dynamically; we pull the ones we display.
    struct UsageResponse: Decodable {
        struct Window: Decodable {
            let utilization: Double?
            let resetsAt: String?
            enum CodingKeys: String, CodingKey {
                case utilization
                case resetsAt = "resets_at"
            }
        }
        let fiveHour: Window?
        let sevenDay: Window?
        let sevenDayOpus: Window?
        var sevenDaySonnet: Window?
        var extraUsage: ExtraUsage?
        var cedarEmber: CedarEmber?

        struct ExtraUsage: Decodable {
            let isEnabled: Bool
            let monthlyLimit: Double?
            let usedCredits: Double?
            let utilization: Double?
            let currency: String?
            let userDisabled: Bool?
            let disabledReason: String?

            enum CodingKeys: String, CodingKey {
                case isEnabled = "is_enabled"
                case monthlyLimit = "monthly_limit"
                case usedCredits = "used_credits"
                case utilization, currency
                case userDisabled = "user_disabled"
                case disabledReason = "disabled_reason"
            }

            var info: ExtraUsageInfo? {
                let cap = monthlyLimit.flatMap { $0 > 0 ? $0 / 100 : nil }
                guard isEnabled || (userDisabled != true && cap != nil) else { return nil }
                let used = usedCredits.map { $0 / 100 }
                let calculated = used.flatMap { amount in cap.map { amount / $0 * 100 } }
                guard let percent = utilization ?? calculated else { return nil }
                return ExtraUsageInfo(used: used, limit: cap, usedPercent: min(100, max(0, percent)),
                                      currencyCode: currency ?? "USD")
            }
        }

        struct CedarEmber: Decodable {
            private struct Grant: Decodable {
                let resets_left: Int
                let starts_at: String?
                let ends_at: String?
                let paused: Bool?
                let label: String?
            }
            private enum Keys: CodingKey { case eligible, grants }
            private var grants: [Grant] = []

            init(from decoder: Decoder) throws {
                let values = try decoder.container(keyedBy: Keys.self)
                guard try values.decode(Bool.self, forKey: .eligible),
                      var list = try? values.nestedUnkeyedContainer(forKey: .grants) else { return }
                while !list.isAtEnd && list.currentIndex < 200 {
                    let element = try list.superDecoder()
                    if let grant = try? Grant(from: element) { grants.append(grant) }
                }
            }

            func expirations(now: Date) -> [Date?] {
                var dates: [Date?] = []
                for grant in grants where grant.paused != true && grant.resets_left > 0 {
                    if let raw = grant.starts_at {
                        guard let start = ClaudeProxyQuota.date(fromISO8601: raw), start <= now else { continue }
                    }
                    var expiry: Date?
                    if let raw = grant.ends_at {
                        guard let end = ClaudeProxyQuota.date(fromISO8601: raw), end > now else { continue }
                        expiry = end
                    }
                    dates += Array(repeating: expiry, count: min(grant.resets_left, 50 - dates.count))
                    if dates.count == 50 { break }
                }
                return dates
            }
        }

        /// Every limit again in a newer form. Only `weekly_scoped` entries
        /// are new: one per model with its own weekly limit (Fable).
        var limits: [Limit]? = nil

        enum CodingKeys: String, CodingKey {
            case fiveHour = "five_hour"
            case sevenDay = "seven_day"
            case sevenDayOpus = "seven_day_opus"
            case sevenDaySonnet = "seven_day_sonnet"
            case extraUsage = "extra_usage"
            case cedarEmber = "cedar_ember"
            case limits
        }

        /// One `limits` entry, e.g. `{"kind": "weekly_scoped", "percent":
        /// 73, "resets_at": "…", "scope": {"model": {"display_name":
        /// "Fable"}}}`. Decoding never fails: a field of an unexpected type
        /// is nil, so one odd entry can't hide the other limits.
        struct Limit: Decodable, Equatable {
            var kind: String?
            /// 0–100.
            var percent: Double?
            var resetsAt: Date?
            var modelName: String?

            init(kind: String?, percent: Double?, resetsAt: Date?, modelName: String?) {
                self.kind = kind
                self.percent = percent
                self.resetsAt = resetsAt
                self.modelName = modelName
            }

            private enum Keys: String, CodingKey {
                case kind, percent, scope, model
                case resetsAt = "resets_at"
                case displayName = "display_name"
            }

            init(from decoder: Decoder) throws {
                guard let container = try? decoder.container(keyedBy: Keys.self) else { return }
                kind = try? container.decode(String.self, forKey: .kind)
                percent = try? container.decode(Double.self, forKey: .percent)
                // An ISO 8601 date, or seconds since 1970 (Claude Code reads both).
                if let text = try? container.decode(String.self, forKey: .resetsAt) {
                    resetsAt = ISO8601DateFormatter.flexible.date(from: text) ?? ISO8601DateFormatter.plain.date(from: text)
                } else if let seconds = try? container.decode(Double.self, forKey: .resetsAt) {
                    resetsAt = Date(timeIntervalSince1970: seconds)
                }
                let model = (try? container.nestedContainer(keyedBy: Keys.self, forKey: .scope))
                    .flatMap { try? $0.nestedContainer(keyedBy: Keys.self, forKey: .model) }
                modelName = model.flatMap { try? $0.decode(String.self, forKey: .displayName) }
            }
        }
    }

    static func usage(from response: UsageResponse, plan: String?, now: Date) -> ProviderUsage {
        func window(_ w: UsageResponse.Window?, _ label: String, hours: Double, shortName: String? = nil) -> UsageWindow? {
            guard let w, let utilization = w.utilization else { return nil }
            let resetsAt = w.resetsAt.flatMap {
                ISO8601DateFormatter.flexible.date(from: $0) ?? ISO8601DateFormatter.plain.date(from: $0)
            }
            return UsageWindow(
                label: label,
                usedPercent: max(0, min(100, utilization)),
                resetsAt: resetsAt,
                duration: hours * 3600,
                shortName: shortName
            )
        }

        var windows = [
            window(response.sevenDay, L("Weekly limit"), hours: 7 * 24),
            window(response.fiveHour, L("5h limit"), hours: 5),
            window(response.sevenDayOpus, L("Weekly (Opus)"), hours: 7 * 24, shortName: "Opus"),
            window(response.sevenDaySonnet, L("Weekly (Sonnet)"), hours: 7 * 24, shortName: "Sonnet"),
        ].compactMap { $0 }
        for limit in response.limits ?? [] {
            guard limit.kind == "weekly_scoped",
                  let name = limit.modelName?.trimmingCharacters(in: .whitespaces), !name.isEmpty,
                  let percent = limit.percent else { continue }
            let scoped = modelWeeklyWindow(model: name, usedPercent: percent, resetsAt: limit.resetsAt)
            // The labels are the window's identity (alerts, dropdown rows).
            guard !windows.contains(where: { $0.shortName?.caseInsensitiveCompare(name) == .orderedSame }) else { continue }
            windows.append(scoped)
        }

        var usage = ProviderUsage(planName: plan?.capitalized, windows: windows, asOf: now)
        usage.extraUsage = response.extraUsage?.info
        usage.resetCreditExpirations = response.cedarEmber?.expirations(now: now) ?? []
        return usage
    }

    /// A model's own weekly limit, e.g. "Weekly (Fable)", shown as "Fable"
    /// where space is short.
    static func modelWeeklyWindow(model: String, usedPercent: Double, resetsAt: Date?) -> UsageWindow {
        UsageWindow(
            label: L("Weekly (\(model))"),
            usedPercent: max(0, min(100, usedPercent)),
            resetsAt: resetsAt,
            duration: 7 * 24 * 3600,
            shortName: model
        )
    }

    // MARK: - Keychain

    /// Claude Code names the Keychain item for a non-default
    /// `CLAUDE_CONFIG_DIR` with the first eight hex characters of the SHA-256
    /// of that folder's path. Undocumented; the credentials file in the
    /// folder is still read first.
    static func keychainService(configDirectory: URL) -> String {
        let path = configDirectory.standardizedFileURL.path
        let digest = SHA256.hash(data: Data(path.utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return "Claude Code-credentials-\(hex.prefix(8))"
    }

    static func keychainItemExists(service: String) -> Bool {
        let context = LAContext()
        context.interactionNotAllowed = true
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecReturnData as String: false,
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecUseAuthenticationContext as String: context,
        ]
        return SecItemCopyMatching(query as CFDictionary, nil) == errSecSuccess
    }
}

enum ClaudeError: LocalizedError {
    case notSignedIn
    case refreshRequired
    case keychainUnavailable
    /// `retryAt`: when this login asks Anthropic again.
    case rateLimited(retryAt: Date?)
    /// Anthropic refused the account's usage (HTTP 403), as it does for
    /// accounts without a paid plan. `retryAt`: when it asks again.
    case usageUnavailable(retryAt: Date)
    case badResponse
    case httpStatus(Int)

    var errorDescription: String? {
        switch self {
        case .notSignedIn: return L("Not signed in to Claude Code")
        case .refreshRequired: return L("Run Claude Code to renew its credentials, then refresh Allowance Bar")
        case .keychainUnavailable: return L("Could not read Claude Code credentials from Keychain. Unlock your login Keychain, then refresh Allowance Bar")
        case .rateLimited(let retryAt?):
            return L("Anthropic rate-limited the usage request. Trying again at \(retryAt.formatted(date: .omitted, time: .shortened))")
        case .rateLimited: return L("Anthropic rate-limited the usage request")
        case .usageUnavailable(let retryAt):
            return L("Anthropic doesn't share this account's usage. Trying again at \(retryAt.formatted(date: .omitted, time: .shortened))")
        case .badResponse: return L("Unexpected response from Anthropic")
        case .httpStatus(let code): return L("Anthropic returned HTTP \(code)")
        }
    }

    /// The local login can't be used, so a CLIProxyAPI login may stand in.
    var proxyCanHelp: Bool {
        switch self {
        case .notSignedIn, .refreshRequired, .keychainUnavailable: return true
        case .rateLimited, .usageUnavailable, .badResponse, .httpStatus: return false
        }
    }
}

extension ClaudeProvider.UsageResponse {
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        fiveHour = try values.decodeIfPresent(Window.self, forKey: .fiveHour)
        sevenDay = try values.decodeIfPresent(Window.self, forKey: .sevenDay)
        sevenDayOpus = try values.decodeIfPresent(Window.self, forKey: .sevenDayOpus)
        sevenDaySonnet = try? values.decode(Window.self, forKey: .sevenDaySonnet)
        limits = try values.decodeIfPresent([Limit].self, forKey: .limits)
        extraUsage = try? values.decode(ExtraUsage.self, forKey: .extraUsage)
        cedarEmber = try? values.decode(CedarEmber.self, forKey: .cedarEmber)
    }
}
