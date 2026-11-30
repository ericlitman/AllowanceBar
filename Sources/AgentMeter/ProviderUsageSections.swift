import SwiftUI

/// Where provider modules are shown. Both pack an account's limits two per
/// row; the dropdown stacks the modules, and the main window lays them out in
/// two columns.
enum ProviderModuleLayout {
    case dropdown
    case window
}

/// Every shown provider as a module: a platter with its badge, plan and
/// limits. Several accounts of one provider share one module.
struct ProviderUsageSections: View {
    @ObservedObject var store: UsageStore
    @ObservedObject var settings: SettingsStore
    var layout: ProviderModuleLayout = .dropdown

    var body: some View {
        let visible = store.visibleProviders
        if visible.isEmpty {
            Text(L("No providers enabled. Open Settings to turn some on."))
                .font(.callout.weight(.medium))
                .foregroundStyle(.secondary)
                .platter()
        } else {
            let groups = ProviderGroup.groups(visible)
            switch layout {
            case .dropdown:
                VStack(spacing: GlassStyle.inset) {
                    ForEach(groups) { module(for: $0) }
                }
            case .window:
                let columns = Self.columns(for: groups, states: store)
                HStack(alignment: .top, spacing: 8) {
                    ForEach(columns.indices, id: \.self) { index in
                        VStack(spacing: 8) {
                            ForEach(columns[index]) { module(for: $0) }
                        }
                        .frame(maxWidth: .infinity, alignment: .top)
                    }
                }
            }
        }
    }

    private func module(for group: ProviderGroup) -> some View {
        ProviderModule(group: group, store: store, settings: settings)
    }

    /// Splits modules into two columns of similar height, keeping their order
    /// within each column. Height is estimated from the rows each one shows.
    @MainActor
    static func columns(for groups: [ProviderGroup], states store: UsageStore) -> [[ProviderGroup]] {
        var columns: [[ProviderGroup]] = [[], []]
        var heights: [Int] = [0, 0]
        for group in groups {
            let rows = group.members.reduce(1) { total, provider in
                let usage = store.displayState(for: provider.id).usage
                let meterGroups = MeterGroup.groups(usage?.windows ?? [])
                let showsHeaders = meterGroups.count > 1
                let meterLines = meterGroups.reduce(0) { $0 + $1.estimatedLines(showsHeader: showsHeaders) }
                let hasCredits = usage?.resetCreditExpirations.contains { $0.map { $0 > Date() } ?? true } ?? false
                let lines = max(1, meterLines + (usage?.balance != nil ? 1 : 0)
                                + (usage?.extraUsage != nil ? 1 : 0) + (hasCredits ? 1 : 0))
                return total + lines + (group.members.count > 1 ? 1 : 0)
            }
            let target = heights[0] <= heights[1] ? 0 : 1
            columns[target].append(group)
            heights[target] += rows
        }
        return columns.filter { !$0.isEmpty }
    }
}

/// One provider's platter. A single account shows its limits under the
/// header; several accounts each add their name and limits.
struct ProviderModule: View {
    let group: ProviderGroup
    @ObservedObject var store: UsageStore
    @ObservedObject var settings: SettingsStore
    @Environment(\.openURL) private var openURL

    var body: some View {
        Group {
            if group.members.count == 1, let provider = group.members.first {
                singleAccount(provider)
            } else {
                severalAccounts
            }
        }
        .platter()
    }

    // MARK: Single account

    private func singleAccount(_ provider: any UsageProvider) -> some View {
        let state = state(for: provider)
        return VStack(alignment: .leading, spacing: 7) {
            HStack(alignment: .center, spacing: 6) {
                ProviderBadge(provider: provider, size: 18)
                VStack(alignment: .leading, spacing: 1) {
                    title(provider.displayName, url: provider.dashboardURL)
                    if provider is CodexProvider, let email = store.resolvedAccountEmail(for: provider),
                       !provider.displayName.localizedCaseInsensitiveContains(email) {
                        Text(email)
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
                .modifier(RenewalHover(text: renewalText(for: provider)))
                Spacer(minLength: 4)
                if let priority = priority(for: provider) {
                    ProxyPriorityCapsule(priority: priority)
                }
                if let plan = state.usage?.planName {
                    InfoChip(text: plan)
                }
            }
            ProviderStateContent(provider: provider, state: state, settings: settings)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(provider.displayName)
        .modifier(OptionalAccessibilityValue(value: state.sectionAccessibilityValue))
    }

    // MARK: Several accounts

    private var severalAccounts: some View {
        let usages = group.members.map { state(for: $0).usage }
        let sharedPlan = ProviderGroup.sharedPlan(of: usages)
        let labels = store.accountLabels(for: group)
        return VStack(alignment: .leading, spacing: 7) {
            HStack(alignment: .center, spacing: 6) {
                ProviderBadge(providerID: group.baseID, shortCode: group.baseShortCode, size: 18)
                title(group.baseName, url: group.members.lazy.compactMap(\.dashboardURL).first)
                Spacer(minLength: 4)
                if let sharedPlan {
                    InfoChip(text: sharedPlan)
                }
            }
            ForEach(group.members, id: \.id) { provider in
                if provider.id != group.members.first?.id {
                    Color.platterEdge.frame(height: 0.5).accessibilityHidden(true)
                }
                let label = labels[provider.id]
                AccountBlock(
                    provider: provider,
                    name: label?.name ?? provider.displayName,
                    detail: label?.detail,
                    state: state(for: provider),
                    plan: sharedPlan == nil ? state(for: provider).usage?.planName : nil,
                    priority: priority(for: provider),
                    renewalText: renewalText(for: provider),
                    settings: settings
                )
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(group.baseName)
    }

    // MARK: Shared

    private func state(for provider: any UsageProvider) -> ProviderState {
        store.displayState(for: provider.id)
    }

    private func renewalText(for provider: any UsageProvider) -> String? {
        SubscriptionRenewalInfo.hoverText(auto: store.subscriptionRenewal(for: provider),
                                          manual: settings.renewal(for: provider.id))
    }

    private func priority(for provider: any UsageProvider) -> ProxyPriority? {
        settings.showsProxyPriority ? store.proxyPriority(for: provider) : nil
    }

    /// The provider name. With a dashboard it is a plain button rather than a
    /// Link, so it reads as a title instead of an accent-colored link.
    @ViewBuilder
    private func title(_ name: String, url: URL?) -> some View {
        let text = Text(name)
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(.primary)
            .lineLimit(1)
        if let url {
            Button { openURL(url) } label: { text }
                .buttonStyle(.plain)
                .accessibilityAddTraits(.isLink)
                .help(url.host() ?? url.absoluteString)
        } else {
            text
        }
    }
}

/// One account inside a provider's module: its name, then its limits.
private struct AccountBlock: View {
    let provider: any UsageProvider
    let name: String
    let detail: String?
    let state: ProviderState
    /// Shown only when the group's accounts have different plans.
    let plan: String?
    let priority: ProxyPriority?
    let renewalText: String?
    @ObservedObject var settings: SettingsStore

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(name)
                    .font(.system(size: 12, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .layoutPriority(1)
                    .modifier(RenewalHover(text: renewalText))
                if let plan {
                    InfoChip(text: plan)
                }
                if let detail {
                    Text(detail)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: 4)
                if let priority {
                    ProxyPriorityCapsule(priority: priority)
                }
            }
            ProviderStateContent(provider: provider, state: state, settings: settings)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(provider.displayName)
        .modifier(OptionalAccessibilityValue(value: state.sectionAccessibilityValue))
    }
}

private struct RenewalHover: ViewModifier {
    let text: String?

    func body(content: Content) -> some View {
        if let text {
            content
                .help(text)
                .accessibilityHint(text)
        } else {
            content
        }
    }
}

/// A provider's limits, balance or status below its name.
private struct ProviderStateContent: View {
    let provider: any UsageProvider
    let state: ProviderState
    @ObservedObject var settings: SettingsStore

    var body: some View {
        switch state {
        case .loading:
            Text(L("Loading…"))
                .font(.callout.weight(.medium))
                .foregroundStyle(.secondary)
        case .error(let message):
            Label(message, systemImage: "exclamationmark.triangle.fill")
                .font(.callout.weight(.medium))
                .foregroundStyle(Color.warningText)
                .fixedSize(horizontal: false, vertical: true)
        case .ready(let usage):
            UsageMetersView(providerName: provider.displayName, usage: usage, settings: settings)
        case .stale(let usage, let error, let since):
            VStack(alignment: .leading, spacing: 8) {
                UsageMetersView(providerName: provider.displayName, usage: usage, settings: settings)
                    .opacity(0.55)
                VStack(alignment: .leading, spacing: 2) {
                    // "Stale since" is when fetching started to fail, not how
                    // old the numbers are.
                    Label(L("Stale since \(since.formatted(date: .omitted, time: .shortened))"), systemImage: "clock")
                        .font(.callout.weight(.medium))
                        .foregroundStyle(Color.warningText)
                    Text(error)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

}

/// The account's place in CLIProxyAPI's order of use, e.g. "Proxy #1".
struct ProxyPriorityCapsule: View {
    let priority: ProxyPriority

    var body: some View {
        Label(priority.label, systemImage: "arrow.triangle.branch")
            .labelStyle(.titleAndIcon)
            .font(.system(size: 10.5, weight: .medium))
            .monospacedDigit()
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, 6)
            .padding(.vertical, 1.5)
            .overlay(Capsule().strokeBorder(Color.platterEdge, lineWidth: 1))
            .help(priority.explanation)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(L("CLIProxyAPI order"))
            .accessibilityValue(priority.phrase)
    }
}

struct SubscriptionRenewalRow: View {
    let renewal: SubscriptionRenewal

    var body: some View {
        let next = renewal.nextRenewal(after: Date())
        let dateText = next.formatted(date: .abbreviated, time: .omitted)
        let statusText = renewal.needsReconfirmation ? L("(expected)") : L("(confirmed)")

        HStack(alignment: .firstTextBaseline, spacing: 5) {
            Image(systemName: "calendar")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text(String(format: L("Renews %@"), dateText))
                .font(.system(size: 12, weight: .medium))
            Text("\(renewal.platform.displayName) \(statusText)")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(L("Subscription renewal"))
        .accessibilityValue("\(dateText), \(renewal.platform.displayName), \(statusText)")
    }
}

struct OptionalAccessibilityValue: ViewModifier {
    let value: String?

    func body(content: Content) -> some View {
        if let value {
            content.accessibilityValue(value)
        } else {
            content
        }
    }
}

extension ProviderState {
    var sectionAccessibilityValue: String? {
        switch self {
        case .stale:
            return L("data is stale")
        case .error:
            return L("error")
        case .loading, .ready:
            return nil
        }
    }
}

private struct MeterGroup {
    let name: String?
    let windows: [UsageWindow]

    static func groups(_ windows: [UsageWindow]) -> [Self] {
        let grouped = Dictionary(grouping: windows, by: \.groupName)
        var seen = Set<String?>()
        return windows.compactMap { window in
            guard seen.insert(window.groupName).inserted else { return nil }
            return Self(name: window.groupName, windows: grouped[window.groupName] ?? [])
        }
    }

    func estimatedLines(showsHeader: Bool) -> Int {
        let rows = windows.count == 3 ? 1 : (windows.count + 1) / 2
        return rows + (showsHeader && name != nil ? 1 : 0)
    }
}

struct UsageMetersView: View {
    let providerName: String
    let usage: ProviderUsage
    @ObservedObject var settings: SettingsStore

    /// Data older than this gets its own "Data as of" line, e.g. limits
    /// CLIProxyAPI saw several minutes ago. Fresher data, including Codex's
    /// five-minute cache, is covered by the surface's single "Updated" time.
    static let asOfThreshold: TimeInterval = 6 * 60

    var body: some View {
        if usage.resetCreditExpirations.isEmpty {
            content(credits: nil)
        } else {
            TimelineView(.periodic(from: .now, by: 60)) { context in
                content(credits: ResetCreditText(expirations: usage.resetCreditExpirations, now: context.date))
            }
        }
    }

    private func content(credits: ResetCreditText?) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            if usage.windows.isEmpty && usage.balance == nil && usage.apiUsage == nil
                && usage.extraUsage == nil && credits == nil {
                Text(usage.note ?? L("No usage data"))
                    .font(.callout.weight(.medium))
                    .foregroundStyle(.secondary)
            }
            limits
            if let extra = usage.extraUsage {
                ExtraUsageMeter(extra: extra, direction: settings.countDirection)
            }
            if let apiUsage = usage.apiUsage {
                APIUsageRows(summary: apiUsage)
            } else if let balance = usage.balance {
                BalanceRow(providerName: providerName, balance: balance, settings: settings)
            }
            if let credits {
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Text(L("Banked resets:")).font(.system(size: 10.5, weight: .medium)).foregroundStyle(.secondary)
                    HStack(alignment: .firstTextBaseline, spacing: 0) {
                        ForEach(credits.items.indices, id: \.self) { index in
                            if index > 0 {
                                Text(verbatim: " · ")
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(.tertiary)
                            }
                            let item = credits.items[index]
                            if let tint = item.severity.textColor {
                                Text(item.label)
                                    .font(.system(size: 10.5, weight: .medium))
                                    .monospacedDigit()
                                    .foregroundStyle(tint)
                            } else {
                                Text(item.label)
                                    .font(.system(size: 10.5))
                                    .monospacedDigit()
                                    .foregroundStyle(.tertiary)
                            }
                        }
                    }
                    .lineLimit(1)
                }
                .help(credits.exactDates)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(L("Banked resets:"))
                .accessibilityValue(credits.exactDates)
            }
            if let asOf = usage.asOf, Date().timeIntervalSince(asOf) > Self.asOfThreshold {
                Text(usage.apiUsage == nil
                     ? L("Data as of \(asOf.formatted(date: .omitted, time: .shortened))")
                     : L("Last checked \(asOf.formatted(date: .omitted, time: .shortened))"))
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var limits: some View {
        let groups = MeterGroup.groups(usage.windows)
        let showsHeaders = groups.count > 1
        return ForEach(groups, id: \.name) { group in
            VStack(alignment: .leading, spacing: 2) {
                if showsHeaders, let name = group.name {
                    Text(name)
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(.secondary)
                }
                meters(group.windows)
            }
        }
    }

    @ViewBuilder
    private func meters(_ windows: [UsageWindow]) -> some View {
        if windows.count == 1, let window = windows.first {
            HStack(spacing: 12) {
                meter(window)
                Color.clear.frame(height: 1)
            }
        } else {
            ViewThatFits(in: .horizontal) {
                if windows.count == 3 {
                    grid(windows, columns: 3, resetBelow: true)
                }
                grid(windows, columns: 2, resetBelow: false)
                grid(windows, columns: 2, resetBelow: true)
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(windows.indices, id: \.self) { meter(windows[$0]) }
                }
            }
        }
    }

    private func grid(_ windows: [UsageWindow], columns: Int, resetBelow: Bool) -> some View {
        Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 6) {
            ForEach(Array(stride(from: 0, to: windows.count, by: columns)), id: \.self) { start in
                GridRow(alignment: .top) {
                    ForEach(start..<min(start + columns, windows.count), id: \.self) { index in
                        meter(windows[index], resetBelow: resetBelow)
                    }
                }
            }
        }
    }

    private func meter(_ window: UsageWindow, resetBelow: Bool = false) -> some View {
        WindowMeter(providerName: providerName, window: window, settings: settings, resetBelow: resetBelow)
    }
}

/// Usage reported by the Claude Console Admin API. These values are kept
/// separate from prepaid credits because the API does not report credit balance.
private struct APIUsageRows: View {
    let summary: APIUsageSummary

    private static let prepaidCreditsURL = URL(string: "https://platform.claude.com/settings/billing")!

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(L("Month to date (UTC)"))
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
            valueRow(label: L("API spending"), value: summary.costUSD.formatted(.currency(code: "USD")), prominent: true)
            valueRow(label: L("Input tokens"), value: summary.inputTokens.formatted())
            valueRow(label: L("Output tokens"), value: summary.outputTokens.formatted())
            valueRow(label: L("Cache read tokens"), value: summary.cacheReadTokens.formatted())
            valueRow(label: L("Cache creation tokens"), value: summary.cacheCreationTokens.formatted())
            if summary.isAwaitingCurrentDay() {
                Text(L("Today's totals are not yet fully reported by Anthropic."))
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityElement(children: .combine)
            }
            Text(L("Reports before \(summary.periodEnd.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened, timeZone: TimeZone(secondsFromGMT: 0)!))) UTC"))
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            valueRow(label: L("Prepaid credits"), value: L("Unavailable via API"))
            Link(L("View prepaid credits"), destination: Self.prepaidCreditsURL)
                .font(.system(size: 12, weight: .medium))
                .fixedSize(horizontal: false, vertical: true)
            Text(L("Reporting may lag the Anthropic website. Priority Tier costs excluded."))
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func valueRow(label: String, value: String, prominent: Bool = false) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(label)
                .font(.system(size: 12, weight: prominent ? .semibold : .medium))
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            Text(value)
                .font(.meterValue(size: prominent ? 15 : 12.5))
                .multilineTextAlignment(.trailing)
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(label)
        .accessibilityValue(value)
    }
}

struct ResetCreditText {
    struct Item: Equatable {
        let label: String
        let severity: UsageMeterSeverity
    }

    static let warningThreshold: TimeInterval = 10 * 24 * 3600
    static let criticalThreshold: TimeInterval = 72 * 3600

    let items: [Item]
    let durations: String
    let exactDates: String

    init?(expirations: [Date?], now: Date) {
        let dated = expirations.compactMap { $0 }.filter { $0 > now }.sorted()
        let dates: [Date?] = dated + expirations.filter { $0 == nil }
        guard !dates.isEmpty else { return nil }
        var entries = dates.prefix(4).map { date -> Item in
            guard let date else { return Item(label: L("No expiry"), severity: .normal) }
            let remaining = date.timeIntervalSince(now)
            let severity: UsageMeterSeverity = remaining < Self.criticalThreshold
                ? .critical
                : (remaining < Self.warningThreshold ? .warning : .normal)
            return Item(label: UsageWindow.shortDuration(until: date, now: now), severity: severity)
        }
        if dates.count > 4 { entries.append(Item(label: "+\(dates.count - 4)", severity: .normal)) }
        items = entries
        durations = entries.map(\.label).joined(separator: " · ")
        exactDates = dates.map { $0?.formatted(date: .complete, time: .standard) ?? L("No expiry") }.joined(separator: "\n")
    }
}

private struct ExtraUsageMeter: View {
    let extra: ExtraUsageInfo
    let direction: CountDirection

    var body: some View {
        let severity = UsageMeterSeverity.forPercent(extra.usedPercent)
        VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Text(L("Extra usage")).font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary)
                if let spend = extra.spendLabel {
                    Text(spend).font(.system(size: 10.5)).monospacedDigit().foregroundStyle(.tertiary)
                }
                Spacer(minLength: 4)
                SeverityValueLabel(text: direction.percentLabel(extra.usedPercent, menuBar: true),
                                   tint: severity.textColor, font: .meterValue(size: 12, weight: .semibold))
            }
            UsageMeterBar(percent: direction.displayPercent(extra.usedPercent), severity: severity)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(L("Extra usage"))
        .accessibilityValue([extra.spendLabel, direction.accessibilityPercentPhrase(extra.usedPercent),
                             severity.qualifier].compactMap { $0 }.joined(separator: ", "))
    }
}

private struct BalanceRow: View {
    let providerName: String
    let balance: BalanceInfo
    @ObservedObject var settings: SettingsStore

    private var isLowBalance: Bool {
        balance.kind == .remaining && balance.remaining < settings.balanceNotificationThreshold
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline) {
                Text(balance.isCredits ? L("Extra usage") : (balance.kind == .remaining ? L("Balance") : L("Usage")))
                    .font(.system(size: balance.isCredits ? 10.5 : 11.5, weight: .medium))
                    .foregroundStyle(.secondary)
                Spacer()
                if balance.isCredits {
                    Text(balance.display)
                        .font(.system(size: 10.5, weight: .regular))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .fixedSize()
                } else {
                    SeverityValueLabel(
                        text: balance.display,
                        tint: isLowBalance ? Color.warningText : nil,
                        plainColor: balance.kind == .spent ? .secondary : .primary,
                        font: .meterValue(size: 13, weight: .semibold)
                    )
                }
            }
            if balance.kind == .remaining, let used = balance.used {
                Text(L("\(balance.currencySymbol)\(BalanceInfo.format(used)) used all-time"))
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(balanceAccessibilityLabel)
        .accessibilityValue(balanceAccessibilityValue)
    }

    private var balanceAccessibilityLabel: String {
        if balance.isCredits { return String(format: L("%@, %@"), providerName, L("Extra usage")) }
        return String(format: L("%@ balance"), providerName)
    }

    private var balanceAccessibilityValue: String {
        var value = balance.accessibilityPhrase
        if isLowBalance {
            value = MenuBarAccessibilitySummary.appendQualifier(value, L("low balance"))
        }
        return value
    }
}

/// One limit: its name, reset and value on one line, the bar below. With
/// `resetBelow`, the reset moves under the bar, so three limits fit a row.
private struct WindowMeter: View {
    let providerName: String
    let window: UsageWindow
    @ObservedObject var settings: SettingsStore
    var resetBelow = false

    var body: some View {
        TimelineView(.periodic(from: .now, by: 30)) { context in
            meter(at: context.date)
        }
    }

    private func meter(at now: Date) -> some View {
        let severity = window.severity(now: now)
        let pace = settings.showsPace ? window.pace(now: now) : nil
        let reset = window.compactReset(style: settings.resetTimeStyle, prefixed: false, now: now)
        return VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Text(window.shortLabel)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .fixedSize()
                if !resetBelow {
                    resetAndPace(reset: reset, pace: pace)
                }
                Spacer(minLength: 4)
                SeverityValueLabel(
                    text: window.menuLabel(direction: settings.countDirection, showsPace: false),
                    tint: severity.textColor,
                    font: .meterValue(size: 12, weight: .semibold)
                )
            }
            UsageMeterBar(
                percent: window.barPercent(direction: settings.countDirection),
                severity: severity,
                paceMarkerPercent: settings.showsPace
                    ? settings.countDirection.paceMarkerPercent(for: window, now: now)
                    : nil
            )
            if resetBelow {
                resetAndPace(reset: reset, pace: pace)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(meterAccessibilityLabel)
        .accessibilityValue(window.accessibilityValue(
            direction: settings.countDirection, resetStyle: settings.resetTimeStyle, pace: pace, now: now
        ))
        .help(window.tooltip(pace: pace, direction: settings.countDirection, now: now))
    }

    @ViewBuilder
    private func resetAndPace(reset: String?, pace: UsagePace?) -> some View {
        if reset != nil || pace != nil {
            HStack(spacing: 3) {
                if let reset {
                    Text(reset)
                        .font(.system(size: 10.5))
                        .monospacedDigit()
                }
                if let pace {
                    Image(systemName: pace.symbolName)
                        .font(.system(size: 8, weight: .medium))
                }
            }
            .foregroundStyle(.tertiary)
            .lineLimit(1)
            .fixedSize()
        }
    }

    private var meterAccessibilityLabel: String {
        String(format: L("%@, %@"), providerName, window.label)
    }
}

extension UsageWindow {
    func tooltip(pace: UsagePace?, direction: CountDirection, now: Date) -> String {
        [
            detail,
            isDisabled ? L("Disabled") : nil,
            resetDescription(style: .absolute, now: now),
            pace.map { PaceDescription.tooltip(pace: $0, window: self, direction: direction, now: now) },
        ].compactMap { $0 }.joined(separator: "\n")
    }

    func accessibilityValue(direction: CountDirection, resetStyle: ResetTimeStyle, pace: UsagePace?, now: Date) -> String {
        [
            isDisabled ? L("Disabled") : direction.accessibilityPercentPhrase(usedPercent),
            resetDescription(style: resetStyle, now: now),
            severity(now: now).qualifier,
            pace?.phrase,
        ].compactMap { $0 }.joined(separator: ", ")
    }
}

/// Text that explains a window's pace in a tooltip.
enum PaceDescription {
    static func tooltip(pace: UsagePace, window: UsageWindow, direction: CountDirection, now: Date) -> String {
        guard let marker = direction.paceMarkerPercent(for: window, now: now) else { return pace.explanation }
        let value = Int(marker.rounded())
        let even = direction == .remaining
            ? L("Even pace: \(value)% left by now.")
            : L("Even pace: \(value)% used by now.")
        return "\(even) \(pace.explanation)"
    }
}
