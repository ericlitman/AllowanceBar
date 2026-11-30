import Foundation
import Combine
import AppKit
import AgentMeterStatusKit

/// Holds the latest usage for all providers and refreshes them on a timer,
/// plus a file watcher so Codex numbers update right after CLI activity.
@MainActor
final class UsageStore: ObservableObject {
    /// Per-provider state, keyed by provider id.
    @Published private(set) var states: [String: ProviderState] = [:]
    @Published var lastRefreshed: Date?

    @Published private(set) var providers: [any UsageProvider]
    /// The proxy's latest login list, for each row's place in its order of
    /// use. Kept when the proxy can't be reached; empty without a proxy.
    @Published var proxyAccounts: [CLIProxyClient.Account] = []
    private var renewalRefresh = 0
    @Published private var codexRenewals: [CLIProxyLoginKey: SubscriptionRenewalInfo] = [:]
    let settings: SettingsStore
    lazy var notificationManager = NotificationManager()

    private let codexReader = CodexUsageReader()
    private var timer: Timer?
    private var sessionWatcher: DispatchSourceFileSystemObject?
    private var watchedFile: URL?

    private var credentialsObserver: NSObjectProtocol?
    private var wakeObserver: NSObjectProtocol?
    private var refreshRequestObserver: NSObjectProtocol?
    private var accountsObserver: AnyCancellable?
    private var credentialGenerations: [String: Int] = [:]
    /// Nil when the provider list was injected (tests): the proxy's logins
    /// then never change it.
    private let proxyClient: (@Sendable () -> CLIProxyClient?)?
    private let snapshotURL: URL

    init(
        settings: SettingsStore,
        providers: [any UsageProvider]? = nil,
        proxyClient: (@Sendable () -> CLIProxyClient?)? = nil,
        snapshotURL: URL = StatusPaths.snapshotFileURL
    ) {
        self.settings = settings
        self.snapshotURL = snapshotURL
        if let proxyClient {
            self.proxyClient = proxyClient
        } else if providers == nil {
            self.proxyClient = { @Sendable in CLIProxyConfig.current().map { CLIProxyClient(config: $0) } }
        } else {
            self.proxyClient = nil
        }
        self.providers = providers ?? Self.defaultProviders(
            extraAccounts: settings.extraAccounts,
            proxyLogins: settings.cliProxyLogins
        )
        for provider in self.providers {
            states[provider.id] = .loading
        }
        refresh()
        rescheduleTimer()
        accountsObserver = settings.$extraAccounts
            .dropFirst()
            .removeDuplicates()
            .sink { [weak self] accounts in
                // @Published emits before the property changes, so use the value.
                self?.rebuildProviders(extraAccounts: accounts)
            }
        credentialsObserver = NotificationCenter.default.addObserver(
            forName: .providerCredentialsChanged,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
        refreshRequestObserver = NotificationCenter.default.addObserver(
            forName: .agentMeterRefreshRequested,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.refresh(forceRefresh: true) }
        }
    }

    nonisolated static var defaultProviders: [any UsageProvider] {
        defaultProviders(extraAccounts: [])
    }

    /// Base providers in display order, each followed by its extra accounts
    /// and then its CLIProxyAPI logins. Antigravity has no local provider, so
    /// its proxy logins follow Gemini's.
    nonisolated static func defaultProviders(
        extraAccounts: [ProviderAccountConfig],
        proxyLogins: [CLIProxyLoginKey] = []
    ) -> [any UsageProvider] {
        let bases: [any UsageProvider] = [
            CodexProvider(), CursorProvider(), ClaudeProvider(), ClaudeAPIProvider(), GeminiProvider(),
            MuseCodeProvider(), OpenRouterProvider(), DeepSeekProvider(), MoonshotProvider(),
            ZaiProvider(), VeniceProvider(),
        ]
        func proxyRows(_ baseID: String) -> [any UsageProvider] {
            proxyLogins
                .filter { $0.kind.baseProviderID == baseID }
                .map { CLIProxyAccountProvider(login: $0) }
        }
        return bases.flatMap { base -> [any UsageProvider] in
            var rows: [any UsageProvider] = [base]
            rows += extraAccounts
                .filter { $0.baseProviderID == base.id }
                .compactMap { $0.makeProvider() }
            rows += proxyRows(base.id)
            if base.id == "gemini" {
                rows += proxyRows(CLIProxyLoginKind.antigravity.baseProviderID)
            }
            return rows
        }
    }

    func rebuildProviders(
        extraAccounts: [ProviderAccountConfig]? = nil,
        proxyLogins: [CLIProxyLoginKey]? = nil,
        forceRefresh: Bool = false,
        refreshing: Bool = true
    ) {
        let newProviders = Self.defaultProviders(
            extraAccounts: extraAccounts ?? settings.extraAccounts,
            proxyLogins: proxyLogins ?? settings.cliProxyLogins
        )
        let oldIDs = Set(providers.map(\.id))
        let newIDs = Set(newProviders.map(\.id))
        providers = newProviders
        for removed in oldIDs.subtracting(newIDs) {
            states.removeValue(forKey: removed)
            CodexAccountCache.shared.clear(providerID: removed)
            MuseUsageCache.shared.clear(providerID: removed)
        }
        for added in newIDs.subtracting(oldIDs) {
            states[added] = .loading
        }
        if refreshing { refresh(forceRefresh: forceRefresh) }
    }

    deinit {
        timer?.invalidate()
        sessionWatcher?.cancel()
        if let credentialsObserver {
            NotificationCenter.default.removeObserver(credentialsObserver)
        }
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
        }
        if let refreshRequestObserver {
            NotificationCenter.default.removeObserver(refreshRequestObserver)
        }
    }

    func rescheduleTimer() {
        timer?.invalidate()
        timer = Timer.scheduledTimer(
            withTimeInterval: settings.refreshInterval,
            repeats: true
        ) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor in self.refresh() }
        }
    }

    /// Providers currently visible per settings (mode + detection). A
    /// CLIProxyAPI login left on Auto is hidden while an account on this Mac
    /// shows the same email for the same provider.
    var visibleProviders: [any UsageProvider] {
        let shown = providers.filter { settings.mode(for: $0.id).isVisible(detected: $0.isDetected) }
        let local = localAccountEmails(among: shown)
        let logins = proxyLogins
        return shown.filter { provider in
            guard let proxy = provider as? CLIProxyAccountProvider,
                  settings.mode(for: provider.id) == .auto else { return true }
            return Self.localDuplicate(of: proxy.login, in: local, logins: logins) == nil
        }
    }

    /// The name of the account on this Mac that a proxy row duplicates, if any.
    func localDuplicateName(of provider: any UsageProvider) -> String? {
        guard let proxy = provider as? CLIProxyAccountProvider else { return nil }
        let shown = providers.filter { settings.mode(for: $0.id).isVisible(detected: $0.isDetected) }
        return Self.localDuplicate(of: proxy.login, in: localAccountEmails(among: shown), logins: proxyLogins)
    }

    private var proxyLogins: [CLIProxyLoginKey] {
        providers.compactMap { ($0 as? CLIProxyAccountProvider)?.login }
    }

    /// How long a local account may fail (showing stale data) before its
    /// proxy row takes over. Short failures don't make rows come and go.
    static let localFailureGrace: TimeInterval = 10 * 60

    /// Email of every shown non-proxy account: from its latest data, or the
    /// last known one while it loads. An account in error, or stale for
    /// longer than `localFailureGrace`, has none, so its proxy row takes over.
    private func localAccountEmails(among shown: [any UsageProvider]) -> [LocalAccount] {
        let remembered = settings.localAccountEmails
        let now = Date()
        return shown.compactMap { provider in
            guard !(provider is CLIProxyAccountProvider) else { return nil }
            var usage: ProviderUsage?
            switch state(for: provider.id) {
            case .ready(let current): usage = current
            case .stale(let last, _, let since):
                usage = now.timeIntervalSince(since) < Self.localFailureGrace ? last : nil
            case .loading:
                guard let email = remembered[provider.id], !email.isEmpty else { return nil }
                return LocalAccount(providerID: provider.id, name: provider.displayName, email: email)
            case .error: usage = nil
            }
            guard let usage, let email = usage.accountEmail, !email.isEmpty else { return nil }
            return LocalAccount(providerID: provider.id, name: provider.displayName, email: email, planName: usage.planName)
        }
    }

    /// An account on this Mac, as the proxy-row dedupe sees it.
    struct LocalAccount: Sendable {
        let providerID: String
        let name: String
        let email: String
        /// Unknown while the account loads.
        var planName: String?
    }

    /// The local account that shows the same login as `login`, if any.
    ///
    /// The email must match. For Codex, one email can have several
    /// workspaces, so the plans must match too when both are known. When more
    /// than one proxy login fits a local account, it's unclear which one is
    /// the same, so none of them is hidden.
    nonisolated static func localDuplicate(
        of login: CLIProxyLoginKey,
        in local: [LocalAccount],
        logins: [CLIProxyLoginKey]
    ) -> String? {
        local.first { entry in
            fits(login, entry) && logins.filter { fits($0, entry) }.count <= 1
        }?.name
    }

    /// Whether `login` may be the same account as the local `entry`.
    nonisolated private static func fits(_ login: CLIProxyLoginKey, _ entry: LocalAccount) -> Bool {
        guard ProviderAccountConfig.baseProviderID(of: entry.providerID) == login.kind.baseProviderID,
              entry.email.caseInsensitiveCompare(login.email) == .orderedSame else { return false }
        guard let localPlan = entry.planName,
              let proxyPlan = CodexPlan.displayName(login.planType) else { return true }
        return localPlan.caseInsensitiveCompare(proxyPlan) == .orderedSame
    }

    /// The proxy login a local account shows, when exactly one fits it.
    nonisolated static func proxyLogin(
        for entry: LocalAccount,
        among logins: [CLIProxyLoginKey]
    ) -> CLIProxyLoginKey? {
        let fitting = logins.filter { fits($0, entry) }
        return fitting.count == 1 ? fitting[0] : nil
    }

    /// A row's place in CLIProxyAPI's order of use. Proxy rows use their own
    /// login; an account on this Mac uses the proxy login with its email, so
    /// the place shows even while the proxy row hides behind it.
    func proxyPriority(for provider: any UsageProvider) -> ProxyPriority? {
        let accounts = proxyAccounts
        guard !accounts.isEmpty else { return nil }
        if let proxy = provider as? CLIProxyAccountProvider {
            return ProxyPriority.of(proxy.login, in: accounts)
        }
        guard let local = localAccountEmails(among: [provider]).first,
              let login = Self.proxyLogin(for: local, among: CLIProxyLoginKey.keys(from: accounts)) else {
            return nil
        }
        return ProxyPriority.of(login, in: accounts)
    }

    func subscriptionRenewal(for provider: any UsageProvider) -> SubscriptionRenewalInfo? {
        if let renewal = state(for: provider.id).usage?.subscriptionRenewal { return renewal }
        guard let login = codexRenewalLogin(for: provider, among: proxyLogins) else { return nil }
        return codexRenewals[login] ?? state(for: login.providerID).usage?.subscriptionRenewal
    }

    private func codexRenewalLogin(
        for provider: any UsageProvider, among logins: [CLIProxyLoginKey]
    ) -> CLIProxyLoginKey? {
        guard ProviderAccountConfig.baseProviderID(of: provider.id) == "codex",
              let local = localAccountEmails(among: [provider]).first, local.planName != nil,
              let login = Self.proxyLogin(for: local, among: logins), login.planType != nil,
              settings.mode(for: login.providerID) != .off else { return nil }
        return login
    }

    private func refreshCodexDetails(
        forceRefresh: Bool, fetched: Set<String>,
        fetchedAccounts: [String: CLIProxyClient.Account], syncedAccounts: [CLIProxyClient.Account]
    ) async {
        renewalRefresh += 1
        let generation = renewalRefresh
        let visible = visibleProviders
        let logins = proxyLogins
        let matched = Set(visible.compactMap { codexRenewalLogin(for: $0, among: logins) })
        let readyProxyIDs = Set(visible.compactMap { provider -> String? in
            guard let row = provider as? CLIProxyAccountProvider, row.login.kind == .codex,
                  case .ready = state(for: row.id) else { return nil }
            return row.id
        })

        typealias Details = (
            login: CLIProxyLoginKey, credentialGeneration: Int, renewal: SubscriptionRenewalInfo?, credits: [Date?]?
        )
        var renewals: [CLIProxyLoginKey: SubscriptionRenewalInfo] = [:]
        var detailsChanged = false
        await withTaskGroup(of: Details.self) { group in
            for case let row as CLIProxyAccountProvider in providers {
                let needsCredits = readyProxyIDs.contains(row.id)
                guard needsCredits || matched.contains(row.login) else { continue }
                let credentialGeneration = credentialGenerations[row.id, default: 0]
                let recheck = forceRefresh && !fetched.contains(row.id)
                let account = fetchedAccounts[row.id] ?? syncedAccounts.first { !$0.disabled && row.login.matches($0) }
                group.addTask {
                    if needsCredits {
                        let details = await row.codexDetails(account: account, forceRefresh: recheck)
                        return (row.login, credentialGeneration, details?.renewal, details?.credits)
                    }
                    let renewal = await row.codexRenewal(account: account, forceRefresh: recheck)
                    return (row.login, credentialGeneration, renewal, nil)
                }
            }
            for await details in group {
                let id = details.login.providerID
                guard renewalRefresh == generation,
                      credentialGenerations[id, default: 0] == details.credentialGeneration,
                      providers.contains(where: { ($0 as? CLIProxyAccountProvider)?.login == details.login }) else {
                    continue
                }
                if matched.contains(details.login) { renewals[details.login] = details.renewal }
                if let credits = details.credits, case .ready(var current) = state(for: id),
                   current.subscriptionRenewal != details.renewal || current.resetCreditExpirations != credits {
                    current.subscriptionRenewal = details.renewal
                    current.resetCreditExpirations = credits
                    states[id] = .ready(current)
                    detailsChanged = true
                }
            }
        }
        guard renewalRefresh == generation else { return }
        if codexRenewals != renewals {
            codexRenewals = renewals
            detailsChanged = true
        }
        if detailsChanged {
            StatusSnapshotWriter.writeIfEnabled(store: self, settings: settings, to: snapshotURL)
        }
        for provider in visibleProviders
        where ProviderAccountConfig.baseProviderID(of: provider.id) == "codex" && settings.renewal(for: provider.id) != nil {
            notificationManager.notifyRenewalIfNeeded(
                provider: provider, settings: settings, automaticRenewal: subscriptionRenewal(for: provider)
            )
        }
    }

    func state(for providerID: String) -> ProviderState {
        states[providerID] ?? .loading
    }

    /// A replacement key may identify a different organization. Clear the old
    /// report and prevent an in-flight request from restoring it afterwards.
    func credentialDidChange(for providerID: String) {
        credentialsDidChange(for: [providerID])
    }

    /// Same as `credentialDidChange(for:)` for several providers, with one refresh.
    func credentialsDidChange(for providerIDs: [String]) {
        renewalRefresh += 1
        codexRenewals.removeAll()
        for providerID in providerIDs {
            credentialGenerations[providerID, default: 0] += 1
            states[providerID] = .loading
        }
        refresh()
    }

    func refresh(forceRefresh: Bool = false) {
        watchNewestCodexSession()
        lastRefreshed = Date()
        let generations = credentialGenerations
        Task {
            // The proxy's login list loads next to the fetches, so a slow or
            // unreachable proxy never delays the other rows.
            let sync = Task { await self.syncProxyLogins() }
            var fetched = Set<String>()
            var fetchedAccounts: [String: CLIProxyClient.Account] = [:]
            await fetchVisible(skipping: &fetched, accounts: &fetchedAccounts, forceRefresh: forceRefresh)
            DebugLog.write("refresh: all done, writing snapshot")
            StatusSnapshotWriter.writeIfEnabled(store: self, settings: settings, to: snapshotURL)
            let change = await sync.value
            // Rows the new login list added.
            if change.rows {
                await fetchVisible(skipping: &fetched, accounts: &fetchedAccounts, forceRefresh: forceRefresh)
            }
            // New rows or new places in the proxy's order.
            if change.rows || change.priorities {
                StatusSnapshotWriter.writeIfEnabled(store: self, settings: settings, to: snapshotURL)
            }
            guard credentialGenerations == generations else { return }
            await refreshCodexDetails(
                forceRefresh: forceRefresh, fetched: fetched, fetchedAccounts: fetchedAccounts, syncedAccounts: change.accounts
            )
        }
    }

    /// Fetches every visible row not in `fetched`. A local account that fails
    /// can reveal its proxy row, so rows that become visible meanwhile are
    /// fetched too.
    private func fetchVisible(
        skipping fetched: inout Set<String>, accounts: inout [String: CLIProxyClient.Account], forceRefresh: Bool
    ) async {
        var pending = visibleProviders.filter { !fetched.contains($0.id) }
        while !pending.isEmpty {
            fetched.formUnion(pending.map(\.id))
            await withTaskGroup(of: (String, CLIProxyClient.Account?).self) { group in
                for provider in pending {
                    group.addTask {
                        let account = await self.refreshProvider(provider, forceRefresh: forceRefresh)
                        DebugLog.write("refresh: \(provider.id) done")
                        return (provider.id, account)
                    }
                }
                for await (id, account) in group {
                    accounts[id] = account
                }
            }
            pending = visibleProviders.filter { !fetched.contains($0.id) }
        }
    }

    /// Updates the rows to match the proxy's logins. `rows` is true when the
    /// list changed and the rows were rebuilt; `priorities` when the login
    /// list changed in any way, priorities included. When the proxy can't be
    /// reached, the last known rows stay and show the error themselves.
    private func syncProxyLogins() async -> (rows: Bool, priorities: Bool, accounts: [CLIProxyClient.Account]) {
        guard let proxyClient else { return (false, false, []) }
        let logins: [CLIProxyLoginKey]
        let accounts: [CLIProxyClient.Account]
        if let client = proxyClient() {
            guard let list = try? await client.logins() else { return (false, false, []) }
            accounts = list
            logins = CLIProxyLoginKey.keys(from: accounts)
        } else {
            accounts = []
            logins = []
        }
        // Priorities change without changing the rows.
        let accountsChanged = accounts != proxyAccounts
        if accountsChanged { proxyAccounts = accounts }
        guard logins != settings.cliProxyLogins else { return (false, accountsChanged, proxyAccounts) }
        settings.cliProxyLogins = logins
        rebuildProviders(proxyLogins: logins, refreshing: false)
        return (true, accountsChanged, proxyAccounts)
    }

    private func refreshProvider(_ provider: any UsageProvider, forceRefresh: Bool) async -> CLIProxyClient.Account? {
        let generation = credentialGenerations[provider.id, default: 0]
        do {
            let usage: ProviderUsage
            var proxyAccount: CLIProxyClient.Account?
            if let row = provider as? CLIProxyAccountProvider, row.login.kind == .codex {
                (usage, proxyAccount) = try await row.fetchWithAccount(forceRefresh: forceRefresh)
            } else {
                usage = try await provider.fetch(forceRefresh: forceRefresh)
            }
            guard credentialGenerations[provider.id, default: 0] == generation,
                  providers.contains(where: { $0.id == provider.id }) else { return nil }
            states[provider.id] = .ready(usage)
            if !(provider is CLIProxyAccountProvider), let email = usage.accountEmail,
               settings.localAccountEmails[provider.id] != email {
                settings.localAccountEmails[provider.id] = email
            }
            let automaticRenewal = subscriptionRenewal(for: provider)
            let deferManualRenewal = automaticRenewal == nil && settings.renewal(for: provider.id) != nil && (
                (provider as? CLIProxyAccountProvider)?.login.kind == .codex
                    || codexRenewalLogin(for: provider, among: proxyLogins) != nil
            )
            notificationManager.notifyIfNeeded(
                provider: provider,
                usage: usage,
                settings: settings,
                automaticRenewal: automaticRenewal,
                deferManualRenewal: deferManualRenewal
            )
            return proxyAccount
        } catch {
            guard credentialGenerations[provider.id, default: 0] == generation,
                  providers.contains(where: { $0.id == provider.id }) else { return nil }
            let previous = states[provider.id] ?? .loading
            states[provider.id] = ProviderState.nextState(
                after: previous,
                failure: ErrorRedaction.redact(error.localizedDescription),
                at: Date()
            )
            return nil
        }
    }

    private var titleProviders: [any UsageProvider] {
        let visible = visibleProviders
        let chosen = visible.filter { settings.showsInMenuBar($0.id) }
        guard chosen.isEmpty else { return chosen }
        // A Mac that reads every login through the proxy still gets usage
        // in the title: proxy rows nobody took out of it fill in.
        return visible.filter { $0 is CLIProxyAccountProvider && !settings.hasMenuBarChoice($0.id) }
    }

    /// Colored menu bar segments with per-provider severity.
    var menuBarEntries: [MenuBarEntry] {
        menuBarEntries(allWindows: settings.menuBarShowsAllLimits)
    }

    private func menuBarEntries(
        allWindows: Bool,
        showsPace: Bool = false,
        showsPriority: Bool = false
    ) -> [MenuBarEntry] {
        let providers = titleProviders
        guard !providers.isEmpty else { return [("Allowance Bar", .normal, nil)] }
        func entry(_ provider: any UsageProvider) -> MenuBarEntry {
            providerMenuBarEntry(for: provider, allWindows: allWindows, showsPace: showsPace, showsPriority: showsPriority)
        }

        switch settings.menuBarStyle {
        case .full:
            return providers.map(entry)
        case .compact:
            if let provider = mostConstrainedMenuBarProvider(from: providers) {
                return [entry(provider)]
            }
            return providers.map(entry)
        case .icon:
            return []
        }
    }

    /// The providers the nano Usage Details panel names: the menu bar's,
    /// with its own all-limits setting. With the icon-only menu bar style it
    /// falls back to every menu bar provider, since a lone icon would tell
    /// nothing.
    private var nanoProviders: [any UsageProvider] {
        let providers = titleProviders
        if settings.menuBarStyle == .compact, let provider = mostConstrainedMenuBarProvider(from: providers) {
            return [provider]
        }
        return providers
    }

    /// The menu bar text for the horizontal nano panel.
    var nanoEntries: [MenuBarEntry] {
        let providers = nanoProviders
        guard !providers.isEmpty else { return [("Allowance Bar", .normal, nil)] }
        return providers.map {
            providerMenuBarEntry(
                for: $0,
                allWindows: settings.nanoShowsAllLimits,
                showsPace: settings.nanoShowsPace,
                showsPriority: settings.nanoShowsProxyPriority
            )
        }
    }

    /// The vertical nano panel's accounts: the same providers, limits, pace
    /// arrows and proxy places as `nanoEntries`, with each limit as a meter.
    var nanoMeterEntries: [NanoMeterEntry] {
        let providers = nanoProviders
        guard !providers.isEmpty else {
            return [NanoMeterEntry(id: "app", providerID: nil, code: "Allowance Bar", windows: [],
                                   value: "", priority: nil, severity: .normal)]
        }
        let now = Date()
        return providers.map { provider in
            let providerState = state(for: provider.id)
            let windows = providerState.usage?.menuWindows(allWindows: settings.nanoShowsAllLimits) ?? []
            let value = windows.first.map {
                $0.menuLabel(direction: settings.countDirection, showsPace: settings.nanoShowsPace, now: now)
            } ?? providerSummaryText(for: providerState)
            return NanoMeterEntry(
                id: provider.id,
                providerID: provider.id,
                code: provider.shortCode,
                windows: windows,
                value: value,
                priority: settings.nanoShowsProxyPriority ? proxyPriority(for: provider)?.shortLabel : nil,
                severity: MenuBarTitleRenderer.severity(
                    for: providerState,
                    balanceThreshold: settings.balanceNotificationThreshold
                )
            )
        }
    }

    /// One menu-bar-style entry per visible provider for the compact Usage
    /// Details window. Unlike `menuBarEntries`, it ignores the menu bar style
    /// and per-provider menu bar visibility.
    var compactEntries: [CompactUsageEntry] {
        let showsPriority = settings.showsProxyPriority
        return visibleProviders.map { provider in
            let providerState = state(for: provider.id)
            return CompactUsageEntry(
                provider: provider,
                priority: showsPriority ? proxyPriority(for: provider) : nil,
                windows: providerState.usage?.windows ?? [],
                summary: providerSummaryText(for: providerState),
                severity: MenuBarTitleRenderer.severity(
                    for: providerState,
                    balanceThreshold: settings.balanceNotificationThreshold
                ),
                accessibilityLabel: MenuBarAccessibilitySummary.providerSegment(
                    displayName: provider.displayName,
                    state: providerState,
                    countDirection: settings.countDirection,
                    balanceThreshold: settings.balanceNotificationThreshold
                ),
                plan: providerState.usage?.planName
            )
        }
    }

    /// Worst severity across title providers (for icon-only menu bar style).
    var worstMenuBarSeverity: MenuBarSeverity {
        let providers = titleProviders
        guard !providers.isEmpty else { return .normal }

        let severities = providers.map {
            MenuBarTitleRenderer.severity(
                for: state(for: $0.id),
                balanceThreshold: settings.balanceNotificationThreshold
            )
        }
        return Self.worstSeverity(severities)
    }

    /// Menu bar text, e.g. "Cx 5% · Cu 20%". Only visible providers with menu-bar
    /// visibility appear; compact mode shows the single most constrained entry.
    var menuBarTitle: String {
        menuBarEntries.map(\.text).joined(separator: " · ")
    }

    /// Spoken summary for the raster menu bar title (VoiceOver).
    var menuBarAccessibilityDescription: String {
        accessibilityDescription(allWindows: settings.menuBarShowsAllLimits)
    }

    /// Spoken summary for the nano panel, matching `nanoEntries`.
    var nanoAccessibilityDescription: String {
        accessibilityDescription(
            allWindows: settings.nanoShowsAllLimits,
            includesPace: settings.nanoShowsPace,
            includesPriority: settings.nanoShowsProxyPriority
        )
    }

    private func accessibilityDescription(
        allWindows: Bool,
        includesPace: Bool = false,
        includesPriority: Bool = false
    ) -> String {
        MenuBarAccessibilitySummary.build(
            providers: menuBarSummaryProviders.map {
                MenuBarAccessibilitySummary.ProviderInput(
                    displayName: $0.displayName,
                    state: state(for: $0.id),
                    priority: includesPriority ? proxyPriority(for: $0) : nil
                )
            },
            countDirection: settings.countDirection,
            balanceThreshold: settings.balanceNotificationThreshold,
            allWindows: allWindows,
            includesPace: includesPace
        )
    }

    /// Providers included in the spoken menu bar summary (icon mode always lists all).
    private var menuBarSummaryProviders: [any UsageProvider] {
        let providers = titleProviders
        guard !providers.isEmpty else { return [] }

        switch settings.menuBarStyle {
        case .full, .icon:
            return providers
        case .compact:
            if let provider = mostConstrainedMenuBarProvider(from: providers) {
                return [provider]
            }
            return providers
        }
    }

    private func providerMenuBarEntry(
        for provider: any UsageProvider,
        allWindows: Bool,
        showsPace: Bool = false,
        showsPriority: Bool = false
    ) -> MenuBarEntry {
        let providerState = state(for: provider.id)
        var text = "\(provider.shortCode) \(providerSummaryText(for: providerState, allWindows: allWindows, showsPace: showsPace))"
        if showsPriority, let priority = proxyPriority(for: provider) {
            text += " \(priority.shortLabel)"
        }
        return (
            text,
            MenuBarTitleRenderer.severity(
                for: providerState,
                balanceThreshold: settings.balanceNotificationThreshold
            ),
            provider.id
        )
    }

    private func providerSummaryText(
        for state: ProviderState,
        allWindows: Bool = false,
        showsPace: Bool = false
    ) -> String {
        switch state {
        case .loading:
            return "…"
        case .error:
            return "!"
        case .ready(let usage), .stale(let usage, _, _):
            return usage.menuSummary(
                direction: settings.countDirection,
                allWindows: allWindows,
                showsPace: showsPace
            ) ?? "?"
        }
    }

    private func mostConstrainedMenuBarProvider(
        from providers: [any UsageProvider]
    ) -> (any UsageProvider)? {
        var bestPercent: (provider: any UsageProvider, used: Double)?
        var firstBalance: (provider: any UsageProvider, usage: ProviderUsage)?

        for provider in providers {
            guard let usage = state(for: provider.id).usage else { continue }
            if let worst = usage.worstWindow {
                if bestPercent == nil || worst.usedPercent > bestPercent!.used {
                    bestPercent = (provider, worst.usedPercent)
                }
            } else if usage.balance != nil, firstBalance == nil {
                firstBalance = (provider, usage)
            }
        }

        if let best = bestPercent {
            return best.provider
        }
        if let balance = firstBalance {
            return balance.provider
        }
        return nil
    }

    nonisolated private static func worstSeverity(_ severities: [MenuBarSeverity]) -> MenuBarSeverity {
        let rank: (MenuBarSeverity) -> Int = { severity in
            switch severity {
            case .critical: return 3
            case .warning: return 2
            case .stale: return 1
            case .normal: return 0
            }
        }
        return severities.max(by: { rank($0) < rank($1) }) ?? .normal
    }

    // MARK: - Codex session file watching

    /// Watches the newest rollout file so appended token_count events update the
    /// Codex meter immediately, without waiting for the next timer tick.
    private func watchNewestCodexSession() {
        let primaryCodex = providers.first { $0.id == "codex" }
        guard let primaryCodex,
              settings.mode(for: "codex").isVisible(detected: primaryCodex.isDetected),
              let newest = codexReader.recentSessionFiles(limit: 1).first,
              newest != watchedFile else {
            return
        }

        sessionWatcher?.cancel()
        sessionWatcher = nil
        watchedFile = nil

        let descriptor = open(newest.path, O_EVTONLY)
        guard descriptor >= 0 else { return }

        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: descriptor,
            eventMask: [.write, .extend, .delete, .rename],
            queue: .main
        )
        source.setEventHandler { [weak self] in
            guard let self else { return }
            Task { await self.refreshProvider(primaryCodex, forceRefresh: false) }
        }
        source.setCancelHandler {
            close(descriptor)
        }
        source.resume()
        sessionWatcher = source
        watchedFile = newest
    }
}

/// One segment of the menu bar text, e.g. "Cx 42%", with its severity and
/// the provider it describes (nil for the app-name placeholder).
typealias MenuBarEntry = (text: String, severity: MenuBarSeverity, providerID: String?)

/// One account in the vertical nano panel. It carries the same facts as the
/// account's segment of the horizontal text, e.g. "Cl 95%↘ (63%↘) #1".
struct NanoMeterEntry: Identifiable {
    let id: String
    /// Nil for the app-name placeholder.
    let providerID: String?
    /// The provider's short code, e.g. "Cl".
    let code: String
    /// The limits the horizontal text names, in its order; one meter each.
    let windows: [UsageWindow]
    /// The text's leading value, e.g. "95%↘", or the balance, "…" or "!"
    /// for providers without limits.
    let value: String
    /// Place in CLIProxyAPI's order of use, e.g. "#1".
    let priority: String?
    let severity: MenuBarSeverity
}

/// A provider's limit windows plus its menu-bar-style summary, e.g. "42%",
/// for the compact Usage Details window. The summary is shown for providers
/// without limit windows (balances, loading, errors).
struct CompactUsageEntry: Identifiable {
    let provider: any UsageProvider
    /// Place in CLIProxyAPI's order of use; nil when hidden or unknown.
    var priority: ProxyPriority? = nil
    let windows: [UsageWindow]
    let summary: String
    let severity: MenuBarSeverity
    let accessibilityLabel: String
    /// The plan, e.g. "Pro", shown on hover in the mini window.
    var plan: String? = nil

    var id: String { provider.id }
}
