import CoreFoundation
import CryptoKit
import Foundation

/// Identifies one login on the CLIProxyAPI server across refreshes. Holds no
/// credential; the proxy's `auth_index` is looked up fresh on each fetch.
struct CLIProxyLoginKey: Codable, Equatable, Hashable, Sendable {
    let kind: CLIProxyLoginKind
    let email: String
    /// Gemini only: CLIProxyAPI can hold one login per project for the same
    /// email, and each project has its own quota.
    let projectID: String?
    /// Codex only: the ChatGPT workspace. One email can sign in to a personal
    /// and a team workspace, and each has its own limits.
    let accountID: String?
    /// Codex only: the workspace's plan, used to tell which proxy login an
    /// account on this Mac matches. Not part of the row's id.
    let planType: String?

    init(
        kind: CLIProxyLoginKind,
        email: String,
        projectID: String? = nil,
        accountID: String? = nil,
        planType: String? = nil
    ) {
        self.kind = kind
        self.email = email
        self.projectID = kind == .gemini ? projectID : nil
        self.accountID = kind == .codex ? accountID : nil
        self.planType = kind == .codex ? planType : nil
    }

    init(account: CLIProxyClient.Account) {
        self.init(
            kind: account.kind,
            email: account.email,
            projectID: account.projectID,
            accountID: account.chatgptAccountID,
            planType: account.planType
        )
    }

    /// Stable id, e.g. `codex:proxy-1a2b3c4d5e6f`. The prefix before ":" is
    /// the base provider, so badges and per-provider rules treat the row like
    /// that provider's other accounts.
    var providerID: String {
        var parts = [kind.rawValue, email.lowercased(), projectID ?? ""]
        if let accountID { parts.append(accountID) }
        let digest = SHA256.hash(data: Data(parts.joined(separator: "\n").utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return "\(kind.baseProviderID):\(Self.idPrefix)\(hex.prefix(12))"
    }

    static let idPrefix = "proxy-"

    func matches(_ account: CLIProxyClient.Account) -> Bool {
        account.kind == kind
            && account.email.caseInsensitiveCompare(email) == .orderedSame
            && (projectID == nil || account.projectID == projectID)
            && (accountID == nil || account.chatgptAccountID == accountID)
    }

    /// One key per enabled login, in a steady order (kind, then email).
    /// Turned-off logins are left out: the user turned them off on the proxy.
    static func keys(from accounts: [CLIProxyClient.Account]) -> [CLIProxyLoginKey] {
        var seen = Set<String>()
        return accounts
            .filter { !$0.disabled }
            .map(CLIProxyLoginKey.init(account:))
            .sorted { lhs, rhs in
                let lhsOrder = CLIProxyLoginKind.allCases.firstIndex(of: lhs.kind) ?? 0
                let rhsOrder = CLIProxyLoginKind.allCases.firstIndex(of: rhs.kind) ?? 0
                if lhsOrder != rhsOrder { return lhsOrder < rhsOrder }
                let byEmail = lhs.email.localizedCaseInsensitiveCompare(rhs.email)
                if byEmail != .orderedSame { return byEmail == .orderedAscending }
                return (lhs.projectID ?? lhs.accountID ?? "") < (rhs.projectID ?? rhs.accountID ?? "")
            }
            .filter { seen.insert($0.providerID).inserted }
    }
}

extension Array where Element == CLIProxyClient.Account {
    func preferredAccount(for login: CLIProxyLoginKey, now: Date = Date()) -> Element? {
        let matches = filter { !$0.disabled && login.matches($0) }
        let plugins = matches.filter(\.hasEnabledAntigravityPlugin)
        if !plugins.isEmpty {
            return plugins.first { !$0.isSignedOut(at: now) } ?? plugins.first
        }
        let nonPlugins = matches.filter { !$0.requiresPluginQuota }
        if !nonPlugins.isEmpty {
            return nonPlugins.first { !$0.isSignedOut(at: now) } ?? nonPlugins.first
        }
        return matches.first { !$0.isSignedOut(at: now) } ?? matches.first
    }
}

/// One login on the CLIProxyAPI server shown as its own row: a Claude, Codex,
/// Antigravity or Gemini account that needs no setup in Allowance Bar.
///
/// Every request goes through the proxy's management API, which adds the
/// login's token on the proxy machine. No token reaches Allowance Bar.
struct CLIProxyAccountProvider: UsageProvider {
    let login: CLIProxyLoginKey
    var session: URLSession = HTTP.session
    var proxyConfig: @Sendable () -> CLIProxyConfig? = { CLIProxyConfig.current() }
    var accountCache: CLIProxyAccountCache = .shared
    var usageCache: CLIProxyUsageCache = .shared
    /// Per-model limits (Fable) that the proxy's headers may lack.
    var modelLimits: ClaudeModelLimitMemory = .shared
    var planCache: CLIProxyPlanCache = .shared
    var claudeRateLimits: ClaudeRateLimitGate = .shared
    /// A Claude login's usage request, shared with the same account's row
    /// on this Mac.
    var claudeUsageRequests: ClaudeUsageRequests = .shared

    init(login: CLIProxyLoginKey) {
        self.login = login
    }

    var id: String { login.providerID }
    var displayName: String { "\(login.kind.displayName) — \(login.email)" }

    var shortCode: String {
        let initial = login.email.trimmingCharacters(in: .whitespaces).prefix(1).uppercased()
        return login.kind.shortCode + initial
    }

    /// The row exists only while the proxy lists this login, so it is
    /// always detected. Removing the management key removes the rows.
    var isDetected: Bool { true }

    var credentialHelpText: String? {
        L("This account comes from CLIProxyAPI. Turn it off or remove it there to hide it here.")
    }

    var dashboardURL: URL? {
        switch login.kind {
        case .claude: return URL(string: "https://claude.ai/settings/usage")
        case .codex: return URL(string: "https://chatgpt.com/codex/settings/usage")
        case .antigravity: return URL(string: "https://antigravity.google")
        case .gemini: return URL(string: "https://aistudio.google.com/usage")
        }
    }

    func codexRenewal() async -> SubscriptionRenewalInfo? {
        guard login.kind == .codex, let config = proxyConfig() else { return nil }
        let client = CLIProxyClient(config: config, session: session)
        let now = Date()
        guard let accounts = try? await client.logins(cache: accountCache),
              let account = accounts.preferredAccount(for: login, now: now),
              !account.isSignedOut(at: now) else { return nil }
        return await client.codexRenewal(account)
    }

    func fetch() async throws -> ProviderUsage {
        try await fetch(forceRefresh: false)
    }

    func fetch(forceRefresh: Bool) async throws -> ProviderUsage {
        guard let config = proxyConfig() else { throw CLIProxyError.notConfigured }
        let client = CLIProxyClient(config: config, session: session, claudeRateLimits: claudeRateLimits)
        let accounts = try await client.logins(force: false, cache: accountCache)
        let now = Date()
        guard let account = accounts.preferredAccount(for: login, now: now) else {
            throw CLIProxyError.loginRemoved
        }
        if account.isSignedOut(at: now) { throw CLIProxyError.loginSignedOut }
        let cacheKey = config.identity + "|" + id + "|" + account.quotaCacheDiscriminator
        if !forceRefresh, let cached = await usageCache.usage(for: cacheKey) {
            return cached
        }
        let usage: ProviderUsage
        do {
            usage = try await Self.usage(
                for: account,
                client: client,
                planCache: planCache,
                modelLimits: modelLimits,
                usageRequests: claudeUsageRequests,
                forceRefresh: forceRefresh,
                now: now
            )
        } catch {
            await accountCache.recordFailure(error, for: config)
            throw error
        }
        await usageCache.store(usage, for: cacheKey)
        return usage
    }

    static func usage(
        for account: CLIProxyClient.Account,
        client: CLIProxyClient,
        planCache: CLIProxyPlanCache = .shared,
        modelLimits: ClaudeModelLimitMemory = .shared,
        usageRequests: ClaudeUsageRequests = .shared,
        forceRefresh: Bool = false,
        now: Date
    ) async throws -> ProviderUsage {
        if account.isSignedOut(at: now) { throw CLIProxyError.loginSignedOut }
        var usage: ProviderUsage
        switch account.kind {
        case .claude:
            // Before the usage, never next to it: two requests at once from
            // one login can trip Anthropic's rate limit. Kept for hours.
            let plan = await ClaudeProvider.currentPlan(of: account, client: client, cache: planCache, forceRefresh: forceRefresh)
            // Anthropic refuses a free account's usage request.
            let hasRecentNumbers = account.claudeQuota?.isFresh(now: now) == true
            if ClaudeProvider.showsAsFree(plan: plan, hasRecentNumbers: hasRecentNumbers) {
                return ClaudeProvider.freePlanUsage(email: account.email, now: now)
            }
            var fromHeaders: ProviderUsage?
            if let quota = account.claudeQuota, quota.isFresh(now: now) {
                // The proxy saw these limits on a recent message: nothing
                // goes to Anthropic's usage endpoint, unless they may lack
                // the login's Fable limit.
                let numbers = await modelLimits.complete(quota, plan: plan, email: account.email, now: now)
                fromHeaders = numbers.usage
                if numbers.isComplete {
                    usage = numbers.usage
                    break
                }
            }
            do {
                let response = try await usageRequests.response(
                    for: client.claudeRateLimitKey(account),
                    maxAge: forceRefresh ? 0 : ClaudeUsageRequests.proxyMaxAge
                ) { try await client.claudeUsage(account) }
                usage = ClaudeProvider.usage(from: response, plan: plan, now: now)
                await modelLimits.remember(usage, email: account.email, now: now)
            } catch {
                guard let fromHeaders else { throw error }
                await modelLimits.attempted(email: account.email, now: now)
                usage = fromHeaders
            }
        case .codex:
            async let renewal = client.codexRenewal(account)
            async let credits = client.codexResetCredits(account, forceRefresh: forceRefresh)
            let data = try await client.codexUsage(account)
            usage = try codexUsage(from: data, fallbackPlan: account.planType, now: now)
            usage.subscriptionRenewal = await renewal
            usage.resetCreditExpirations = await credits
            usage.accountID = account.chatgptAccountID
        case .antigravity:
            if account.requiresPluginQuota {
                let data = try await client.pluginQuota(account)
                usage = try antigravityUsage(from: data, allowMissingGroups: true, now: now)
                break
            }
            async let plan = client.plan(for: account, cache: planCache)
            let data = try await client.antigravityUsage(account)
            usage = try antigravityUsage(from: data, plan: await plan, now: now)
        case .gemini:
            async let plan = client.plan(for: account, cache: planCache)
            let data = try await client.geminiUsage(account)
            guard let response = try? JSONDecoder().decode(GeminiProvider.QuotaResponse.self, from: data) else {
                throw CLIProxyError.badResponse
            }
            usage = GeminiProvider.usage(from: response, plan: await plan, now: now)
        }
        usage.accountEmail = account.email
        return usage
    }

    // MARK: - Codex

    /// Parses ChatGPT's `wham/usage` answer. Windows are named by their
    /// length, as in the Codex CLI: a Pro plan may report only a weekly window.
    static func codexUsage(from data: Data, fallbackPlan: String?, now: Date) throws -> ProviderUsage {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw CLIProxyError.badResponse
        }
        let rateLimit = (json["rate_limit"] ?? json["rateLimit"]) as? [String: Any]
        var windows = codexWindows(rateLimit, group: nil, now: now)
        for case let entry as [String: Any] in json["additional_rate_limits"] as? [Any] ?? [] {
            let name = [entry["limit_name"], entry["metered_feature"]]
                .compactMap { ($0 as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .first { !$0.isEmpty }
            guard let name else { continue }
            windows += codexWindows(entry["rate_limit"] as? [String: Any], group: name, now: now)
        }

        var balance: BalanceInfo?
        if let credits = json["credits"] as? [String: Any],
           (credits["has_credits"] as? Bool) == true,
           (credits["unlimited"] as? Bool) != true,
           let amount = number(credits["balance"]) {
            balance = .credits(amount)
        }

        let plan = (json["plan_type"] as? String) ?? fallbackPlan
        return ProviderUsage(planName: CodexPlan.displayName(plan), windows: windows, asOf: now, balance: balance)
    }

    private static func codexWindows(_ rateLimit: [String: Any]?, group: String?, now: Date) -> [UsageWindow] {
        guard let rateLimit else { return [] }
        let blocked = (rateLimit["limit_reached"] as? Bool) == true || (rateLimit["allowed"] as? Bool) == false
        var windows: [UsageWindow] = []
        for key in ["primary_window", "secondary_window"] {
            guard let window = rateLimit[key] as? [String: Any] else { continue }
            let used = number(window["used_percent"]) ?? (blocked ? 100 : nil)
            guard let used else { continue }
            let seconds = number(window["limit_window_seconds"])
            let minutes = seconds.flatMap { Int(exactly: ($0 / 60).rounded()) } ?? 0
            let resetsAt = unixDate(window["reset_at"])
                ?? number(window["reset_after_seconds"]).map { now.addingTimeInterval($0) }
            windows.append(UsageWindow(
                label: [group, CodexUsageReader.windowLabel(minutes: minutes)].compactMap { $0 }.joined(separator: " · "),
                usedPercent: max(0, min(100, used)),
                resetsAt: resetsAt,
                duration: CodexUsageReader.windowDuration(minutes: minutes),
                shortName: group.map { _ in CodexUsageReader.windowLabel(minutes: minutes) },
                groupName: group
            ))
        }
        return CodexUsageReader.orderedWindows(windows)
    }

    // MARK: - Antigravity

    /// Parses `retrieveUserQuotaSummary`: groups of models (e.g. "Gemini
    /// Models"), each with a 5-hour and a weekly bucket.
    static func antigravityUsage(
        from data: Data,
        plan: String? = nil,
        allowMissingGroups: Bool = false,
        now: Date
    ) throws -> ProviderUsage {
        guard var json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw CLIProxyError.badResponse
        }
        if json["groups"] == nil, let nested = json["body"] as? [String: Any] {
            json = nested
        }
        if allowMissingGroups, json["groups"] == nil {
            return ProviderUsage(planName: nil, windows: [], asOf: now)
        }
        guard let groups = json["groups"] as? [[String: Any]] else { throw CLIProxyError.badResponse }

        var windows: [UsageWindow] = []
        for (groupIndex, group) in groups.enumerated() {
            let groupName = antigravityGroupName(
                (group["displayName"] ?? group["display_name"]) as? String,
                index: groupIndex
            )
            let header = groupName.caseInsensitiveCompare("Claude and GPT") == .orderedSame ? "Claude & GPT" : groupName
            let buckets = (group["buckets"] as? [[String: Any]] ?? [])
                .compactMap { bucket -> (order: Int, window: UsageWindow)? in
                    guard let remaining = fraction(bucket["remainingFraction"] ?? bucket["remaining_fraction"]) else {
                        return nil
                    }
                    let period = (bucket["window"] as? String)?.lowercased()
                    let (order, label, shortName, duration) = antigravityPeriod(
                        period,
                        name: (bucket["displayName"] ?? bucket["display_name"] ?? bucket["description"]) as? String
                    )
                    let reset = ((bucket["resetTime"] ?? bucket["reset_time"]) as? String).flatMap(isoDate)
                    return (order, UsageWindow(
                        label: "\(groupName) · \(label)",
                        usedPercent: max(0, min(100, 100 - remaining * 100)),
                        resetsAt: reset,
                        duration: duration,
                        shortName: shortName,
                        groupName: header,
                        detail: bucket["description"] as? String,
                        isDisabled: bucket["disabled"] as? Bool == true
                    ))
                }
                .sorted { $0.order < $1.order }
            windows += buckets.map(\.window)
        }
        return ProviderUsage(planName: plan, windows: windows, asOf: now)
    }

    static func antigravityGroupName(_ raw: String?, index: Int) -> String {
        var name = raw?.trimmingCharacters(in: .whitespaces) ?? ""
        for suffix in [" models", " model"] where name.lowercased().hasSuffix(suffix) {
            name = String(name.dropLast(suffix.count))
            break
        }
        name = name.trimmingCharacters(in: .whitespaces)
        return name.isEmpty ? L("Group \(index + 1)") : name
    }

    private static func antigravityPeriod(_ period: String?, name: String?) -> (Int, String, String, TimeInterval?) {
        switch period {
        case "weekly", "week":
            return (0, L("Weekly limit"), L("Week"), 7 * 24 * 3600)
        case "5h", "five-hour", "five_hour":
            return (1, L("5h limit"), L("5h"), 5 * 3600)
        default:
            var label = name?.trimmingCharacters(in: .whitespaces) ?? ""
            if label.lowercased().hasSuffix(" remaining") {
                label = String(label.dropLast(" remaining".count))
            }
            let title = label.isEmpty ? (period ?? L("Limit")) : label
            return (2, title, title, nil)
        }
    }

    // MARK: - Value parsing

    private static func number(_ value: Any?) -> Double? {
        switch value {
        case let number as NSNumber where CFGetTypeID(number) != CFBooleanGetTypeID(): return number.doubleValue
        case let string as String:
            guard let number = Double(string.trimmingCharacters(in: .whitespaces)), number.isFinite else { return nil }
            return number
        default: return nil
        }
    }

    /// 0...1, or a percent string such as "40%".
    private static func fraction(_ value: Any?) -> Double? {
        if let string = value as? String, string.hasSuffix("%") {
            return Double(string.dropLast()).map { $0 / 100 }
        }
        return number(value)
    }

    /// Seconds or milliseconds since 1970, told apart by size.
    private static func unixDate(_ value: Any?) -> Date? {
        guard let raw = number(value), raw > 0 else { return nil }
        return Date(timeIntervalSince1970: raw < 1e11 ? raw : raw / 1000)
    }

    private static func isoDate(_ value: String) -> Date? {
        ISO8601DateFormatter.flexible.date(from: value) ?? ISO8601DateFormatter.plain.date(from: value)
    }
}

typealias CLIProxyPlanCache = CLIProxyLookupCache<String>

actor CLIProxyLookupCache<Value: Sendable> {
    private let maxAge: TimeInterval
    private let keepsLastValueOnFailure: Bool
    static var retryAfter: TimeInterval { 15 * 60 }

    init(maxAge: TimeInterval = 6 * 3600, keepsLastValueOnFailure: Bool = true) {
        self.maxAge = maxAge
        self.keepsLastValueOnFailure = keepsLastValueOnFailure
    }

    private struct Entry {
        let value: Value?
        let nextCheck: Date
    }

    private var entries: [String: Entry] = [:]
    private var running: [String: Task<Value?, Never>] = [:]

    func value(
        for key: String,
        now: Date = Date(),
        recheck: Bool = false,
        lookup: @escaping @Sendable () async -> Value?
    ) async -> Value? {
        if !recheck, let entry = entries[key], now < entry.nextCheck { return entry.value }
        let previous = keepsLastValueOnFailure ? entries[key]?.value : nil
        if let task = running[key] { return await task.value ?? previous }
        let task = Task { await lookup() }
        running[key] = task
        let fresh = await task.value
        running[key] = nil
        let value = fresh ?? previous
        let wait = fresh == nil ? Self.retryAfter : maxAge
        entries[key] = Entry(value: value, nextCheck: now.addingTimeInterval(wait))
        return value
    }
}

extension CLIProxyLookupCache where Value == String {
    static let shared = CLIProxyPlanCache()
}

actor CLIProxyUsageCache {
    static let shared = CLIProxyUsageCache()
    static let maxAge: TimeInterval = 120

    private var entries: [String: (usage: ProviderUsage, at: Date)] = [:]

    func usage(for key: String, now: Date = Date()) -> ProviderUsage? {
        guard let entry = entries[key], now.timeIntervalSince(entry.at) < Self.maxAge else { return nil }
        return entry.usage
    }

    func store(_ usage: ProviderUsage, for key: String, now: Date = Date()) {
        entries[key] = (usage, now)
    }
}
