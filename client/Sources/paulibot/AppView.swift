import AppKit
import SwiftUI

// Settings window content. The main UI (mascot and bubbles) lives in Companion.swift and BubbleViews.swift;
// settings open in a separate window (right-click mascot -> Settings..., or Cmd+,) and close via x or Cmd+W.
// Sidebar navigation on the left, detail cards on the right; every change saves and applies immediately with no Save/Done button.

// MARK: - Sidebar Navigation

/// Sidebar tab item in the settings window. Visibility and deep-link resolution are pure functions tested by `selfcheck`.
enum SettingsTab: String, CaseIterable, Identifiable, Equatable {
    case general
    case voice
    case shortcuts
    case permissions
    case account
    case server
    case about

    var id: String { rawValue }

    var title: String {
        switch self {
        case .general: return L("settings.tab.general")
        case .voice: return L("settings.tab.voice")
        case .shortcuts: return L("settings.tab.shortcuts")
        case .permissions: return L("settings.tab.permissions")
        case .account: return L("settings.tab.account")
        case .server: return L("settings.tab.server")
        case .about: return L("settings.tab.about")
        }
    }

    var systemImage: String {
        switch self {
        case .general: return "gearshape"
        case .voice: return "mic"
        case .shortcuts: return "keyboard"
        case .permissions: return "hand.raised"
        case .account: return "person.circle"
        case .server: return "server.rack"
        case .about: return "info.circle"
        }
    }

    /// Filters visible tabs according to the build mode and authentication method:
    /// - officialLocked builds never show the Server tab
    /// - static-token connections hide the Account tab
    static func visible(mode: BuildMode = .current, usesToken: Bool, hasVoice: Bool) -> [SettingsTab] {
        allCases.filter { tab in
            switch tab {
            case .voice: return hasVoice
            case .account: return !usesToken
            case .server: return mode.allowsCustomServer
            case .general, .shortcuts, .permissions, .about: return true
            }
        }
    }

    /// Maps a section name from a notice bubble or control command (e.g., "account", "server", "voice", "approval", "browser") to a visible tab.
    static func resolve(_ section: String?, mode: BuildMode = .current, usesToken: Bool, hasVoice: Bool) -> SettingsTab? {
        guard let raw = section?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !raw.isEmpty else { return nil }
        let candidate: SettingsTab?
        switch raw {
        case "general", "interface", "browser": candidate = .general
        case "voice": candidate = .voice
        case "shortcuts": candidate = .shortcuts
        case "permissions", "permission", "approval", "safety": candidate = .permissions
        case "account": candidate = .account
        case "server": candidate = .server
        case "about": candidate = .about
        default: candidate = nil
        }
        guard let tab = candidate, visible(mode: mode, usesToken: usesToken, hasVoice: hasVoice).contains(tab) else { return nil }
        return tab
    }
}

// MARK: - Main Settings View

struct SettingsPane: View {
    @ObservedObject var model: AppModel
    @State private var selectedTab: SettingsTab = .general
    /// Applications installed on this Mac that can open web URLs (for the default browser picker).
    @State private var browsers: (all: [String], systemDefault: String?) = ([], nil)
    /// Terminal launches display inherited access without requesting permissions for the app.
    @State private var inheritedAccess = SystemAccess()

    private var visibleTabs: [SettingsTab] {
        SettingsTab.visible(mode: .current, usesToken: model.serverUsesToken, hasVoice: model.voice != nil)
    }

    private var access: SystemAccess { Launch.inBundle ? model.systemAccess : inheritedAccess }

    private var needsSystemPermissionAttention: Bool {
        Launch.inBundle && model.systemAccess.requiresSetup
    }

    @Environment(\.colorScheme) private var scheme

    var body: some View {
        ScrollViewReader { reader in
            HStack(spacing: 0) {
                ScrollView { sidebar }
                    .scrollIndicators(.hidden)
                    .frame(width: 172)
                    .background(Color.primary.opacity(0.035))
                Divider()
                detailPane
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .background(PreferencesStyle.canvas(scheme))
            }
            .background(Color(nsColor: .textBackgroundColor))
            .disabled(model.setupPanel != nil)
            .accessibilityHidden(model.setupPanel != nil)
            .allowsHitTesting(model.setupPanel == nil)
            .overlay {
                if let panel = model.setupPanel {
                    SetupDialog(model: model, panel: panel, access: access, refresh: refreshVisiblePermissions)
                }
            }
            .onAppear {
                model.loadServerSettings()
                model.fetchRemoteSettings()
                browsers = AppModel.installedBrowsers()
                if !Launch.inBundle { refreshVisiblePermissions() }
                applyTargetIfAsked(reader)
            }
            .onChange(of: model.settingsScrollTarget) { _, _ in applyTargetIfAsked(reader) }
            .onChange(of: visibleTabs) { _, tabs in
                if !tabs.contains(selectedTab) { selectedTab = .general }
            }
            .onChange(of: selectedTab) { _, tab in
                if tab == .permissions || tab == .voice { refreshVisiblePermissions() }
                if tab == .general { browsers = AppModel.installedBrowsers() }
            }
        }
    }

    /// Wait for the target page before scrolling, including repeat visits from the same notice.
    private func applyTargetIfAsked(_ reader: ScrollViewProxy) {
        guard let target = model.settingsScrollTarget else { return }
        let tab = SettingsTab.resolve(target, usesToken: model.serverUsesToken, hasVoice: model.voice != nil)
        if let tab { selectedTab = tab }
        DispatchQueue.main.async {
            guard model.settingsScrollTarget == target else { return }
            let key = target.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if selectedTab == tab {
                reader.scrollTo(key == "approval" || key == "browser" ? key : "top", anchor: .top)
            }
            model.settingsScrollTarget = nil
        }
    }

    private func refreshVisiblePermissions() {
        model.refreshPermissions()
        if !Launch.inBundle {
            let reading = PermissionReading.current
            inheritedAccess = SystemAccess(current: reading, fresh: reading)
        }
    }

    // MARK: Sidebar

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 3) {
            ForEach(visibleTabs) { tab in
                if tab == .about {
                    Divider().padding(.vertical, 6).padding(.horizontal, 9)
                }
                SidebarTabRow(
                    tab: tab,
                    title: tab == .permissions ? L("settings.permissions") : tab.title,
                    selected: selectedTab == tab,
                    showBadge: tab == .permissions && needsSystemPermissionAttention
                ) {
                    selectedTab = tab
                }
            }
        }
        .padding(.top, 35).padding(.bottom, 12)
        .padding(.horizontal, 10)
        .id(model.language)
    }

    // MARK: Detail Pane

    private var detailPane: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(selectedTab.title)
                .clientText(.pageTitle)
                .accessibilityAddTraits(.isHeader)
                .padding(.horizontal, 20).padding(.top, 34).padding(.bottom, 15)
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    switch selectedTab {
                    case .general: generalTab
                    case .voice: voiceTab
                    case .shortcuts:
                        ShortcutsSection(model: model).id(model.language)
                        SettingsHint(L("settings.select_a_shortcut_and_press_the"))
                    case .permissions: permissionsTab
                    case .account: AccountPreferences(model: model)
                    case .server: serverTab
                    case .about: aboutTab
                    }
                    if !model.settingsNote.isEmpty {
                        SettingsHint(model.settingsNote)
                    }
                }
                .frame(maxWidth: 740, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 20).padding(.top, 2).padding(.bottom, 20)
                .id("top")
            }
            .id(selectedTab)
        }
    }

    // MARK: General

    @ViewBuilder private var generalTab: some View {
        let system = L("settings.browser.system_default")
        let systemDefault = system + (browsers.systemDefault.map { L("common.parenthesized", $0) } ?? "")
        let language = L("settings.language")
        let browser = L("settings.general.default_browser")
        let glow = L("settings.neon_edge_glow")
        PreferenceGroup {
            PreferenceRow(language, icon: "globe", detail: L("settings.replies_switch_after_reconnection")) {
                PreferenceMenu(title: language, value: model.language.label) {
                    Picker(language, selection: $model.language) {
                        ForEach(UILanguage.allCases) { Text($0.label).tag($0) }
                    }.pickerStyle(.inline).labelsHidden()
                }
            }
            PreferenceDivider()
            PreferenceRow(browser, icon: "safari", detail: model.browser.isEmpty ? browsers.systemDefault : nil,
                          singleLineDetail: true) {
                PreferenceMenu(title: browser, value: model.browser.isEmpty ? system : model.browser) {
                    Picker(browser, selection: $model.browser) {
                        Text(systemDefault).tag("")
                        ForEach(browserChoices, id: \.self) { Text($0).tag($0) }
                    }.pickerStyle(.inline).labelsHidden()
                }
                .fixedSize(horizontal: model.browser.isEmpty, vertical: false)
                .disabled(!canEditRemoteSettings)
                .onChange(of: model.browser) { _, _ in model.saveBrowser() }
            }
            .id("browser")
            PreferenceDivider()
            PreferenceRow(glow, icon: "sparkles",
                          detail: L("settings.edge_glow_hint")) {
                PreferenceSwitch(title: glow, isOn: $model.edgeGlow)
            }
        }
        .id("interface")
        remoteSettingsHint
    }

    /// Include the currently saved browser even if it is not installed on this Mac, so the picker does not render blank.
    private var browserChoices: [String] {
        let all = browsers.all
        return model.browser.isEmpty || all.contains(model.browser) ? all : all + [model.browser]
    }

    private var canEditRemoteSettings: Bool {
        model.remoteSettingsLoaded
    }

    /// Explain why server settings cannot be edited until loaded.
    @ViewBuilder private var remoteSettingsHint: some View {
        if !canEditRemoteSettings {
            SettingsHint(model.remoteSettingsProblem ?? L("settings.needs_connection"))
        }
    }

    // MARK: Voice input

    @ViewBuilder private var voiceTab: some View {
        if let voice = model.voice {
            VoiceSettingsSection(voice: voice, canManagePermissions: model.dialog == nil && !model.busy,
                                 openPermissions: model.openPermissions)
                .id(model.language)
        }
    }

    // MARK: Security and permissions

    @ViewBuilder private var permissionsTab: some View {
        PreferenceGroup {
            PermissionSummary(access: access, open: model.openPermissions)
                .disabled(model.dialog != nil || model.busy)
        }
        PreferenceGroup(L("settings.permissions.section_approval")) {
            let title = L("companion.menu.allow_all")
            PreferenceRow(title, icon: "hand.raised",
                          detail: model.allowAll
                            ? L("settings.send_post_and_delete_without_confirmation")
                            : L("settings.ask_before_risky_actions")) {
                PreferenceSwitch(title: title, isOn: Binding(get: { model.allowAll }, set: { model.setAllowAll($0) }))
                    .disabled(!canEditRemoteSettings)
            }
        }
        .id("approval")
        SettingsHint(L("settings.on_by_default_changes_take_effect"))
        remoteSettingsHint
    }

    // MARK: Server

    private var serverTab: some View {
        let trimmedHost = model.serverHost.trimmingCharacters(in: .whitespacesAndNewlines)
        let isLoopback = ServerConfig.isLoopbackHost(trimmedHost)
        let cleartextRemoteAccount = !model.serverUsesToken && !model.serverTLS && !trimmedHost.isEmpty && !isLoopback
        let accountRequiresTLS = cleartextRemoteAccount && !model.allowInsecureDevHTTP
        let cleartextDevAccountWarning = cleartextRemoteAccount && model.allowInsecureDevHTTP
        let cleartextTokenWarning = model.serverUsesToken && !model.serverTLS && !trimmedHost.isEmpty && !isLoopback
        return PreferenceGroup {
            VStack(alignment: .leading, spacing: 12) {
                Picker(L("settings.server.connect_to"), selection: Binding(get: { model.serverProduction }, set: { model.chooseServer(production: $0) })) {
                    Text(L("settings.server.official_cloud")).tag(true)
                    Text(L("settings.server.custom_server")).tag(false)
                }
                .pickerStyle(.segmented).labelsHidden()
                if model.serverProduction {
                    SettingsHint(L("settings.official_cloud_hint"))
                } else {
                    HStack(spacing: 8) {
                        TextField("agent.example.com", text: $model.serverHost)
                            .disableAutocorrection(true)
                            .accessibilityLabel(L("settings.hostname_or_ip_address"))
                        TextField(model.serverTLS ? "443" : "80", text: $model.serverPort)
                            .frame(width: 70)
                            .accessibilityLabel(L("settings.port"))
                    }
                    .textFieldStyle(.roundedBorder)
                    Toggle(L("settings.server.use_tls"), isOn: Binding(
                        get: { model.serverTLS },
                        set: { next in
                            let currentPort = model.serverPort.trimmingCharacters(in: .whitespaces)
                            if currentPort == (model.serverTLS ? "443" : "80") {
                                model.serverPort = next ? "443" : "80"
                            }
                            model.serverTLS = next
                        }
                    )).toggleStyle(.switch).font(ClientTypography.body.font)
                    if accountRequiresTLS {
                        Text(L("settings.server.tls_required_note"))
                            .clientText(.caption).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
                    } else if cleartextDevAccountWarning {
                        Text(L("settings.server.dev_http_warning"))
                            .clientText(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                    } else if cleartextTokenWarning {
                        Text(L("settings.server.plaintext_token_warning"))
                            .clientText(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                    }
                    Toggle(L("settings.server.use_static_token"), isOn: $model.serverUsesToken).toggleStyle(.switch).font(ClientTypography.body.font)
                    if model.serverUsesToken {
                        SecureField(model.serverTokenSet ? L("settings.server.token_saved_placeholder") : L("settings.server.token_empty_placeholder"),
                                    text: $model.serverTokenInput).textFieldStyle(.roundedBorder)
                        Text(L("settings.server.static_token_hint"))
                            .clientText(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                    if model.serverUsesToken || (model.accountSignedIn && !model.serverChoicePending) {
                        Button(L("settings.server.save_reconnect")) { model.saveServer() }
                            .buttonStyle(SettingsPrimaryButton())
                            .disabled(trimmedHost.isEmpty || accountRequiresTLS)
                    } else {
                        Button(L("settings.server.save_go_account")) {
                            if model.confirmCustomServerAndOpenAccount() {
                                selectedTab = .account
                            }
                        }
                        .buttonStyle(SettingsPrimaryButton())
                        .disabled(trimmedHost.isEmpty || accountRequiresTLS)
                    }
                }
                ServerNote(text: model.serverNote)
            }
            .clientText(.body)
            .padding(16)
        }
    }

    // MARK: About

    /// Include the version, region and build type in bug reports.
    private var aboutTab: some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack(spacing: 12) {
                aboutAppIcon.frame(width: 52, height: 52)
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 6) {
                        Text(Launch.appDisplayName).clientText(.sectionTitle)
                        Text(L("settings.beta")).clientText(.caption).foregroundStyle(.secondary)
                    }
                    Text(versionLine).clientText(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                    if InternalDraft.enabled {
                        Text(L("settings.about.internal_draft_badge"))
                            .font(.system(size: 12, weight: .semibold)).foregroundStyle(.red)
                    }
                }
            }
            CyboPalWordmark().padding(.top, 12)
            if LegalLinks.privacyPolicy(isProduction: model.serverSavedProduction) != nil, LegalLinks.termsOfService(isProduction: model.serverSavedProduction) != nil {
                Divider().padding(.vertical, 2)
                legalLinksRow
            }
        }
    }

    @ViewBuilder private var aboutAppIcon: some View {
        if Launch.inBundle {
            Image(nsImage: NSWorkspace.shared.icon(forFile: Bundle.main.bundlePath))
                .resizable()
                .frame(width: 44, height: 44)
        } else {
            Image(systemName: "desktopcomputer")
                .font(.system(size: 24))
                .foregroundStyle(.secondary)
                .frame(width: 44, height: 44)
                .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.primary.opacity(0.06)))
        }
    }

    @ViewBuilder private var legalLinksRow: some View {
        if let privacy = LegalLinks.privacyPolicy(isProduction: model.serverSavedProduction),
           let terms = LegalLinks.termsOfService(isProduction: model.serverSavedProduction) {
            HStack(spacing: 8) {
                SettingsLinkButton(title: L("settings.about.privacy_policy"), url: privacy)
                Text("·").foregroundStyle(.tertiary).font(.system(size: 10))
                SettingsLinkButton(title: L("settings.about.terms_of_service"), url: terms)
                if let supportURL = LegalLinks.supportURL(isProduction: model.serverSavedProduction) {
                    Text("·").foregroundStyle(.tertiary).font(.system(size: 10))
                    SettingsLinkButton(title: L("settings.about.support"), url: supportURL)
                }
            }
        }
    }

    private var versionLine: String {
        let version: String = Launch.appVersion ?? L("settings.about.dev_unbundled")
        var parts: [String] = [L("settings.about.version_prefix") + version]
        if let edition = Edition.current.displayName { parts.append(edition) }
        if Launch.appVersion != nil {
            switch BuildMode.current {
            case .officialLocked: break
            case .customPackaged: parts.append(L("settings.about.flavor_custom"))
            case .devLocalControl: parts.append(L("settings.about.flavor_dev"))
            }
        }
        if InternalDraft.enabled { parts.append(L("settings.about.internal_draft_suffix")) }
        return parts.joined(separator: " · ")
    }

}

struct SettingsPrimaryButton: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    @Environment(\.controlSize) private var size

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .clientText(size == .small ? .action : .button)
            .foregroundStyle(enabled ? Color(nsColor: .textBackgroundColor) : Color.primary.opacity(0.65))
            .padding(.horizontal, 12)
            .padding(.vertical, size == .large ? 9 : 5)
            .background(Color.primary.opacity(enabled ? 1 : 0.08), in: RoundedRectangle(cornerRadius: size == .large ? 8 : 6))
            .hoverEmphasis(pressed: configuration.isPressed)
    }
}

struct SettingsHint: View {
    let text: String

    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text)
            .clientText(.dialogBody)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

// MARK: - Sidebar

/// Use .plain so the nonactivating panel receives the first click and keeps its selection visible.
private struct SidebarTabRow: View {
    let tab: SettingsTab
    let title: String
    let selected: Bool
    let showBadge: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 7) {
                Image(systemName: tab.systemImage)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(selected ? Color.primary : Color.secondary)
                    .frame(width: 18)
                Text(title)
                    .clientText(selected ? .navigationSelected : .navigation)
                    .lineLimit(1)
                    .allowsTightening(true)
                    .minimumScaleFactor(0.84)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                if showBadge {
                    Circle().fill(hudColor(0xd69232)).frame(width: 6, height: 6)
                        .accessibilityLabel(L("settings.needs_attention"))
                }
            }
            .frame(minHeight: 38)
            .padding(.horizontal, 9)
            .hoverTint(radius: 9, selected: selected)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

// MARK: - External Link Button

/// External link button for the settings panel (`.nonactivatingPanel` + `ScrollView`).
/// SwiftUI's `.buttonStyle(.link)` wraps `SwiftUIAppKitButton`, which attaches an `NSControlGestureRecognizer`
/// that swallows clicks and looks disabled in a non-activating ScrollView; plain `NSButton` subclasses without
/// overriding `mouseDown(with:)` get the same recognizer. Overriding `mouseDown(with:)` on a borderless
/// `NSButton` (`acceptsFirstMouse = true`) and activating the browser on open makes first clicks reliable.
private struct SettingsLinkButton: NSViewRepresentable {
    let title: String
    let url: URL

    func makeCoordinator() -> Coordinator { Coordinator(url: url) }

    func makeNSView(context: Context) -> LinkNSButton {
        let button = LinkNSButton(frame: .zero)
        button.target = context.coordinator
        button.action = #selector(Coordinator.open)
        button.setContentHuggingPriority(.required, for: .horizontal)
        button.setContentHuggingPriority(.required, for: .vertical)
        button.setContentCompressionResistancePriority(.required, for: .horizontal)
        button.setContentCompressionResistancePriority(.required, for: .vertical)
        applyStyle(to: button)
        return button
    }

    func updateNSView(_ button: LinkNSButton, context: Context) {
        context.coordinator.url = url
        if button.attributedTitle.string != title || button.toolTip != url.absoluteString {
            applyStyle(to: button)
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: LinkNSButton, context: Context) -> CGSize? {
        nsView.intrinsicContentSize
    }

    private func applyStyle(to button: LinkNSButton) {
        let font = ClientTypography.caption.nsFont
        let normal: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: NSColor.linkColor,
            .underlineStyle: NSUnderlineStyle.single.rawValue,
        ]
        let pressed: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: NSColor.linkColor.withSystemEffect(.pressed),
            .underlineStyle: NSUnderlineStyle.single.rawValue,
        ]
        button.attributedTitle = NSAttributedString(string: title, attributes: normal)
        button.attributedAlternateTitle = NSAttributedString(string: title, attributes: pressed)
        button.toolTip = url.absoluteString
        button.invalidateIntrinsicContentSize()
    }

    @MainActor final class Coordinator: NSObject {
        var url: URL
        init(url: URL) { self.url = url }

        @objc func open() {
            let target = url
            let config = NSWorkspace.OpenConfiguration()
            config.activates = true
            NSWorkspace.shared.open(target, configuration: config) { _, error in
                if let error {
                    log("Failed to open external link (\(target.absoluteString)): \(error.localizedDescription)")
                }
            }
        }
    }

    final class LinkNSButton: NSButton {
        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            configure()
        }

        required init?(coder: NSCoder) {
            super.init(coder: coder)
            configure()
        }

        private func configure() {
            isBordered = false
            setButtonType(.momentaryChange)
            alignment = .center
            setAccessibilityRole(.link)
            cell?.setAccessibilityRole(.link)
        }

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override var needsPanelToBecomeKey: Bool { false }
        override var mouseDownCanMoveWindow: Bool { false }

        // Must explicitly override mouseDown(with:) (do not remove): otherwise AppKit attaches
        // NSControlGestureRecognizer, which swallows clicks inside a non-activating panel ScrollView;
        // overriding it uses the classic trackMouse path.
        override func mouseDown(with event: NSEvent) {
            super.mouseDown(with: event)
        }

        override func resetCursorRects() {
            addCursorRect(bounds, cursor: .pointingHand)
        }

        override var intrinsicContentSize: NSSize {
            let s = attributedTitle.size()
            return NSSize(width: ceil(s.width), height: ceil(s.height))
        }
    }
}
