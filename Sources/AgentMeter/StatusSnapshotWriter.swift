import Foundation
import AgentMeterStatusKit

enum StatusSnapshotWriter {
    struct ProviderInput: Sendable {
        let id: String
        let displayName: String
        let state: ProviderState
        let accountEmail: String?
        let planType: String?
        let renewal: SubscriptionRenewal?
        let automaticRenewal: SubscriptionRenewalInfo?
        let proxyPriority: ProxyPriority?

        init(
            id: String,
            displayName: String,
            state: ProviderState,
            accountEmail: String? = nil,
            planType: String? = nil,
            renewal: SubscriptionRenewal? = nil,
            automaticRenewal: SubscriptionRenewalInfo? = nil,
            proxyPriority: ProxyPriority? = nil
        ) {
            self.id = id
            self.displayName = displayName
            self.state = state
            self.accountEmail = accountEmail
            self.planType = planType
            self.renewal = renewal
            self.automaticRenewal = automaticRenewal
            self.proxyPriority = proxyPriority
        }
    }

    nonisolated static func makeSnapshot(
        providers: [ProviderInput],
        appVersion: String,
        generatedAt: Date = Date()
    ) -> StatusSnapshot {
        StatusSnapshot(
            generatedAt: generatedAt,
            appVersion: appVersion,
            providers: providers.map { mapProvider($0, now: generatedAt) }
        )
    }

    nonisolated static func mapProvider(_ input: ProviderInput, now: Date = Date()) -> ProviderStatus {
        var status = mapState(input)
        status.renewal = mapRenewal(auto: input.automaticRenewal, manual: input.renewal, now: now)
        status.proxyPriority = input.proxyPriority.map {
            ProxyPriorityStatus(priority: $0.priority, place: $0.place, loginCount: $0.loginCount)
        }
        return status
    }

    nonisolated private static func mapState(_ input: ProviderInput) -> ProviderStatus {
        switch input.state {
        case .loading:
            return ProviderStatus(
                id: input.id,
                displayName: input.displayName,
                state: "loading",
                accountEmail: input.accountEmail,
                planType: input.planType
            )
        case .error(let message):
            return ProviderStatus(
                id: input.id,
                displayName: input.displayName,
                state: "error",
                error: ErrorRedaction.redact(message),
                accountEmail: input.accountEmail,
                planType: input.planType
            )
        case .ready(let usage):
            return providerStatus(
                id: input.id,
                displayName: input.displayName,
                state: "ready",
                usage: usage,
                accountEmail: input.accountEmail,
                planType: input.planType ?? usage.planName
            )
        case .stale(let usage, let error, let since):
            var status = providerStatus(
                id: input.id,
                displayName: input.displayName,
                state: "stale",
                usage: usage,
                accountEmail: input.accountEmail,
                planType: input.planType ?? usage.planName
            )
            status.staleSince = since
            status.error = ErrorRedaction.redact(error)
            return status
        }
    }

    nonisolated private static func providerStatus(
        id: String,
        displayName: String,
        state: String,
        usage: ProviderUsage,
        accountEmail: String?,
        planType: String?
    ) -> ProviderStatus {
        ProviderStatus(
            id: id,
            displayName: displayName,
            state: state,
            windows: usage.windows.map {
                WindowStatus(
                    label: $0.label,
                    usedPercent: $0.usedPercent,
                    resetsAt: $0.resetsAt
                )
            },
            balance: usage.balance.map(mapBalance),
            asOf: usage.asOf,
            accountEmail: accountEmail,
            planType: planType,
            apiUsage: usage.apiUsage.map(mapAPIUsage)
        )
    }

    nonisolated private static func mapAPIUsage(_ usage: APIUsageSummary) -> APIUsageStatus {
        APIUsageStatus(
            costUSD: usage.costUSD,
            inputTokens: usage.inputTokens,
            outputTokens: usage.outputTokens,
            cacheReadTokens: usage.cacheReadTokens,
            cacheCreationTokens: usage.cacheCreationTokens,
            periodStart: usage.periodStart,
            periodEnd: usage.periodEnd
        )
    }

    nonisolated private static func mapRenewal(
        auto: SubscriptionRenewalInfo?,
        manual: SubscriptionRenewal?,
        now: Date
    ) -> RenewalStatus? {
        guard let renewal = SubscriptionRenewalInfo.effectiveRenewal(auto: auto, manual: manual, now: now) else {
            return nil
        }
        return RenewalStatus(
            expectedAt: renewal.date,
            platform: renewal.platform.rawValue,
            confirmedAt: renewal.confirmedAt
        )
    }

    nonisolated private static func mapBalance(_ balance: BalanceInfo) -> BalanceStatus {
        BalanceStatus(
            amount: balance.remaining,
            currency: balance.currencySymbol,
            kind: balance.kind == .remaining ? "remaining" : "spent"
        )
    }

    @MainActor
    static func writeIfEnabled(
        store: UsageStore, settings: SettingsStore, to url: URL = StatusPaths.snapshotFileURL
    ) {
        guard settings.agentAccessEnabled else { return }

        let providers = store.visibleProviders.map { provider in
            let codexMeta = codexSnapshotMetadata(for: provider)
            let state = store.state(for: provider.id)
            // CLIProxyAPI rows always know their login's email.
            let proxyEmail = provider is CLIProxyAccountProvider ? state.usage?.accountEmail : nil
            return ProviderInput(
                id: provider.id,
                displayName: provider.displayName,
                state: state,
                accountEmail: codexMeta.accountEmail ?? proxyEmail,
                planType: codexMeta.planType,
                renewal: settings.renewal(for: provider.id),
                automaticRenewal: store.subscriptionRenewal(for: provider),
                proxyPriority: store.proxyPriority(for: provider)
            )
        }
        let snapshot = makeSnapshot(
            providers: providers,
            appVersion: appVersion
        )

        do {
            try write(snapshot, to: url)
        } catch {
            // Snapshot failures must never affect the menu bar app.
        }
    }

    @MainActor
    private static func codexSnapshotMetadata(for provider: any UsageProvider) -> (accountEmail: String?, planType: String?) {
        guard provider.id == "codex" || provider.id.hasPrefix("codex:") else {
            return (nil, nil)
        }
        let email = CodexAccountCache.shared.lastEmail(for: provider.id)
        let rawPlan = CodexAccountCache.shared.lastPlanType(for: provider.id)
        return (email, CodexPlan.displayName(rawPlan))
    }

    nonisolated static func write(_ snapshot: StatusSnapshot, to url: URL) throws {
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let data = try StatusJSON.encode(snapshot)
        try data.write(to: url, options: .atomic)
    }

    nonisolated static func deleteSnapshotFile() {
        try? FileManager.default.removeItem(at: StatusPaths.snapshotFileURL)
    }

    private static var appVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev"
    }
}
