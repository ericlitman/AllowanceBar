import AppKit
import SwiftUI

/// The Usage Details window's views: full, mini, and the nano panel as a
/// line or standing on end.
enum UsageDetailsMode: CaseIterable {
    case full, mini, nano, nanoVertical

    var title: String {
        switch self {
        case .full: L("Full View")
        case .mini: L("Compact View")
        case .nano: L("Nano View")
        case .nanoVertical: L("Vertical Nano View")
        }
    }

    var help: String {
        switch self {
        case .full: L("Show every provider's limits, reset times and plans.")
        case .mini: L("Collapse into a small panel with each provider's limits.")
        case .nano: L("Shrink into a tiny panel with only the menu bar text.")
        case .nanoVertical: L("Stand the tiny panel on end for a side of the screen, with a meter for each limit.")
        }
    }

    /// The vertical nano view shows the nano symbol turned a quarter turn;
    /// SF Symbols has no horizontal "compress" symbol.
    var symbol: String {
        switch self {
        case .full: "list.bullet.rectangle"
        case .mini: "capsule"
        case .nano, .nanoVertical: "rectangle.compress.vertical"
        }
    }

    var symbolRotation: Angle {
        self == .nanoVertical ? .degrees(90) : .zero
    }

    /// The symbol, turned like `symbolRotation`, as an image for controls
    /// that draw it themselves, such as segmented pickers.
    var symbolImage: Image {
        guard self == .nanoVertical,
              let symbol = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) else {
            return Image(systemName: symbol)
        }
        let size = NSSize(width: symbol.size.height, height: symbol.size.width)
        let turned = NSImage(size: size, flipped: false) { rect in
            let transform = NSAffineTransform()
            transform.translateX(by: rect.midX, yBy: rect.midY)
            transform.rotate(byDegrees: -90)
            transform.translateX(by: -symbol.size.width / 2, yBy: -symbol.size.height / 2)
            transform.concat()
            symbol.draw(at: .zero, from: .zero, operation: .sourceOver, fraction: 1)
            return true
        }
        turned.isTemplate = true
        return Image(nsImage: turned)
    }
}

extension SettingsStore {
    var usageDetailsMode: UsageDetailsMode {
        get {
            if usageDetailsNano { return usageDetailsNanoVertical ? .nanoVertical : .nano }
            return usageDetailsCompact ? .mini : .full
        }
        set {
            switch newValue {
            case .full:
                usageDetailsNano = false
                usageDetailsCompact = false
            case .mini:
                usageDetailsNano = false
                usageDetailsCompact = true
            case .nano, .nanoVertical:
                usageDetailsNanoVertical = newValue == .nanoVertical
                usageDetailsNano = true
            }
        }
    }
}

struct UsageDetailsView: View {
    @ObservedObject var store: UsageStore
    @ObservedObject var settings: SettingsStore
    @State private var contentHeight: CGFloat?
    @State private var titleBarInset: CGFloat = 0
    @State private var isPointerInside = false
    /// The window keeps the nano panel's left edge in place, not its right
    /// one, because the panel sits in the left half of the screen.
    @State private var nanoAnchorsLeft = false
    @Environment(\.dismissWindow) private var dismissWindow

    var body: some View {
        Group {
            switch settings.usageDetailsMode {
            case .nano, .nanoVertical:
                // Pace arrows depend on the time, not only on refreshes, so
                // redraw every 30 seconds like the meters.
                TimelineView(.periodic(from: .now, by: 30)) { _ in
                    NanoUsageView(
                        entries: settings.usageDetailsNanoVertical ? [] : store.nanoEntries,
                        meterEntries: settings.usageDetailsNanoVertical ? store.nanoMeterEntries : [],
                        vertical: settings.usageDetailsNanoVertical,
                        anchorsLeft: nanoAnchorsLeft,
                        accessibilityDescription: store.nanoAccessibilityDescription,
                        settings: settings,
                        isPointerInside: isPointerInside,
                        close: { dismissWindow(id: "usage-details") }
                    )
                }
                .padding(.bottom, -titleBarInset)
            case .mini:
                CompactUsageView(
                    entries: store.compactEntries,
                    accountNames: accountNames,
                    settings: settings,
                    isPointerInside: isPointerInside,
                    close: { dismissWindow(id: "usage-details") }
                )
                // Give back the title bar space reserved while compact so
                // the window hugs its rows.
                .padding(.bottom, -titleBarInset)
            case .full:
                expandedContent
            }
        }
        // Liquid Glass behind the content. It fills the window, so the
        // window's own corners and outline shape every view, also the mini
        // and nano panels. Only the background extends under the expanded
        // window's title bar; its content stays in the normal safe area. The
        // window can be a little taller than its content (its minimum
        // height), so the glass also reaches past the content's
        // bottom edge; the window clips it. The nano window has no title bar
        // (see `WindowLevelSetter`), hence no corners of its own, so its
        // glass is rounded like the window corners macOS draws and ends at
        // the window's edges.
        .background(WindowGlassBackground(
            opacity: settings.usageDetailsBackgroundOpacity,
            cornerRadius: settings.usageDetailsNano ? 16 : 0
        ).padding(.bottom, settings.usageDetailsNano ? 0 : -8).ignoresSafeArea())
        .background(WindowLevelSetter(alwaysOnTop: settings.usageDetailsAlwaysOnTop,
                                      onAllSpaces: settings.usageDetailsOnAllSpaces,
                                      compact: settings.usageDetailsChromeless,
                                      anchorsBottomRight: settings.usageDetailsNano,
                                      onAnchorSideChange: { nanoAnchorsLeft = $0 },
                                      onPointerInsideChange: { isPointerInside = $0 },
                                      onTitleBarHeightChange: { titleBarInset = $0 }))
        // The compact and nano panels have no title bar controls; their own
        // hover controls replace the toolbar.
        .toolbar(settings.usageDetailsChromeless ? .hidden : .visible, for: .windowToolbar)
        .toolbar { windowOptions }
        .navigationSubtitle(updatedText)
    }

    private var updatedText: String {
        guard let refreshed = store.lastRefreshed else { return "" }
        return L("Updated \(refreshed.formatted(date: .omitted, time: .shortened))")
    }

    /// Names of accounts that share a provider, e.g. "Main", so the compact
    /// panel can tell three Claude rows apart.
    private var accountNames: [String: String] {
        var names: [String: String] = [:]
        for group in ProviderGroup.groups(store.visibleProviders) where group.members.count > 1 {
            let emails = group.members.reduce(into: [String: String]()) { result, provider in
                if let email = store.state(for: provider.id).usage?.accountEmail
                    ?? (provider as? CodexProvider)?.accountEmail {
                    result[provider.id] = email
                }
            }
            for (id, label) in group.accountLabels(emails: emails) {
                // An email names the default account; its first part is
                // enough to tell rows apart in the small panel.
                names[id] = label.name.split(separator: "@").first.map(String.init) ?? label.name
            }
        }
        return names
    }

    /// The window options and, at the far right as in the mini and nano
    /// panels, the view switcher. On macOS 26 and later each group shares one
    /// Liquid Glass capsule, like a floating toolbar.
    @ToolbarContentBuilder
    private var windowOptions: some ToolbarContent {
        if #available(macOS 26, *) {
            floatingToolbar
        } else {
            windowOptionsGroup
        }
    }

    /// The window's transparent title bar keeps the system from drawing its
    /// own toolbar glass, so each group carries its own glass capsule.
    @available(macOS 26, *)
    @ToolbarContentBuilder
    private var floatingToolbar: some ToolbarContent {
        ToolbarItem(placement: .primaryAction) {
            HStack(spacing: 2) {
                CompactControlButton(
                    title: L("Keep on Top"),
                    symbol: settings.usageDetailsAlwaysOnTop ? "pin.fill" : "pin",
                    isOn: settings.usageDetailsAlwaysOnTop,
                    help: L("Keep this window above other windows, even when you switch apps."),
                    large: true,
                    showsSelection: true
                ) { settings.usageDetailsAlwaysOnTop.toggle() }
                CompactControlButton(
                    title: L("Show on All Desktops"),
                    symbol: settings.usageDetailsOnAllSpaces
                        ? "rectangle.fill.on.rectangle.fill" : "rectangle.on.rectangle",
                    isOn: settings.usageDetailsOnAllSpaces,
                    help: L("Also show this window on every desktop and over full-screen apps. Requires Keep on Top."),
                    large: true,
                    showsSelection: true
                ) { settings.usageDetailsOnAllSpaces.toggle() }
                .disabled(!settings.usageDetailsAlwaysOnTop)
                BackgroundButton(
                    opacity: $settings.usageDetailsBackgroundOpacity,
                    compact: true,
                    large: true
                )
                CompactControlButton(
                    title: L("Refresh"),
                    symbol: "arrow.clockwise",
                    isOn: false,
                    large: true
                ) { store.refresh(forceRefresh: true) }
            }
            .padding(3)
            .glassEffect(.regular.interactive(), in: Capsule())
            // One toolbar item hosts several buttons; without its own label
            // the item's first label was read for every button.
            .accessibilityElement(children: .contain)
            .accessibilityLabel(L("Window Options"))
        }
        .sharedBackgroundVisibility(.hidden)
        ToolbarItem(placement: .primaryAction) {
            HStack(spacing: 2) {
                ForEach(UsageDetailsMode.allCases, id: \.self) { mode in
                    CompactControlButton(
                        title: mode.title,
                        symbol: mode.symbol,
                        isOn: settings.usageDetailsMode == mode,
                        help: mode.help,
                        large: true,
                        showsSelection: true,
                        symbolRotation: mode.symbolRotation
                    ) { settings.usageDetailsMode = mode }
                }
            }
            .padding(3)
            .glassEffect(.regular.interactive(), in: Capsule())
            .accessibilityElement(children: .contain)
            .accessibilityLabel(L("View"))
        }
        .sharedBackgroundVisibility(.hidden)
    }

    private var windowOptionsGroup: some ToolbarContent {
        ToolbarItemGroup(placement: .primaryAction) {
            WindowOptionButton(
                title: L("Keep on Top"),
                help: L("Keep this window above other windows, even when you switch apps."),
                offSymbol: "pin",
                onSymbol: "pin.fill",
                isOn: $settings.usageDetailsAlwaysOnTop
            )

            WindowOptionButton(
                title: L("Show on All Desktops"),
                help: L("Also show this window on every desktop and over full-screen apps. Requires Keep on Top."),
                offSymbol: "rectangle.on.rectangle",
                onSymbol: "rectangle.fill.on.rectangle.fill",
                isOn: $settings.usageDetailsOnAllSpaces
            )
            .disabled(!settings.usageDetailsAlwaysOnTop)

            BackgroundButton(
                opacity: $settings.usageDetailsBackgroundOpacity,
                compact: false
            )

            Button {
                store.refresh(forceRefresh: true)
            } label: {
                Label(L("Refresh"), systemImage: "arrow.clockwise")
            }
            .help(L("Refresh"))

            Picker(L("View"), selection: Binding(
                get: { settings.usageDetailsMode },
                set: { settings.usageDetailsMode = $0 }
            )) {
                ForEach(UsageDetailsMode.allCases, id: \.self) { mode in
                    Label { Text(mode.title) } icon: { mode.symbolImage }.tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .help(L("View"))
        }
    }

    private var expandedContent: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                ProviderUsageSections(store: store, settings: settings, layout: .window)
            }
            .padding(.horizontal, 14)
            .padding(.top, 4)
            .padding(.bottom, 14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background {
                GeometryReader { proxy in
                    Color.clear.preference(key: UsageDetailsContentHeightKey.self, value: proxy.size.height)
                }
            }
        }
        .onPreferenceChange(UsageDetailsContentHeightKey.self) { height in
            guard height > 0, contentHeight != height else { return }
            contentHeight = height
        }
        // The window fits its content (see `windowResizability(.contentSize)`)
        // and scrolls only when the content is taller than the screen allows.
        // Wide enough for two columns of modules, each with two limits per
        // row like the dropdown, and the toolbar with its four view buttons.
        .frame(minWidth: 780, idealWidth: 800, maxWidth: .infinity)
        .frame(height: min(contentHeight ?? 500, Self.maxHeight))
    }
}

/// The collapsed Usage Details window: a chrome-free glass panel with one
/// aligned row per limit window (e.g. 5h and weekly) for each provider.
/// Window controls appear while the pointer is over the panel, or always
/// with VoiceOver.
private struct CompactUsageView: View {
    let entries: [CompactUsageEntry]
    /// Account names for providers with several accounts, by provider ID.
    let accountNames: [String: String]
    @ObservedObject var settings: SettingsStore
    let isPointerInside: Bool
    let close: () -> Void
    @State private var isAdjustingOpacity = false
    @State private var labelWidth: CGFloat?
    @State private var nameWidth: CGFloat?
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOverEnabled

    private var showsControls: Bool {
        isPointerInside || isAdjustingOpacity || voiceOverEnabled
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(entries.enumerated()), id: \.element.id) { index, entry in
                // A hairline between accounts, so one account's rows don't
                // run into the next.
                if index > 0 {
                    Divider()
                        .padding(.leading, 24)
                        .padding(.vertical, 5)
                        .accessibilityHidden(true)
                }
                CompactProviderRow(
                    entry: entry,
                    accountName: accountNames[entry.provider.id],
                    settings: settings,
                    labelWidth: labelWidth,
                    nameWidth: nameWidth
                )
            }
        }
        // Size the name and label columns to their widest entry so bars sit
        // close to them and stay aligned across rows.
        .onPreferenceChange(CompactLabelWidthKey.self) { width in
            guard width > 0, labelWidth != width else { return }
            labelWidth = width
        }
        .onPreferenceChange(CompactNameWidthKey.self) { width in
            guard width > 0, nameWidth != width else { return }
            nameWidth = width
        }
        .padding(.horizontal, 14)
        .padding(.top, 12)
        .padding(.bottom, 12)
        .frame(minWidth: 300, alignment: .leading)
        .fixedSize()
        .overlay(alignment: .topTrailing) {
            controls
                .padding(6)
                .opacity(showsControls ? 1 : 0)
                .allowsHitTesting(showsControls)
                .animation(.easeOut(duration: 0.15), value: showsControls)
        }
        // The panel has no title bar, so it sits flush with the window edges.
        .ignoresSafeArea()
    }

    private var controls: some View {
        PanelControls(settings: settings, isAdjustingOpacity: $isAdjustingOpacity, close: close)
    }
}

/// The smallest Usage Details panel: only the menu bar text, e.g.
/// "Cx 50% · Cl 30%", each entry after a dot in its provider's color. The
/// vertical layout stands it on end for the side of the screen: each account
/// is a small stack with a meter per limit. While the pointer is over it, or
/// always with VoiceOver, the window controls appear above the text.
/// Dragging anywhere else moves it.
private struct NanoUsageView: View {
    let entries: [MenuBarEntry]
    let meterEntries: [NanoMeterEntry]
    let vertical: Bool
    /// Aligns the content with the window edge that stays in place.
    let anchorsLeft: Bool
    let accessibilityDescription: String
    @ObservedObject var settings: SettingsStore
    let isPointerInside: Bool
    let close: () -> Void
    @State private var isAdjustingOpacity = false
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOverEnabled

    private var showsControls: Bool {
        isPointerInside || isAdjustingOpacity || voiceOverEnabled
    }

    var body: some View {
        // The window keeps its bottom edge, and the side edge of the screen
        // half the panel sits in, in place (see `WindowLevelSetter`). The
        // content aligns with that side, so the text stays put and the
        // controls grow the panel upward and toward the middle.
        VStack(alignment: anchorsLeft ? .leading : .trailing, spacing: 6) {
            if showsControls {
                controls
            }
            Group {
                if vertical {
                    strip
                } else {
                    line
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(accessibilityDescription)
        }
        // Room around the text to grab the panel and drag it.
        .padding(.horizontal, vertical ? 8 : 14)
        .padding(.vertical, vertical ? 9 : 7)
        .fixedSize()
        // The panel has no title bar, so it sits flush with the window edges.
        .ignoresSafeArea()
    }

    private var controls: some View {
        PanelControls(
            settings: settings,
            isAdjustingOpacity: $isAdjustingOpacity,
            close: close,
            vertical: vertical
        )
        .controlSize(.small)
    }

    /// Same text as the menu bar title. Warning and critical entries take
    /// their severity color and symbol; severity is never shown by color alone.
    private var line: some View {
        HStack(spacing: 8) {
            ForEach(Array(entries.enumerated()), id: \.offset) { index, entry in
                if index > 0 {
                    Text(verbatim: "·").foregroundStyle(Color(nsColor: .tertiaryLabelColor))
                }
                HStack(spacing: 4) {
                    if let providerID = entry.providerID {
                        NanoDot(severity: entry.severity, providerID: providerID)
                    }
                    // The provider code stays plain; only the value takes
                    // the severity color, e.g. "Cl" then "18%↗".
                    let parts = Self.split(entry.text, hasProvider: entry.providerID != nil)
                    if let code = parts.code {
                        NanoCode(code: code, severity: entry.severity)
                    }
                    NanoValue(text: parts.value, severity: entry.severity)
                }
                // Entries never truncate; the panel grows to fit them.
                .fixedSize()
            }
        }
        .lineLimit(1)
    }

    /// One stack per account, top to bottom in the line's order, with a
    /// hairline between accounts.
    private var strip: some View {
        VStack(spacing: 6) {
            ForEach(Array(meterEntries.enumerated()), id: \.element.id) { index, entry in
                if index > 0 {
                    Divider().frame(width: 22)
                }
                NanoMeterStack(entry: entry, settings: settings)
            }
        }
        .lineLimit(1)
        .fixedSize()
    }

    /// "Cl 18%↗ #1" → code "Cl", value "18%↗ #1". Entries without a
    /// provider (the app name) stay whole.
    static func split(_ text: String, hasProvider: Bool) -> (code: String?, value: String) {
        guard hasProvider, let space = text.firstIndex(of: " ") else { return (nil, text) }
        return (String(text[..<space]), String(text[text.index(after: space)...]))
    }
}

/// One account in the vertical nano panel: its dot and code, a vertical
/// meter per limit with the even-pace marker, the leading value with its
/// pace arrow, and its place in CLIProxyAPI's order.
private struct NanoMeterStack: View {
    let entry: NanoMeterEntry
    @ObservedObject var settings: SettingsStore

    var body: some View {
        let now = Date()
        let direction = settings.countDirection
        VStack(spacing: 3) {
            HStack(spacing: 4) {
                if let providerID = entry.providerID {
                    NanoDot(severity: entry.severity, providerID: providerID)
                }
                NanoCode(code: entry.code, severity: entry.severity)
            }
            if !entry.windows.isEmpty {
                // Apart enough that neighboring pace markers don't touch.
                HStack(spacing: 3) {
                    ForEach(Array(entry.windows.enumerated()), id: \.offset) { _, window in
                        UsageMeterBar(
                            percent: direction.displayPercent(window.usedPercent),
                            severity: UsageMeterSeverity.forUsedPercent(window.usedPercent),
                            paceMarkerPercent: settings.nanoShowsPace
                                ? direction.paceMarkerPercent(for: window, now: now) : nil,
                            height: 5,
                            vertical: true
                        )
                        .frame(height: 30)
                    }
                }
                .opacity(entry.severity == .stale ? 0.5 : 1)
                .padding(.vertical, 1)
            }
            if !entry.value.isEmpty {
                NanoValue(text: entry.value, severity: entry.severity)
            }
            if let priority = entry.priority {
                Text(verbatim: priority)
                    .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
    }
}

/// The provider's dot; warning, critical and stale entries take their
/// severity's color instead.
private struct NanoDot: View {
    let severity: MenuBarSeverity
    let providerID: String

    var body: some View {
        Circle()
            .fill(color)
            .frame(width: 7, height: 7)
    }

    private var color: Color {
        switch severity {
        case .warning: Color(nsColor: .systemOrange)
        case .critical: Color(nsColor: .systemRed)
        case .stale: Color.secondary
        case .normal: ProviderBadge.color(for: providerID)
        }
    }
}

private struct NanoCode: View {
    let code: String
    let severity: MenuBarSeverity

    var body: some View {
        Text(verbatim: code)
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(severity == .stale ? .secondary : .primary)
    }
}

private struct NanoValue: View {
    let text: String
    let severity: MenuBarSeverity

    var body: some View {
        SeverityValueLabel(
            text: text,
            symbolName: severity.symbolName,
            tint: severity.textColor,
            plainColor: severity == .stale ? .secondary : .primary,
            font: .system(size: 12, weight: severity.isEmphasized ? .semibold : .regular).monospacedDigit(),
            symbolFont: .system(size: 10.5, weight: .semibold)
        )
    }
}

/// Hover controls shared by the compact and nano panels: the window options,
/// and the same view switcher as the full window's toolbar. The
/// vertical nano panel stands each group on end, so the controls fit its
/// narrow column instead of widening it.
private struct PanelControls: View {
    @ObservedObject var settings: SettingsStore
    @Binding var isAdjustingOpacity: Bool
    let close: () -> Void
    /// Stands each group on end, for the vertical nano panel.
    var vertical = false
    @Environment(\.controlSize) private var controlSize

    var body: some View {
        if vertical {
            HStack(alignment: .top, spacing: 4) { groups }
        } else {
            HStack(spacing: 4) { groups }
        }
    }

    @ViewBuilder
    private var groups: some View {
        glassGroup {
            windowOptions
        }
        glassGroup {
            ForEach(UsageDetailsMode.allCases, id: \.self) { mode in
                CompactControlButton(
                    title: mode.title,
                    symbol: mode.symbol,
                    isOn: settings.usageDetailsMode == mode,
                    help: mode.help,
                    showsSelection: true,
                    symbolRotation: mode.symbolRotation
                ) { settings.usageDetailsMode = mode }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(L("View"))
    }

    @ViewBuilder
    private var windowOptions: some View {
        CompactControlButton(title: L("Close"), symbol: "xmark", isOn: false, action: close)
        CompactControlButton(
            title: L("Keep on Top"),
            symbol: settings.usageDetailsAlwaysOnTop ? "pin.fill" : "pin",
            isOn: settings.usageDetailsAlwaysOnTop
        ) { settings.usageDetailsAlwaysOnTop.toggle() }
        CompactControlButton(
            title: L("Show on All Desktops"),
            symbol: settings.usageDetailsOnAllSpaces
                ? "rectangle.fill.on.rectangle.fill" : "rectangle.on.rectangle",
            isOn: settings.usageDetailsOnAllSpaces
        ) { settings.usageDetailsOnAllSpaces.toggle() }
        .disabled(!settings.usageDetailsAlwaysOnTop)
        BackgroundButton(
            opacity: $settings.usageDetailsBackgroundOpacity,
            compact: true,
            isPresented: $isAdjustingOpacity
        )
    }

    /// A row of buttons, or a column in the vertical nano panel, on its own
    /// glass capsule.
    @ViewBuilder
    private func glassGroup<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        let padding: CGFloat = controlSize == .small ? 2 : 3
        if vertical {
            glass(VStack(spacing: 2) { content() }.padding(padding))
        } else {
            glass(HStack(spacing: 2) { content() }.padding(padding))
        }
    }

    @ViewBuilder
    private func glass(_ buttons: some View) -> some View {
        if #available(macOS 26, *) {
            buttons.glassEffect(.regular.interactive(), in: Capsule())
        } else {
            buttons.background(.regularMaterial, in: Capsule())
        }
    }
}

private struct CompactControlButton: View {
    let title: String
    let symbol: String
    let isOn: Bool
    /// Tooltip; defaults to the title.
    var help: String?
    /// Larger symbols for the expanded window's floating toolbar.
    var large = false
    /// Marks the "on" state with a filled capsule behind the symbol.
    var showsSelection = false
    var symbolRotation: Angle = .zero
    let action: () -> Void
    @Environment(\.isEnabled) private var isEnabled
    /// `.small` in the nano panel.
    @Environment(\.controlSize) private var controlSize

    private var small: Bool { !large && controlSize == .small }

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: large ? 14 : small ? 10 : 12, weight: .semibold))
                .rotationEffect(symbolRotation)
                .frame(width: large ? 32 : small ? 17 : 20, height: large ? 28 : small ? 17 : 20)
                .background {
                    if showsSelection, isOn, isEnabled {
                        Capsule().fill(Color.primary.opacity(0.12))
                    }
                }
                .contentShape(Rectangle())
                .foregroundStyle(isOn && isEnabled ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
        }
        .buttonStyle(.plain)
        .help(help ?? title)
        .accessibilityLabel(title)
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }
}

private struct CompactProviderRow: View {
    let entry: CompactUsageEntry
    let accountName: String?
    @ObservedObject var settings: SettingsStore
    let labelWidth: CGFloat?
    let nameWidth: CGFloat?

    /// The account's name for providers with several accounts, the
    /// provider's name otherwise.
    private var name: String { accountName ?? entry.provider.displayName }

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            ProviderBadge(provider: entry.provider, size: 16)
                .padding(.top, 2)
            nameColumn
            if entry.windows.isEmpty {
                summary
            } else {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(entry.windows.enumerated()), id: \.offset) { _, window in
                        CompactWindowMeter(
                            providerName: entry.provider.displayName,
                            window: window,
                            settings: settings,
                            labelWidth: labelWidth
                        )
                    }
                }
            }
        }
    }

    /// The name, and the place in CLIProxyAPI's order (e.g. "#1") under it,
    /// or beside it when the account has a single row. The plan shows on hover.
    private var nameColumn: some View {
        Group {
            if entry.windows.count > 1 {
                VStack(alignment: .leading, spacing: 2) {
                    nameText.frame(height: 20)
                    priorityText.frame(height: 20)
                }
            } else {
                HStack(spacing: 6) {
                    nameText
                    priorityText
                }
                .frame(height: 20)
            }
        }
        .background {
            GeometryReader { proxy in
                Color.clear.preference(key: CompactNameWidthKey.self, value: proxy.size.width)
            }
        }
        .frame(width: nameWidth, alignment: .leading)
        .help(entry.plan.map { "\(name) · \($0)" } ?? name)
    }

    private var nameText: some View {
        Text(name)
            .font(.system(size: 12, weight: .semibold))
            .lineLimit(1)
            .truncationMode(.middle)
            // As wide as the name, up to 110 pt; longer names truncate.
            .frame(maxWidth: 110, alignment: .leading)
            .fixedSize()
    }

    @ViewBuilder
    private var priorityText: some View {
        if let priority = entry.priority {
            Text(verbatim: priority.shortLabel)
                .font(.system(size: 11.5, weight: .semibold).monospacedDigit())
                .foregroundStyle(.secondary)
                .help(priority.explanation)
                .accessibilityLabel(String(format: L("%@, %@"), entry.provider.displayName, L("CLIProxyAPI order")))
                .accessibilityValue(priority.phrase)
        }
    }

    /// Providers without limit windows: the balance or status after the name.
    private var summary: some View {
        HStack(spacing: 8) {
            Spacer(minLength: 12)
            SeverityValueLabel(
                text: entry.summary,
                symbolName: entry.severity.symbolName,
                tint: entry.severity.textColor,
                plainColor: entry.severity == .stale ? .secondary : .primary
            )
        }
        .frame(maxWidth: .infinity, minHeight: 20)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(entry.accessibilityLabel)
    }
}

extension MenuBarSeverity {
    var symbolName: String? {
        switch self {
        case .normal: nil
        case .warning: UsageMeterSeverity.warning.symbolName
        case .critical: UsageMeterSeverity.critical.symbolName
        case .stale: "clock"
        }
    }

    var textColor: Color? {
        switch self {
        case .normal, .stale: nil
        case .warning: .warningText
        case .critical: .criticalText
        }
    }

    var isEmphasized: Bool {
        self == .warning || self == .critical
    }
}

private struct CompactWindowMeter: View {
    let providerName: String
    let window: UsageWindow
    @ObservedObject var settings: SettingsStore
    let labelWidth: CGFloat?

    private static let barWidth: CGFloat = 84

    var body: some View {
        TimelineView(.periodic(from: .now, by: 30)) { context in
            meter(at: context.date)
        }
    }

    private func meter(at now: Date) -> some View {
        let severity = UsageMeterSeverity.forUsedPercent(window.usedPercent)
        let countDirection = settings.countDirection
        let pace = settings.showsPace ? window.pace(now: now) : nil
        return HStack(spacing: 8) {
            label
                .background {
                    GeometryReader { proxy in
                        Color.clear.preference(key: CompactLabelWidthKey.self, value: proxy.size.width)
                    }
                }
                .frame(width: labelWidth, alignment: .leading)
            UsageMeterBar(
                percent: window.isDisabled ? 0 : countDirection.displayPercent(window.usedPercent),
                severity: severity,
                paceMarkerPercent: settings.showsPace ? countDirection.paceMarkerPercent(for: window, now: now) : nil,
                height: 5
            )
            .frame(width: Self.barWidth)
            // Severity is never shown by color alone.
            SeverityValueLabel(
                text: window.menuLabel(direction: countDirection, showsPace: false, now: now),
                symbolName: severity.symbolName,
                tint: severity.textColor,
                font: .meterValue(size: 12)
            )
            .frame(width: 56, alignment: .trailing)
            // Its own column, so rows without a pace stay aligned.
            if settings.showsPace {
                ZStack(alignment: .leading) {
                    Color.clear
                    if let pace {
                        Image(systemName: pace.symbolName)
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(width: 10)
            }
            Text(verbatim: window.compactReset(style: settings.resetTimeStyle, prefixed: false, now: now) ?? "")
                .font(.system(size: 11, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .fixedSize()
                .frame(minWidth: 44, alignment: .leading)
        }
        .frame(height: 20)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(String(format: L("%@, %@"), providerName, window.label))
        .accessibilityValue(accessibilityValue(severity: severity, pace: pace, now: now))
        .help(tooltip(pace: pace, now: now))
    }

    /// The limit's short name, e.g. "5h" or "Week"; the account's name has
    /// its own column.
    private var label: some View {
        Text([window.groupName, window.shortLabel].compactMap { $0 }.joined(separator: " · "))
            .font(.system(size: 12, weight: .semibold))
            .lineLimit(1)
            .fixedSize()
    }

    private func tooltip(pace: UsagePace?, now: Date) -> String {
        let parts = [
            window.resetDescription(style: .absolute, now: now),
            pace.map { PaceDescription.tooltip(pace: $0, window: window, direction: settings.countDirection, now: now) },
        ]
        return parts.compactMap { $0 }.joined(separator: "\n")
    }

    private func accessibilityValue(severity: UsageMeterSeverity, pace: UsagePace?, now: Date) -> String {
        var value = settings.countDirection.accessibilityPercentPhrase(window.usedPercent)
        if let reset = window.resetDescription(style: .relative, now: now) {
            value = "\(value), \(reset)"
        }
        if let qualifier = severity.qualifier {
            value = MenuBarAccessibilitySummary.appendQualifier(value, qualifier)
        }
        if let pace {
            value = "\(value), \(pace.phrase)"
        }
        return value
    }
}

private struct CompactNameWidthKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

private struct CompactLabelWidthKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

/// A plain toolbar button that toggles a window option. Toolbar `Toggle`s draw
/// as filled accent-colored buttons when on; this keeps the standard toolbar
/// look and shows the state through a filled symbol in the primary color instead.
private struct WindowOptionButton: View {
    let title: String
    let help: String
    let offSymbol: String
    let onSymbol: String
    @Binding var isOn: Bool
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        Button {
            isOn.toggle()
        } label: {
            Label(title, systemImage: isOn ? onSymbol : offSymbol)
                .foregroundStyle(isOn && isEnabled ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
        }
        .help(help)
        .accessibilityValue(isOn ? L("On") : L("Off"))
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }
}

extension UsageDetailsView {
    /// Leaves room for the title bar and some margin on the current screen.
    static var maxHeight: CGFloat {
        max(200, (NSScreen.main?.visibleFrame.height ?? 820) - 120)
    }
}

private struct UsageDetailsContentHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

/// Adjusts the window background opacity. The toolbar and the compact panel's
/// hover controls each show one; content stays opaque as the glass fades.
private struct BackgroundButton: View {
    @Binding var opacity: Double
    let compact: Bool
    var large = false
    var isPresented: Binding<Bool>?
    @State private var localIsPresented = false

    private var presented: Binding<Bool> {
        isPresented ?? $localIsPresented
    }

    private var title: String {
        L("Opacity")
    }

    private var helpText: String {
        L("Adjust how see-through the window background is.")
    }

    var body: some View {
        Group {
            if compact {
                CompactControlButton(
                    title: title,
                    symbol: "circle.lefthalf.filled",
                    isOn: false,
                    help: large ? helpText : nil,
                    large: large
                ) {
                    presented.wrappedValue.toggle()
                }
            } else {
                Button {
                    presented.wrappedValue.toggle()
                } label: {
                    Label(title, systemImage: "circle.lefthalf.filled")
                        .foregroundStyle(.secondary)
                }
                .help(helpText)
            }
        }
        .popover(isPresented: presented, arrowEdge: .bottom) {
            OpacitySlider(opacity: $opacity)
        }
    }
}

private struct OpacitySlider: View {
    @Binding var opacity: Double

    private var percent: String {
        "\(Int((opacity * 100).rounded()))%"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(L("Background opacity")).font(.callout.weight(.medium))
                Spacer()
                Text(percent).font(.meterValue(size: 12)).foregroundStyle(.secondary)
            }
            .accessibilityHidden(true)
            Slider(value: $opacity, in: 0...1, step: 0.05)
                .accessibilityLabel(L("Background opacity"))
                .accessibilityValue(percent)
        }
        .padding(12)
        .frame(width: 220)
    }
}

/// Floats the hosting window above other apps' windows when enabled and, if
/// also requested, shows it on every Space and over full-screen apps.
/// SwiftUI's `windowLevel(_:)` requires macOS 15, so this configures the owning
/// NSWindow through a zero-size probe view.
struct WindowLevelSetter: NSViewRepresentable {
    let alwaysOnTop: Bool
    let onAllSpaces: Bool
    var compact = false
    /// Keeps the window's bottom and right edges in place when its size
    /// changes, so the nano panel grows upward and to the left.
    var anchorsBottomRight = false
    /// Reports whether the nano panel now keeps its left edge in place when
    /// it resizes, rather than its right one.
    var onAnchorSideChange: (Bool) -> Void = { _ in }
    /// Reports whether the pointer is anywhere over the window. SwiftUI's
    /// `onHover` lost the pointer over the compact panel's top strip, which
    /// hid its controls as soon as the pointer reached them.
    var onPointerInsideChange: (Bool) -> Void = { _ in }
    /// Reports the height of the title bar and toolbar the content extends
    /// under. Read from the window, not from SwiftUI's safe area: the safe area
    /// depends on the very padding this height feeds, and while the compact
    /// panel grew right after launch that loop could settle on a wrong value,
    /// leaving a blank strip over clipped content.
    var onTitleBarHeightChange: (CGFloat) -> Void = { _ in }

    func makeNSView(context: Context) -> ProbeView {
        ProbeView()
    }

    func updateNSView(_ nsView: ProbeView, context: Context) {
        nsView.onPointerInsideChange = onPointerInsideChange
        nsView.onTitleBarHeightChange = onTitleBarHeightChange
        nsView.onAnchorSideChange = onAnchorSideChange
        nsView.alwaysOnTop = alwaysOnTop
        nsView.onAllSpaces = onAllSpaces
        nsView.compact = compact
        nsView.anchorsBottomRight = anchorsBottomRight
    }

    final class ProbeView: NSView {
        static let allSpacesBehavior: NSWindow.CollectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        var alwaysOnTop = false {
            didSet { applyLevel() }
        }

        var onAllSpaces = false {
            didSet { applyLevel() }
        }

        var compact = false {
            didSet { applyLevel() }
        }
        var anchorsBottomRight = false {
            didSet {
                guard anchorsBottomRight != oldValue else { return }
                applyLevel()
                // The panel grows from the side of the screen the previous
                // view was on.
                if anchorsBottomRight, let window, let screen = window.screen?.visibleFrame {
                    updateAnchorSide(left: window.frame.midX < screen.midX)
                }
            }
        }
        /// Keeps the left edge in place instead of the right one, for a
        /// panel in the left half of the screen, so it grows toward the
        /// middle. Chosen when the panel moves, not when it resizes, so
        /// switching between the nano views back and forth never drifts it.
        private var anchorsLeft = false
        /// Where `keepAnchorEdgesIfNeeded` last moved the window itself.
        private var anchoredOrigin: NSPoint?
        var onAnchorSideChange: (Bool) -> Void = { _ in }
        private var lastFrame: NSRect?
        /// The window's toolbar while the nano panel is showing; see
        /// `applyCompactChrome`.
        private var detachedToolbar: NSToolbar?
        /// The title bar was removed for the nano panel; see
        /// `applyCompactChrome`.
        private var removedTitleBar = false
        /// When the window stops lifting itself above the Dock after leaving
        /// nano; see `liftAboveDockIfNeeded`.
        private var liftsAboveDockUntil: Date?
        private var isNano: Bool { compact && anchorsBottomRight }
        private var fullSizeContentBeforeCompact: Bool?
        private var dragMonitor: Any?
        private var mouseDownLocation: NSPoint?
        private var isDragging = false
        private var dragEndTimer: Timer?
        private var pointerTrackingArea: NSTrackingArea?
        private weak var pointerTrackingView: NSView?
        var onPointerInsideChange: (Bool) -> Void = { _ in }
        var onTitleBarHeightChange: (CGFloat) -> Void = { _ in }
        private var reportedTitleBarHeight: CGFloat?

        private var chromeObservers: [NSObjectProtocol] = []

        deinit {
            chromeObservers.forEach(NotificationCenter.default.removeObserver)
            if let dragMonitor { NSEvent.removeMonitor(dragMonitor) }
            dragEndTimer?.invalidate()
            if let pointerTrackingArea { pointerTrackingView?.removeTrackingArea(pointerTrackingArea) }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            applyLevel()
            observeChromeResets()
            reportTitleBarHeight()
            installPointerTracking()
        }



        /// When the window opens right after launch, SwiftUI can finish
        /// configuring it later and bring the title bar back, leaving the
        /// compact panel with a title bar over clipped content. Restore the
        /// compact chrome whenever it drifts, and keep the reported title bar
        /// height current.
        private func observeChromeResets() {
            chromeObservers.forEach(NotificationCenter.default.removeObserver)
            chromeObservers = []
            guard let window else { return }
            lastFrame = window.frame
            for name in [NSWindow.didResizeNotification, NSWindow.didMoveNotification] {
                chromeObservers.append(NotificationCenter.default.addObserver(
                    forName: name, object: window, queue: .main
                ) { [weak self] _ in
                    MainActor.assumeIsolated {
                        self?.keepAnchorEdgesIfNeeded()
                        self?.keepOnAScreenIfNeeded()
                        self?.liftAboveDockIfNeeded()
                        self?.syncPointerInside()
                    }
                })
            }
            for name in [NSWindow.didUpdateNotification, NSWindow.didResizeNotification] {
                chromeObservers.append(NotificationCenter.default.addObserver(
                    forName: name, object: window, queue: .main
                ) { [weak self] _ in
                    MainActor.assumeIsolated {
                        self?.restoreCompactChromeIfNeeded()
                        self?.reportTitleBarHeight()
                    }
                })
            }
        }

        /// Content-sized windows resize from their top-left corner; move the
        /// window so its bottom-right corner stays put instead. Growing must not
        /// push the left or top edge off the screen, but a panel the user dragged
        /// past a screen edge stays there instead of bouncing back when the
        /// hover controls show or hide.
        private func keepAnchorEdgesIfNeeded() {
            guard let window else { return }
            let frame = window.frame
            defer { lastFrame = window.frame }
            guard anchorsBottomRight, compact, let old = lastFrame else { return }
            guard frame.size != old.size else {
                // Moved, not by this function: keep the edge on the panel's
                // half of the screen from now on.
                if frame.origin != old.origin, frame.origin != anchoredOrigin,
                   let screen = window.screen?.visibleFrame {
                    updateAnchorSide(left: frame.midX < screen.midX)
                }
                return
            }
            var origin = NSPoint(x: anchorsLeft ? old.minX : old.maxX - frame.width, y: old.minY)
            // The resized window may already be off its screen entirely.
            let screen = window.screen ?? NSScreen.screens.first { $0.visibleFrame.intersects(old) }
            if let screen = screen?.visibleFrame {
                if anchorsLeft {
                    if old.maxX <= screen.maxX { origin.x = min(origin.x, screen.maxX - frame.width) }
                } else if old.minX >= screen.minX {
                    origin.x = max(origin.x, screen.minX)
                }
                // A panel dragged past an edge may stay there, but shrinking
                // must not carry it, and its controls, off the screen.
                let visible = min(frame.width, 40)
                origin.x = min(max(origin.x, screen.minX - frame.width + visible), screen.maxX - visible)
                if old.maxY <= screen.maxY { origin.y = min(origin.y, screen.maxY - frame.height) }
            }
            guard origin != frame.origin else { return }
            anchoredOrigin = origin
            window.setFrameOrigin(origin)
        }

        private func updateAnchorSide(left: Bool) {
            guard left != anchorsLeft else { return }
            anchorsLeft = left
            DispatchQueue.main.async { [weak self] in self?.onAnchorSideChange(left) }
        }

        /// macOS keeps a window with a title bar on screen when it is opened
        /// or its saved position is restored, but not the nano window, which
        /// has none. Restoring a position saved for another display arrangement
        /// could leave the panel entirely off screen. Bring it back to the
        /// nearest screen then; a panel that still touches a screen, e.g. one
        /// the user dragged partly past an edge or beside the Dock, stays put.
        private func keepOnAScreenIfNeeded() {
            guard isNano, !isDragging, let window else { return }
            let frame = window.frame
            let screens = NSScreen.screens
            guard !screens.isEmpty else { return }
            if let screen = screens.max(by: {
                $0.frame.intersection(frame).width * $0.frame.intersection(frame).height
                    < $1.frame.intersection(frame).width * $1.frame.intersection(frame).height
            }), screen.frame.intersects(frame), frame.minY < screen.frame.minY {
                // A drag stops at a screen's bottom edge, so a panel below it
                // comes from a restored position (closing the panel while its
                // controls show saves a taller frame, and it reopens lower).
                // Keep it flush with that edge unless another screen is below.
                let below = NSRect(x: frame.minX, y: frame.minY,
                                   width: frame.width, height: screen.frame.minY - frame.minY)
                if !screens.contains(where: { $0 !== screen && $0.frame.intersects(below) }) {
                    window.setFrameOrigin(NSPoint(x: frame.minX, y: screen.frame.minY))
                }
                return
            }
            guard !screens.contains(where: { $0.frame.intersects(frame) }) else { return }
            let center = NSPoint(x: frame.midX, y: frame.midY)
            func distance(to screen: NSScreen) -> CGFloat {
                let area = screen.frame
                let dx = max(area.minX - center.x, 0, center.x - area.maxX)
                let dy = max(area.minY - center.y, 0, center.y - area.maxY)
                return hypot(dx, dy)
            }
            guard let nearest = screens.min(by: { distance(to: $0) < distance(to: $1) }) else { return }
            let visible = nearest.visibleFrame
            let origin = NSPoint(
                x: min(max(frame.minX, visible.minX), visible.maxX - frame.width),
                y: min(max(frame.minY, visible.minY), visible.maxY - frame.height)
            )
            window.setFrameOrigin(origin)
        }

        /// The nano panel can rest beside the Dock or on the screen's bottom
        /// edge. The mini and full views grow downward from there, so for a
        /// moment after leaving nano, move the window up until its bottom
        /// edge clears the Dock instead of opening them cut off.
        private func liftAboveDockIfNeeded() {
            guard let until = liftsAboveDockUntil else { return }
            guard Date() < until, !isNano, let window,
                  let visible = (window.screen ?? NSScreen.main)?.visibleFrame else {
                liftsAboveDockUntil = nil
                return
            }
            let frame = window.frame
            guard frame.minY < visible.minY else { return }
            let y = min(visible.minY, visible.maxY - frame.height)
            window.setFrameOrigin(NSPoint(x: frame.minX, y: y))
        }

        private func restoreCompactChromeIfNeeded() {
            guard compact, let window else { return }
            if isNano {
                // Without a title bar there is no title or buttons to drift;
                // only the title bar itself can come back.
                if window.styleMask.contains(.titled) { applyLevel() }
                return
            }
            let drifted = window.titleVisibility != .hidden
                || !window.titlebarAppearsTransparent
                || !window.styleMask.contains(.fullSizeContentView)
                || window.standardWindowButton(.closeButton)?.isHidden == false
                || titlebarIsAboveContent(in: window)
            if drifted { applyLevel() }
        }

        private func reportTitleBarHeight() {
            guard let window else { return }
            let height = max(0, window.frame.height - window.contentLayoutRect.height)
            guard height != reportedTitleBarHeight else { return }
            reportedTitleBarHeight = height
            // Reported outside the current view update.
            DispatchQueue.main.async { [weak self] in self?.onTitleBarHeightChange(height) }
        }

        private func titlebarIsAboveContent(in window: NSWindow) -> Bool {
            guard let container = window.standardWindowButton(.closeButton)?.superview?.superview,
                  let contentView = window.contentView,
                  let frameView = container.superview,
                  let containerIndex = frameView.subviews.firstIndex(of: container),
                  let contentIndex = frameView.subviews.firstIndex(of: contentView) else { return false }
            return containerIndex > contentIndex
        }

        /// Tracks the whole window frame, title bar included, independent of
        /// which view is under the pointer.
        private func installPointerTracking() {
            if let pointerTrackingArea {
                pointerTrackingView?.removeTrackingArea(pointerTrackingArea)
                self.pointerTrackingArea = nil
            }
            guard let window, let frameView = window.contentView?.superview else { return }
            let area = NSTrackingArea(
                rect: .zero,
                options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                owner: self,
                userInfo: nil
            )
            frameView.addTrackingArea(area)
            pointerTrackingArea = area
            pointerTrackingView = frameView
            let inside = window.frame.contains(NSEvent.mouseLocation)
            DispatchQueue.main.async { [weak self] in self?.onPointerInsideChange(inside) }
        }

        /// Tracking areas only report crossings. When the window shrinks or
        /// moves away from a resting pointer, e.g. after a click on the
        /// expanded window's Nano View button, no exit arrives and the panel
        /// kept sizing itself for hover controls it never drew.
        private func syncPointerInside() {
            guard let window, !isDragging else { return }
            let inside = window.frame.contains(NSEvent.mouseLocation)
            DispatchQueue.main.async { [weak self] in self?.onPointerInsideChange(inside) }
        }

        override func mouseEntered(with event: NSEvent) {
            onPointerInsideChange(true)
        }

        override func mouseExited(with event: NSEvent) {
            // A fast drag can outrun the window for a moment; hiding the
            // controls then would resize the panel mid-drag.
            guard !isDragging else { return }
            onPointerInsideChange(false)
        }

        private func applyLevel() {
            guard let window else { return }
            window.level = alwaysOnTop ? .floating : .normal
            // Let the window's material show through the title bar, and let a
            // faded material show what is behind the window.
            window.titlebarAppearsTransparent = true
            window.isOpaque = false
            window.backgroundColor = .clear
            applyCompactChrome(to: window)
            orderTitlebar(of: window)
            // Over full-screen apps the window must also float, so all-Spaces
            // behavior only applies together with always-on-top.
            if alwaysOnTop && onAllSpaces {
                // canJoinAllSpaces and moveToActiveSpace are mutually exclusive.
                window.collectionBehavior.remove(.moveToActiveSpace)
                window.collectionBehavior.formUnion(Self.allSpacesBehavior)
            } else {
                window.collectionBehavior.subtract(Self.allSpacesBehavior)
            }
        }

        /// SwiftUI content swallows clicks, so isMovableByWindowBackground only
        /// works over the reserved title bar strip, and an inactive window's
        /// first click never reaches SwiftUI gestures. While compact, any drag
        /// inside the window moves it, even when another app is active.
        /// Each drag starts one window server drag, like a title bar drag, so
        /// the window follows the pointer past screen edges. Moving the window
        /// from code instead gets it pushed back on screen mid-drag. Starting a
        /// new drag on every event lagged behind fast drags, and the controls
        /// stay shown until the button is released so the panel never resizes
        /// under the pointer.
        private func updateDragMonitor() {
            if compact, dragMonitor == nil {
                dragMonitor = NSEvent.addLocalMonitorForEvents(
                    matching: [.leftMouseDown, .leftMouseDragged, .leftMouseUp, .keyDown]
                ) { [weak self] event in
                    guard let self, let window, event.window === window else { return event }
                    switch event.type {
                    case .keyDown:
                        // Without a title bar, macOS disables Close (⌘W) for
                        // the nano panel, so close it here. `performClose`
                        // would only beep without a close button.
                        guard isNano,
                              event.modifierFlags.intersection([.command, .shift, .option, .control]) == .command,
                              // The letter typed with Command held, as menus
                              // match it: layouts such as Russian type another
                              // letter without Command.
                              event.characters?.lowercased() == "w" else { return event }
                        window.close()
                        return nil
                    case .leftMouseDown:
                        mouseDownLocation = event.locationInWindow
                        return event
                    case .leftMouseDragged:
                        guard !isDragging else { return nil }
                        // Small pointer jitter during a click must not start
                        // a drag, or the click never reaches the panel's buttons.
                        if let start = mouseDownLocation {
                            let distance = hypot(event.locationInWindow.x - start.x,
                                                 event.locationInWindow.y - start.y)
                            guard distance >= 3 else { return event }
                        }
                        beginDrag(of: window, with: event)
                        return nil
                    default:
                        // A drag's mouse-up must not click the button it began on.
                        guard isDragging else {
                            mouseDownLocation = nil
                            return event
                        }
                        endDrag()
                        return nil
                    }
                }
            } else if !compact, let monitor = dragMonitor {
                NSEvent.removeMonitor(monitor)
                dragMonitor = nil
            }
        }

        private func beginDrag(of window: NSWindow, with event: NSEvent) {
            isDragging = true
            window.performDrag(with: event)
            // The window server keeps the drag's mouse-up, so watch the button.
            dragEndTimer?.invalidate()
            let timer = Timer(timeInterval: 0.05, repeats: true) { [weak self] _ in
                guard NSEvent.pressedMouseButtons & 1 == 0 else { return }
                MainActor.assumeIsolated { self?.endDrag() }
            }
            RunLoop.main.add(timer, forMode: .common)
            dragEndTimer = timer
        }

        private func endDrag() {
            guard isDragging else { return }
            isDragging = false
            dragEndTimer?.invalidate()
            dragEndTimer = nil
            mouseDownLocation = nil
            onPointerInsideChange(window?.frame.contains(NSEvent.mouseLocation) ?? false)
        }


        /// The full-size SwiftUI content can end up ordered above the title
        /// bar, where its material hides the title, window buttons and toolbar.
        /// Keep the title bar in front of the content in the expanded window,
        /// and behind it in the compact panel, which draws its own controls.
        private func orderTitlebar(of window: NSWindow) {
            let compact = compact
            DispatchQueue.main.async {
                guard let container = window.standardWindowButton(.closeButton)?.superview?.superview,
                      let contentView = window.contentView,
                      let frameView = container.superview,
                      contentView.superview === frameView,
                      let containerIndex = frameView.subviews.firstIndex(of: container),
                      let contentIndex = frameView.subviews.firstIndex(of: contentView) else { return }
                if compact, containerIndex > contentIndex {
                    frameView.addSubview(container, positioned: .below, relativeTo: contentView)
                } else if !compact, containerIndex < contentIndex {
                    frameView.addSubview(container, positioned: .above, relativeTo: contentView)
                }
            }
        }

        /// The compact panel has no visible title bar: content fills the whole
        /// window, the window buttons are hidden, and it drags by its background.
        /// Giving the window its title bar back runs `applyCompactChrome`
        /// again from inside the style change; see there.
        private var isApplyingCompactChrome = false

        private func applyCompactChrome(to window: NSWindow) {
            // The inner run put the toolbar back before macOS rebuilt the
            // title bar, which then dropped it, so the full window came back
            // without its toolbar after the app had opened in nano.
            guard !isApplyingCompactChrome else { return }
            isApplyingCompactChrome = true
            defer { isApplyingCompactChrome = false }
            window.titleVisibility = compact ? .hidden : .visible
            window.isMovableByWindowBackground = compact
            updateDragMonitor()
            for kind: NSWindow.ButtonType in [.closeButton, .miniaturizeButton, .zoomButton] {
                window.standardWindowButton(kind)?.isHidden = compact
            }
            // On macOS 26 and later a window with a toolbar is at least as tall
            // as the toolbar's title bar (52 pt), even while the toolbar is
            // hidden, which leaves an empty band of glass under the nano
            // panel. Detach the toolbar while nano and put the same one back
            // afterwards, so SwiftUI keeps its items, title and subtitle.
            if isNano {
                if let toolbar = window.toolbar {
                    detachedToolbar = toolbar
                    window.toolbar = nil
                }
            }
            // macOS never lets a window's title bar rest under the Dock: when
            // a drag ends there, it moves the window up until the title bar
            // clears the Dock. The nano panel is so short that all of it
            // counts as title bar, so it could never sit beside or over the
            // Dock. Without a title bar the window stays where it is dropped.
            // Its glass draws the corners and shadow macOS no longer does.
            if isNano {
                if window.styleMask.contains(.titled) {
                    BorderlessKeyWindow.allow(window)
                    window.styleMask.remove(.titled)
                    removedTitleBar = true
                }
                window.hasShadow = true
            } else if removedTitleBar {
                removedTitleBar = false
                window.styleMask.insert(.titled)
                liftsAboveDockUntil = Date().addingTimeInterval(1)
            }
            if !isNano, let toolbar = detachedToolbar {
                detachedToolbar = nil
                window.toolbar = toolbar
            }
            if compact {
                if fullSizeContentBeforeCompact == nil {
                    fullSizeContentBeforeCompact = window.styleMask.contains(.fullSizeContentView)
                }
                window.styleMask.insert(.fullSizeContentView)
            } else if let wasFullSize = fullSizeContentBeforeCompact {
                if !wasFullSize { window.styleMask.remove(.fullSizeContentView) }
                fullSizeContentBeforeCompact = nil
            }
        }
    }
}

/// A window without a title bar can't become the key or main window, so
/// VoiceOver couldn't focus the nano panel, and the mini or full view came
/// back inactive after it. SwiftUI owns the window's class, so this adds
/// `canBecomeKeyWindow` and `canBecomeMainWindow` overrides to that class
/// that say yes for windows passed to `allow` while they have no title bar,
/// and keep the class's own answer for every other window.
@MainActor
enum BorderlessKeyWindow {
    private static let flag = UnsafeMutableRawPointer.allocate(byteCount: 1, alignment: 1)
    private static var patchedClasses: Set<ObjectIdentifier> = []

    static func allow(_ window: NSWindow) {
        objc_setAssociatedObject(window, flag, true, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        // `className` skips the subclass that key-value observing may add.
        let windowClass: AnyClass = NSClassFromString(window.className) ?? type(of: window)
        guard patchedClasses.insert(ObjectIdentifier(windowClass)).inserted else { return }
        for selector in [#selector(getter: NSWindow.canBecomeKey), #selector(getter: NSWindow.canBecomeMain)] {
            patch(selector, of: windowClass)
        }
    }

    private static func patch(_ selector: Selector, of windowClass: AnyClass) {
        guard let method = class_getInstanceMethod(windowClass, selector) else { return }
        typealias Getter = @convention(c) (AnyObject, Selector) -> Bool
        let original = unsafeBitCast(method_getImplementation(method), to: Getter.self)
        let flag = flag
        let override: @convention(block) (AnyObject) -> Bool = { object in
            if let window = object as? NSWindow, !window.styleMask.contains(.titled),
               objc_getAssociatedObject(window, flag) != nil {
                return true
            }
            return original(object, selector)
        }
        let implementation = imp_implementationWithBlock(override)
        // Inherited from NSWindow: add the override to this class only.
        // Defined by the class itself: replace it, still calling the original.
        if !class_addMethod(windowClass, selector, implementation, method_getTypeEncoding(method)) {
            method_setImplementation(method, implementation)
        }
    }
}
