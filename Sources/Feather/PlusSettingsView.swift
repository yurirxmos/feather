import AppKit
import FeatherCore
import SwiftUI

/// The Feather account at the top of General: who is signed in, the plan, this month's usage, and
/// sign-in or sign-out. It is a `Section`, so it sits inside a `Form`. Buying a plan happens on the
/// website, from Upgrade in the sidebar.
struct PlusSettingsView: View {
    let credentialStore: any CredentialStore
    /// Tells the sidebar whether the account has a plan, so it can hide Upgrade.
    @Binding var hasPlan: Bool
    @AppStorage(SettingsKey.connection) private var connection: ConnectionKind = .openCodeGo
    @AppStorage(SettingsKey.model) private var model = OpenCodeGoProvider.defaultModel
    @State private var token: String?
    @State private var account: PlusAccount?
    @State private var isLoadingAccount = false
    @State private var signInTask: Task<Void, Never>?
    @State private var errorMessage: String?
    /// Set while switching accounts, so Feather Plus is in use again once the new account signs in.
    @State private var switchingAccounts = false
    @AppStorage(offerFeatherPlusKey) private var offerFeatherPlus = false
    @State private var isAskingToUsePlus = false
    /// The Debug section in the panel, for admins only. Only this switch is stored.
    @AppStorage(SettingsKey.debugEnabled) private var debugEnabled = false

    var body: some View {
        Group {
            accountSection
            if let account, account.plan != nil {
                modeSection
            }
            if account?.admin == true {
                debugSection
            }
        }
        .onAppear {
            token = credentialStore.plusToken()
            loadAccount()
        }
        .onChange(of: account) { _, value in
            hasPlan = value?.plan != nil
            // Debug mode belongs to an admin's account; leaving it on for another one would be
            // misleading, and the proxy would ignore it anyway.
            if value?.admin == false { debugEnabled = false }
        }
        // Plans change in the browser (checkout, the portal), so refresh on returning to the app.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            loadAccount()
        }
        .onDisappear {
            // Leaving the pane abandons a pending browser sign-in and frees its port.
            signInTask?.cancel()
        }
        .modifier(UseFeatherPlusAlert(isPresented: $isAskingToUsePlus, current: connection, accept: useFeatherPlus))
    }

    private var accountSection: some View {
        Section {
            if token == nil {
                signedOutRow
            } else {
                profile
                if let account, account.plan != nil {
                    ForEach(account.usage, id: \.limit) { usage in
                        UsageRow(usage: usage)
                    }
                }
            }
        } header: {
            Text("Account", bundle: .app)
        } footer: {
            footer
                .sectionFooter()
        }
    }

    /// The three modes a paying account can pick; the server maps each to its OpenRouter model.
    private var modeSection: some View {
        Section {
            Picker(
                String(localized: "Reply mode", bundle: .app),
                selection: Binding(
                    get: { FeatherPlusProvider.mode(for: model) },
                    set: { model = FeatherPlusProvider.mode(for: $0) }
                )
            ) {
                ForEach(FeatherPlusProvider.modes, id: \.self) { mode in
                    Text(modeName(mode)).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .pointingHandCursor()
        } header: {
            Text("Reply mode", bundle: .app)
        } footer: {
            Text(verbatim: modeSummary(FeatherPlusProvider.mode(for: model)))
                .sectionFooter()
        }
    }

    /// One-line hint for the active mode, shown under the picker. Only static localized keys are
    /// used; legacy and unknown stored modes are normalized to Balanced by `mode(for:)`.
    private func modeSummary(_ mode: String) -> String {
        switch mode {
        case "rapido": String(localized: "Fast — instant answers", bundle: .app)
        case "high": String(localized: "High — more care for long or complex text", bundle: .app)
        default: String(localized: "Balanced — everyday writing", bundle: .app)
        }
    }

    private func modeName(_ mode: String) -> String {
        switch mode {
        case "rapido": String(localized: "Fast", bundle: .app)
        case "high": String(localized: "High", bundle: .app)
        default: String(localized: "Balanced", bundle: .app)
        }
    }

    /// Shown only while the signed-in account is an admin. The panel keeps the debug details in
    /// memory and shows them below the reply.
    private var debugSection: some View {
        Section {
            Toggle(isOn: $debugEnabled) {
                Text("Show debug details in the panel", bundle: .app)
            }
            .toggleStyle(.switch)
            .pointingHandCursor()
        } header: {
            Text("Debug", bundle: .app)
        } footer: {
            Text("Shows the context and screenshot sent, and what the server did with them, below each reply. Nothing is saved or logged.", bundle: .app)
                .sectionFooter()
        }
    }

    // MARK: - Signed out

    private var signedOutRow: some View {
        HStack(spacing: 14) {
            Image(systemName: "person.crop.circle.fill")
                .resizable()
                .frame(width: 44, height: 44)
                .foregroundStyle(.tertiary)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text("Not signed in", bundle: .app)
                    .font(.headline)
                Text("Free. Keeps your reply settings on every computer.", bundle: .app)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 12)
            if signInTask != nil {
                ProgressView()
                    .controlSize(.small)
                SettingsButton(title: String(localized: "Cancel", bundle: .app), symbol: "xmark.circle") {
                    signInTask?.cancel()
                }
            } else {
                SettingsButton(title: String(localized: "Sign in…", bundle: .app), symbol: "person.crop.circle", action: signIn)
            }
        }
        .padding(.vertical, 6)
    }

    // MARK: - Signed in

    /// Who is signed in, with the plan under the address and the actions as icons, like the provider rows.
    private var profile: some View {
        HStack(spacing: 14) {
            Text(String(account?.email.first ?? " ").uppercased())
                .font(.title3.weight(.semibold))
                .foregroundStyle(.white)
                .frame(width: 44, height: 44)
                .background(ProviderIcon.featherBlue, in: Circle())
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                if let account {
                    Text(account.email)
                        .font(.headline)
                        .textSelection(.enabled)
                    if let plan = account.plan {
                        StatusBadge(text: plan.displayName, color: .green)
                    } else {
                        Text("Free account", bundle: .app)
                            .foregroundStyle(.secondary)
                    }
                } else if isLoadingAccount {
                    ProgressView()
                        .controlSize(.small)
                }
            }
            Spacer(minLength: 12)
            if account?.plan != nil {
                iconButton("creditcard", String(localized: "Manage subscription…", bundle: .app), action: openBilling)
            }
            iconButton("rectangle.portrait.and.arrow.right", String(localized: "Sign out", bundle: .app), action: signOut)
        }
        .padding(.vertical, 6)
    }

    private func iconButton(_ systemName: String, _ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .imageScale(.large)
        }
        .buttonStyle(.borderless)
        // The window focuses its first control on opening, and the account leads General, so a
        // ring would sit on these icons every time Settings opens.
        .focusEffectDisabled()
        // A tooltip names the action; the trailing "…" belongs on buttons that open something.
        .help(label.hasSuffix("…") ? String(label.dropLast()) : label)
        .accessibilityLabel(label)
        .pointingHandCursor()
    }

    @ViewBuilder
    private var footer: some View {
        if let errorMessage {
            HStack(spacing: 10) {
                Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.red)
                if token != nil {
                    SettingsButton(title: String(localized: "Retry", bundle: .app), symbol: "arrow.clockwise", action: loadAccount)
                        .buttonStyle(.link)
                }
            }
            .font(.callout)
        } else if token == nil {
            Text("Sign-in continues in your browser.", bundle: .app)
                .font(.callout)
                .foregroundStyle(.secondary)
        } else if let periodEnd = account?.periodEnd, account?.plan != nil {
            Text("Resets on \(periodEnd.formatted(date: .abbreviated, time: .omitted)).", bundle: .app)
                .font(.callout)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: - Actions

    private func signIn() {
        errorMessage = nil
        signInTask = Task {
            do {
                token = try await PlusAuth.signIn(store: credentialStore)
                offerFeatherPlus = true
                credentialsDidChange(preferring: .featherPlus)
                loadAccount()
            } catch is CancellationError {
                // The user cancelled or left the pane.
            } catch {
                errorMessage = PlusAuthError.message(for: error)
            }
            signInTask = nil
        }
    }

    private func loadAccount() {
        guard let token, !isLoadingAccount else { return }
        isLoadingAccount = true
        errorMessage = nil
        Task {
            defer { isLoadingAccount = false }
            do {
                let loaded = try await PlusAuth.account(token: token)
                account = loaded
                // Once a newly signed-in account has a plan, ask to reply with it.
                if offerFeatherPlus, loaded.plan != nil {
                    offerFeatherPlus = false
                    if connection != .featherPlus { isAskingToUsePlus = true }
                }
            } catch PlusAuthError.unauthorized {
                credentialStore.deletePlusToken()
                credentialsDidChange()
                self.token = nil
                account = nil
                errorMessage = PlusAuthError.unauthorized.errorDescription
            } catch {
                errorMessage = PlusAuthError.message(for: error)
            }
        }
    }

    private func openBilling() {
        Task { await PlusAuth.openWebsite(path: FeatherPlus.accountPath, store: credentialStore) }
    }

    private func useFeatherPlus() {
        // Switching to Plus starts on the default mode (Equilibrado), not another provider's model.
        model = FeatherCore.Settings.model(afterChangingTo: .featherPlus, preserving: model)
        connection = .featherPlus
    }

    /// Signing in or out changes which providers are set up; the Connection pane's rule decides
    /// whether Feather Plus is now the one in use.
    private func credentialsDidChange(preferring preferred: ConnectionKind? = nil) {
        let setUp = FeatherCore.Settings.providersSetUp(in: credentialStore, plusAvailable: FeatherPlus.isProviderEnabled())
        var next = FeatherCore.Settings.connection(current: connection, setUp: setUp, preferring: preferred)
        if switchingAccounts, setUp.contains(.featherPlus) {
            next = .featherPlus
            switchingAccounts = false
        }
        guard next != connection else { return }
        model = FeatherCore.Settings.model(afterChangingTo: next, preserving: model)
        connection = next
    }

    private func signOut() {
        switchingAccounts = connection == .featherPlus
        debugEnabled = false
        PlusAuth.signOut(store: credentialStore)
        token = nil
        account = nil
        errorMessage = nil
        credentialsDidChange()
        // Signing out is how you switch accounts, so open the sign-in right away.
        signIn()
    }
}

private struct UsageRow: View {
    let usage: PlusAccount.Usage

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("This month's allowance", bundle: .app)
                Spacer()
                // Usage is model cost; it is shown as a share of the allowance, never as money.
                Text("\(usage.percentUsed)% used", bundle: .app)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            ProgressView(value: Double(usage.percentUsed), total: 100)
                .tint(usage.used >= usage.limit ? .orange : .accentColor)
        }
        .padding(.vertical, 2)
    }
}

private extension PlusAccount.Plan {
    /// Monthly and yearly are the same Feather Plus, so the name says how it is billed.
    var displayName: String {
        switch self {
        case .monthly: String(localized: "Feather Plus · Monthly", bundle: .app)
        case .yearly: String(localized: "Feather Plus · Yearly", bundle: .app)
        }
    }
}
