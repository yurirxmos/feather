import FeatherCore
import ServiceManagement
import SwiftUI

private enum SettingsSection: String, CaseIterable, Identifiable {
    case general
    case replies
    case connection
    case permissions

    var id: String { rawValue }

    var title: String {
        switch self {
        case .connection: String(localized: "Connection", bundle: .app)
        case .general: String(localized: "General", bundle: .app)
        case .replies: String(localized: "Replies", bundle: .app)
        case .permissions: String(localized: "Permissions", bundle: .app)
        }
    }

    var symbol: String {
        switch self {
        case .connection: "network"
        case .general: "gearshape"
        case .replies: "text.bubble"
        case .permissions: "lock.shield"
        }
    }

    var tint: Color {
        switch self {
        case .connection: .blue
        case .general: .gray
        case .replies: .green
        case .permissions: .indigo
        }
    }
}

struct SettingsView: View {
    private let credentialStore: any CredentialStore
    @State private var selectedSection: SettingsSection? = .general
    @StateObject private var permissions = PermissionMonitor()
    @ObservedObject private var hotkeyManager = HotkeyManager.shared
    @AppStorage(SettingsKey.connection) private var connection: ConnectionKind = .openCodeGo
    @AppStorage(SettingsKey.hotkey) private var hotkey: HotkeyPreset = .optionSpace
    @AppStorage(SettingsKey.includeScreenshot) private var includeScreenshot = true
    @AppStorage(SettingsKey.customInstructions) private var customInstructions = ""
    // The app delegate sets this at launch, so an unset value never reaches here.
    @AppStorage(SettingsKey.onboardingCompleted) private var onboardingCompleted = true
    @State private var providersSetUp: Set<ConnectionKind> = []
    @State private var launchAtLogin = SMAppService.mainApp.status == .enabled
    /// Whether the signed-in account has a Feather Plus plan; until it does, the sidebar offers Upgrade.
    @State private var hasPlusPlan = false
    /// Whether a Feather account is signed in, which keeps Settings > Replies on every computer.
    @State private var isSignedIn = false

    init(credentialStore: any CredentialStore = KeychainCredentialStore.shared) {
        self.credentialStore = credentialStore
    }

    var body: some View {
        if onboardingCompleted {
            settingsBody
        } else {
            OnboardingView(credentialStore: credentialStore, permissions: permissions) {
                selectedSection = .general
                onboardingCompleted = true
            }
        }
    }

    private var settingsBody: some View {
        NavigationSplitView {
            sidebar
        } detail: {
            detailView
                .navigationTitle((selectedSection ?? .general).title)
        }
        .toolbar(removing: .sidebarToggle)
        .frame(minWidth: 680, minHeight: 480)
        .onAppear {
            refreshProviders()
            refreshPlan()
            ReplySettingsSync.shared.pull()
            if !isConnected {
                selectedSection = .connection
            } else if !permissions.allGranted {
                selectedSection = .permissions
            }
        }
        .onChange(of: selectedSection) { _, _ in
            // Feather Plus sign-in happens in its own pane; refresh when coming back.
            refreshProviders()
        }
        // Plans are bought in the browser, so check again on returning to the app.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refreshPlan()
            ReplySettingsSync.shared.pull()
        }
    }

    // MARK: - Sidebar

    private var sidebar: some View {
        List(SettingsSection.allCases, selection: $selectedSection) { section in
            HStack(spacing: 8) {
                SectionIcon(symbol: section.symbol, tint: section.tint)
                Text(section.title)
                Spacer(minLength: 0)
                if needsAttention(section) {
                    Circle()
                        .fill(Color.orange)
                        .frame(width: 7, height: 7)
                        .accessibilityLabel(String(localized: "Needs attention", bundle: .app))
                }
            }
            .padding(.vertical, 2)
            .contentShape(Rectangle())
            .pointingHandCursor()
            .tag(section)
        }
        .listStyle(.sidebar)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 0) {
                if FeatherPlus.isEnabled(), !hasPlusPlan {
                    Button(action: becomePlus) {
                        Label {
                            Text("Upgrade", bundle: .app)
                        } icon: {
                            Image(systemName: "sparkles")
                                .foregroundStyle(.orange)
                                .accessibilityHidden(true)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .accessibilityLabel(String(localized: "Upgrade", bundle: .app))
                    .help(String(localized: "See Feather Plus plans on the website", bundle: .app))
                    .pointingHandCursor()
                    .padding(.horizontal, 18)
                    .padding(.vertical, 10)
                }
                Divider()
                Button {
                    NSApp.terminate(nil)
                } label: {
                    DecoratedLabel(title: String(localized: "Quit Feather", bundle: .app), symbol: "power")
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .accessibilityLabel(String(localized: "Quit Feather", bundle: .app))
                .pointingHandCursor()
                .padding(.horizontal, 18)
                .padding(.vertical, 12)
            }
        }
        .navigationSplitViewColumnWidth(min: 190, ideal: 200, max: 240)
    }

    private func needsAttention(_ section: SettingsSection) -> Bool {
        switch section {
        case .connection: !isConnected
        case .general, .replies: false
        case .permissions: !permissions.allGranted
        }
    }

    /// Whether the provider in use is set up.
    private var isConnected: Bool {
        providersSetUp.contains(connection)
    }

    private func refreshProviders() {
        providersSetUp = Settings.providersSetUp(in: credentialStore, plusAvailable: FeatherPlus.isProviderEnabled())
        isSignedIn = credentialStore.plusToken() != nil
    }

    private func refreshPlan() {
        guard FeatherPlus.isEnabled(), let token = credentialStore.plusToken() else {
            hasPlusPlan = false
            return
        }
        Task {
            // A failed check keeps the last answer; the Account pane reports errors.
            if let account = try? await PlusAuth.account(token: token) {
                hasPlusPlan = account.plan != nil
            }
        }
    }

    /// Opens the plans on the website, signed in to this account when there is one.
    private func becomePlus() {
        Task { await PlusAuth.openWebsite(path: FeatherPlus.pricingPath, store: credentialStore) }
    }

    @ViewBuilder
    private var detailView: some View {
        switch selectedSection ?? .general {
        case .connection:
            ConnectionSettingsView(
                credentialStore: credentialStore,
                openPlus: { selectedSection = .general },
                credentialsChanged: refreshProviders
            )
        case .general: generalView
        case .replies: repliesView
        case .permissions: permissionsView
        }
    }

    // MARK: - General

    /// Reads and writes the login item through the system instead of `UserDefaults`, so the toggle
    /// stays right when the user removes Feather from System Settings > Login Items.
    private var launchAtLoginBinding: Binding<Bool> {
        Binding(
            get: { launchAtLogin },
            set: { enabled in
                do {
                    if enabled {
                        try SMAppService.mainApp.register()
                    } else {
                        try SMAppService.mainApp.unregister()
                    }
                } catch {
                    NSLog("Feather could not change its login item: \(error.localizedDescription)")
                }
                launchAtLogin = SMAppService.mainApp.status == .enabled
            }
        )
    }

    private var generalView: some View {
        Form {
            if FeatherPlus.isEnabled() {
                PlusSettingsView(credentialStore: credentialStore, hasPlan: $hasPlusPlan)
            }

            Section {
                Picker(String(localized: "Open Feather", bundle: .app), selection: $hotkey) {
                    ForEach(HotkeyPreset.allCases) { preset in
                        Text(preset.symbol).tag(preset)
                    }
                }
                .pointingHandCursor()
            } header: {
                Text("Shortcut", bundle: .app)
            } footer: {
                if !hotkeyManager.isRegistered {
                    Label(String(localized: "Another app is using this shortcut. Choose a different one.", bundle: .app), systemImage: "exclamationmark.triangle.fill")
                        .font(.callout)
                        .foregroundStyle(.red)
                }
            }

            Section {
                Toggle(isOn: launchAtLoginBinding) {
                    Text("Open Feather at login", bundle: .app)
                    Text("Starts Feather in the background when you sign in to your computer.", bundle: .app)
                }
                .pointingHandCursor()
            } header: {
                Text("Startup", bundle: .app)
            }

            Section {
                SettingsButton(title: String(localized: "Show Welcome Guide…", bundle: .app), symbol: "questionmark.circle") {
                    onboardingCompleted = false
                }
            }
        }
        .formStyle(.grouped)
        .onAppear { launchAtLogin = SMAppService.mainApp.status == .enabled }
    }

    // MARK: - Replies

    private var repliesView: some View {
        Form {
            Section {
                InstructionsEditor(text: $customInstructions)
            } header: {
                Text("Instructions", bundle: .app)
            } footer: {
                Text("Feather follows these in every reply. Write your own or add a suggestion.", bundle: .app)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .sectionFooter()
            }

            Section {
                Toggle(isOn: $includeScreenshot) {
                    Text("Include a screenshot of the active window", bundle: .app)
                    Text("Gives the model visual context. Requires Screen Recording.", bundle: .app)
                }
                .pointingHandCursor()
            } header: {
                Text("Context", bundle: .app)
            } footer: {
                Text("Nothing is captured until you press the shortcut, and the context is discarded when the panel closes.", bundle: .app)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .sectionFooter()
            }

            ReplyStyleSection()

            if FeatherPlus.isEnabled() {
                ReplySyncSection(isSignedIn: isSignedIn) { selectedSection = .general }
            }
        }
        .formStyle(.grouped)
    }

    // MARK: - Permissions

    private var permissionsView: some View {
        Form {
            Section {
                PermissionsView(monitor: permissions)
            } footer: {
                Text("Feather needs both permissions to read the context around your cursor and paste replies.", bundle: .app)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .sectionFooter()
            }
        }
        .formStyle(.grouped)
    }
}

/// The custom instructions field: a roomy editor with a placeholder and one-click suggestions.
private struct InstructionsEditor: View {
    @Binding var text: String

    private static var suggestions: [(label: String, instruction: String)] {
        [
            (String(localized: "No emojis", bundle: .app), String(localized: "Do not use emojis.", bundle: .app)),
            (String(localized: "No em dashes", bundle: .app), String(localized: "Do not use em dashes.", bundle: .app)),
            (String(localized: "Keep it short", bundle: .app), String(localized: "Keep replies short and to the point.", bundle: .app)),
            (String(localized: "Friendly tone", bundle: .app), String(localized: "Write in a warm, friendly tone.", bundle: .app)),
        ]
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            TextEditor(text: $text)
                .font(.body)
                .scrollContentBackground(.hidden)
                .padding(.vertical, 4)
                .frame(minHeight: 110, maxHeight: 220)
                .overlay(alignment: .topLeading) {
                    if text.isEmpty {
                        Text("For example: Write in a friendly tone and keep replies short.", bundle: .app)
                            .foregroundStyle(.tertiary)
                            .padding(.leading, 5)
                            .padding(.top, 4)
                            .allowsHitTesting(false)
                    }
                }
                .accessibilityLabel(String(localized: "Instructions", bundle: .app))
            HStack(spacing: 6) {
                ForEach(Self.suggestions, id: \.instruction) { suggestion in
                    SettingsButton(title: suggestion.label, symbol: "plus") {
                        add(suggestion.instruction)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(text.contains(suggestion.instruction))
                }
            }
        }
    }

    /// Appends the instruction on its own line.
    private func add(_ instruction: String) {
        let current = text.trimmingCharacters(in: .whitespacesAndNewlines)
        text = current.isEmpty ? instruction : current + "\n" + instruction
    }
}

/// How replies read: tone, length, and language. Each choice reaches the prompt as a writing
/// preference (`ReplyStyle`).
private struct ReplyStyleSection: View {
    @AppStorage(SettingsKey.replyTone) private var tone: ReplyTone = .natural
    @AppStorage(SettingsKey.replyLength) private var length: ReplyLength = .matchRequest
    @AppStorage(SettingsKey.replyLanguage) private var language: ReplyLanguage = .conversation

    var body: some View {
        Section {
            Picker(String(localized: "Tone", bundle: .app), selection: $tone) {
                ForEach(ReplyTone.allCases) { Text($0.title).tag($0) }
            }
            .pointingHandCursor()
            Picker(String(localized: "Length", bundle: .app), selection: $length) {
                ForEach(ReplyLength.allCases) { Text($0.title).tag($0) }
            }
            .pointingHandCursor()
            Picker(String(localized: "Language", bundle: .app), selection: $language) {
                ForEach(ReplyLanguage.allCases) { Text($0.title).tag($0) }
            }
            .pointingHandCursor()
        } header: {
            Text("Style", bundle: .app)
        } footer: {
            Text("Applies to every reply. Your instructions above can refine it.", bundle: .app)
                .font(.callout)
                .foregroundStyle(.secondary)
                .sectionFooter()
        }
    }
}

/// Whether these settings follow the user to other computers (`ReplySettingsSync`). Signed out, it
/// offers the sign-in, which lives with the account at the top of General.
private struct ReplySyncSection: View {
    let isSignedIn: Bool
    let showAccount: () -> Void

    var body: some View {
        Section {
            HStack(spacing: 12) {
                Image(systemName: isSignedIn ? "checkmark.icloud" : "icloud")
                    .imageScale(.large)
                    .foregroundStyle(isSignedIn ? Color.accentColor : .secondary)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    if isSignedIn {
                        Text("Saved to your account", bundle: .app)
                        Text("Every computer signed in to your Feather account uses these settings.", bundle: .app)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    } else {
                        Text("Use these settings on every computer", bundle: .app)
                        Text("Sign in to a free Feather account to keep them in sync.", bundle: .app)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 12)
                if !isSignedIn {
                    SettingsButton(title: String(localized: "Go to Account", bundle: .app), symbol: "person.crop.circle", action: showAccount)
                }
            }
            .padding(.vertical, 2)
        } header: {
            Text("Sync", bundle: .app)
        }
    }
}

private extension ReplyTone {
    var title: String {
        switch self {
        case .natural: String(localized: "Natural", bundle: .app)
        case .friendly: String(localized: "Friendly", bundle: .app)
        case .professional: String(localized: "Professional", bundle: .app)
        case .casual: String(localized: "Casual", bundle: .app)
        }
    }
}

private extension ReplyLength {
    var title: String {
        switch self {
        case .matchRequest: String(localized: "Match the request", bundle: .app)
        case .short: String(localized: "Short", bundle: .app)
        case .detailed: String(localized: "Detailed", bundle: .app)
        }
    }
}

private extension ReplyLanguage {
    var title: String {
        switch self {
        case .conversation: String(localized: "Same as the conversation", bundle: .app)
        case .english: String(localized: "English", bundle: .app)
        case .portuguese: String(localized: "Portuguese", bundle: .app)
        }
    }
}

private struct SectionIcon: View {
    let symbol: String
    let tint: Color

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: 22, height: 22)
            .background(tint.gradient, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .accessibilityHidden(true)
    }
}

/// Text after a decorative icon, which VoiceOver skips so the text is read once.
struct DecoratedLabel: View {
    let title: String
    let symbol: String

    var body: some View {
        Label {
            Text(title)
        } icon: {
            Image(systemName: symbol)
                .accessibilityHidden(true)
        }
        .labelStyle(.titleAndIcon)
    }
}

/// A Settings button with visible text after a decorative icon, like the desktop app's `textButton`.
/// `accessibilityTitle` names it more precisely than the text does.
struct SettingsButton: View {
    let title: String
    let symbol: String
    var accessibilityTitle: String?
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            DecoratedLabel(title: title, symbol: symbol)
        }
        .accessibilityLabel(accessibilityTitle ?? title)
        .pointingHandCursor()
    }
}

struct StatusBadge: View {
    let text: String
    let color: Color

    var body: some View {
        HStack(spacing: 5) {
            Circle()
                .fill(color)
                .frame(width: 7, height: 7)
            Text(text)
                .foregroundStyle(.secondary)
        }
    }
}

extension View {
    /// Lays a Form section footer across the section's full width, aligned left. Left alone,
    /// grouped forms on macOS wrap a long footer into a narrow, centered column.
    func sectionFooter() -> some View {
        frame(maxWidth: .infinity, alignment: .leading)
            .multilineTextAlignment(.leading)
    }
}
