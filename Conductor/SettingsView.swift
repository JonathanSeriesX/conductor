import SwiftUI

/// Tabs, as System Settings and Mail have them, so no pane is taller than the screen.
struct SettingsView: View {
    var body: some View {
        TabView {
            Tab("General", systemImage: "gearshape") { GeneralSettings() }
            Tab("Accounts", systemImage: "person.crop.circle") { AccountSettings() }
            Tab("Notifications", systemImage: "bell") { NotificationSettings() }
            Tab("Advanced", systemImage: "slider.horizontal.3") { AdvancedSettings() }
        }
        .frame(width: 460, height: 420)  // the grouped forms scroll and report no height of their own
    }
}

private struct GeneralSettings: View {
    @AppStorage("defaultSource", store: .conductor) private var defaultSource = "assigned"
    @AppStorage("hideDone", store: .conductor) private var hideDone = true
    @Environment(Session.self) private var session
    /// The app's own AppleLanguages override, as System Settings › Language & Region › Applications writes it;
    /// empty follows the system. Read once: the picker, not the defaults, is the source while the pane is open.
    @State private var language =
        (UserDefaults.conductor.persistentDomain(forName: UserDefaults.conductorDomain)?["AppleLanguages"]
        as? [String])?.first ?? ""
    /// Every language the app ships, by its own name, English first.
    private static let languages: [(code: String, name: String)] = {
        let codes = Bundle.main.localizations.filter { $0 != "Base" }
        let named = codes.map { code -> (code: String, name: String) in
            let name = Locale(identifier: code).localizedString(forIdentifier: code) ?? code
            return (code, name.localizedCapitalized)
        }
        return named.sorted { a, b in a.code == "en" || (b.code != "en" && a.name < b.name) }
    }()

    var body: some View {
        Form {
            Section("Sidebar") {
                Picker("Open at launch", selection: $defaultSource) {
                    ForEach(Smart.allCases, id: \.rawValue) { Text($0.title).tag($0.rawValue) }
                }
                Toggle("Hide Done issues by default", isOn: $hideDone)
                Text(
                    "New lists start on the Not done status chip; switch any list to Any status or Done from the chip."
                )
                .font(.caption).foregroundStyle(.secondary)
                if !session.hiddenPresets.isEmpty {
                    Button("Show \(session.hiddenPresets.count) Hidden Sidebar Items") { session.showHiddenPresets() }
                }
            }
            Section("Language") {
                Picker("Language", selection: $language) {
                    Text("System Default").tag("")
                    Divider()
                    ForEach(Self.languages, id: \.code) { Text(verbatim: $0.name).tag($0.code) }
                }
                .onChange(of: language) { _, code in
                    if code.isEmpty {
                        UserDefaults.conductor.removeObject(forKey: "AppleLanguages")
                    } else {
                        UserDefaults.conductor.set([code], forKey: "AppleLanguages")
                    }
                }
                HStack {
                    Text("Takes effect the next time Conductor opens.").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("Relaunch Now") {
                        let config = NSWorkspace.OpenConfiguration()
                        config.createsNewApplicationInstance = true
                        Task {
                            // First, or the new copy starts beside this one's wait and names writes about to land.
                            await OutgoingWrites.shared.landed(within: .seconds(5))
                            // With no new copy, quitting this one would leave none running.
                            guard
                                (try? await NSWorkspace.shared.openApplication(
                                    at: Bundle.main.bundleURL, configuration: config)) != nil
                            else { return }
                            // Not from inside the main queue's own block: see `OutgoingWrites.mayQuit`.
                            RunLoop.main.perform { MainActor.assumeIsolated { NSApp.terminate(nil) } }
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
    }
}

/// Keep the saved order, including accounts that couldn't connect at launch.
private struct AccountSettings: View {
    @Environment(Session.self) private var session
    @Environment(\.openWindow) private var openWindow
    @State private var signingOut: Account?
    @State private var changing: Account?
    @State private var expanded: UUID?
    @State private var editing = false

    var body: some View {
        Form {
            Section {
                ForEach(session.accounts) { account in
                    let st = session.state(account.id)
                    let host = account.site.host() ?? ""
                    let email = st?.me?.emailAddress.flatMap { $0.isEmpty ? nil : $0 } ?? account.email
                    let open = expanded == account.id
                    VStack(alignment: .leading, spacing: 10) {
                        HStack(spacing: 10) {
                            Image(systemName: "circle.fill").foregroundStyle(st?.color ?? .secondary).imageScale(.small)
                                .accessibilityHidden(true)  // the account's colour, beside its name
                            VStack(alignment: .leading, spacing: 2) {
                                Text(st?.title ?? host).fontWeight(.medium).lineLimit(1)
                                // Too long for the line, it breaks before a dot or the "@", not inside a word.
                                Text(verbatim: "\(host)\n\(email)".replacing(/[.@]/) { "\u{200B}\($0.output)" })
                                    .accessibilityLabel(Text(verbatim: "\(host)\n\(email)"))
                                    .font(.caption).foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            Spacer(minLength: 0)
                            Group {
                                if account.oauth != nil {
                                    Text(verbatim: "OAuth")
                                } else {
                                    Text(account.isServer ? "Personal access token" : "API token")
                                }
                            }.font(.caption).foregroundStyle(.secondary).fixedSize()
                            Button(open ? "Close" : "Details") {
                                editing = false
                                expanded = open ? nil : account.id
                            }
                            .accessibilityHint(st?.title ?? host)
                        }
                        if open {
                            if editing, let st {
                                AccountEditor(st) { editing = false }
                            } else {
                                HStack {
                                    if st != nil {
                                        Button("Edit") { editing = true }
                                    }
                                    Button(account.oauth == nil ? "Update Sign-In" : "Reconnect") { changing = account }
                                    Spacer(minLength: 8)
                                    Button("Sign Out…") { signingOut = account }
                                }
                                .buttonStyle(.bordered)
                            }
                        }
                    }
                    .padding(.vertical, 3)
                }
            } header: {
                HStack {
                    Text("Accounts")
                    Spacer()
                    Button("Add Account…", systemImage: "plus") {
                        openWindow(id: session.needsSignIn ? "login" : "addAccount")
                    }
                    .buttonStyle(.borderless)
                    .disabled(session.isRestoring && session.accounts.isEmpty)
                }
            }
        }
        .formStyle(.grouped)
        .sheet(item: $changing) { LoginView(isSheet: true, updating: $0) }
        .signOutDialog($signingOut, session: session)
    }
}

struct AccountEditor: View {
    private let st: AccountState
    private let done: () -> Void
    @State private var name: String
    @State private var color: String

    init(_ state: AccountState, done: @escaping () -> Void) {
        st = state
        self.done = done
        _name = State(initialValue: state.title)
        _color = State(initialValue: state.colorName)
    }

    var body: some View {
        HStack {
            namedField("Name", text: $name).labelsHidden().textFieldStyle(.roundedBorder)
            Picker("Colour", selection: $color) {
                ForEach(Palette.names, id: \.self) { value in
                    Label {
                        Text(Palette.title(value))
                    } icon: {
                        Image(nsImage: Palette.swatch(value))
                    }.tag(value)
                }
            }
            .labelsHidden().fixedSize()
            Button("Cancel", action: done).keyboardShortcut(.cancelAction)
            Button("Save") {
                if name != st.title { st.rename(name) }
                if color != st.colorName { st.setColor(color) }
                done()
            }
            .keyboardShortcut(.defaultAction)
        }
    }
}

extension View {
    func signOutDialog(_ account: Binding<Account?>, session: Session) -> some View {
        modifier(SignOutDialog(account: account, session: session))
    }
}

private struct SignOutDialog: ViewModifier {
    @Binding var account: Account?
    let session: Session
    @State private var failed: Account?

    private func signOut(_ selected: Account) {
        // Let the confirmation or a previous error close before presenting another alert.
        DispatchQueue.main.async {
            if !session.remove(selected) { failed = selected }
        }
    }

    func body(content: Content) -> some View {
        content.confirmationDialog(
            "Sign out of \(account?.label ?? "")?",
            isPresented: Binding(get: { account != nil }, set: { if !$0 { account = nil } }),
            titleVisibility: .visible, presenting: account
        ) { selected in
            Button("Sign Out", role: .destructive) { signOut(selected) }
            Button("Cancel", role: .cancel) {}
        } message: { selected in
            let warning = String(
                localized:
                    "Signing out deletes this account’s sign-in details, cache, unsent drafts, saved filters, Bin items and reminders from this Mac. It also clears recent searches that included this account. Nothing changes in Jira."
            )
            if session.accounts.contains(where: { $0.id != selected.id && $0.site == selected.site }) {
                let shared = String(localized: "Older reminders shared by accounts on this site will also be deleted.")
                Text(verbatim: "\(warning)\n\n\(shared)")
            } else {
                Text(warning)
            }
        }
        .alert(
            "Couldn’t sign out", isPresented: Binding(get: { failed != nil }, set: { if !$0 { failed = nil } }),
            presenting: failed
        ) { selected in
            Button("Retry") { signOut(selected) }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text(
                "Conductor couldn’t update the Keychain. Your account and data are still on this Mac. Check that the Keychain is unlocked and try again."
            )
        }
    }
}

private struct NotificationSettings: View {
    @Environment(Session.self) private var session
    @AppStorage("notificationsEnabled", store: .conductor) private var notifications = true
    @AppStorage("pollMinutes", store: .conductor) private var pollMinutes = 0

    var body: some View {
        Form {
            Section("Notifications") {
                Toggle("Notify about assignments, comments and status changes", isOn: $notifications)
                Picker("Check every", selection: $pollMinutes) {
                    // Show a single duration only when it applies in the background too.
                    let defaults = Set(
                        session.accounts.flatMap {
                            [Notifier.minutes($0, setting: 0), Notifier.minutes($0, setting: 0, background: true)]
                        })
                    if let minutes = defaults.first, defaults.count == 1 {
                        (Text("Default") + Text(verbatim: " · ")
                            + Text(Duration.seconds(minutes * 60), format: .units(allowed: [.minutes], width: .wide)))
                            .tag(0)
                    } else {
                        Text("Default").tag(0)
                    }
                    // The stored value stays on the list even when it is not one of the presets.
                    ForEach(Set([1, 2, 3, 5, 10, 15, 30] + [pollMinutes]).subtracting([0]).sorted(), id: \.self) { n in
                        Text(Duration.seconds(n * 60), format: .units(allowed: [.minutes], width: .wide)).tag(n)
                    }
                }
                .disabled(!notifications)
                Text("Covers issues you are assigned to, reported or are watching, on every account.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}

private struct AdvancedSettings: View {
    @Environment(Session.self) private var session
    @State private var selected: UUID?
    @State private var cacheSize: Int64?
    @State private var searches = true
    @State private var cache = false
    @State private var confirming = false
    @State private var clearing = false

    private var scope: String {
        session.accounts.first { $0.id == selected }.map(session.distinctName) ?? String(localized: "All Accounts")
    }

    private var offline: Bool {
        session.accounts.contains { account in
            guard selected == nil || selected == account.id else { return false }
            guard let state = session.state(account.id) else { return true }
            return state.error.map { !$0.isQuota } ?? false || Connectivity.shared.offlineHosts.contains(state.host)
        }
    }

    var body: some View {
        Form {
            Section {
                Text("Version \(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?")")
                    .foregroundStyle(.secondary)
            }
            Section("Local Data") {
                if session.accounts.count > 1 {
                    Picker("Account", selection: $selected) {
                        ForEach(session.accounts) { account in
                            Text(verbatim: session.distinctName(account)).tag(Optional(account.id))
                        }
                        Divider()
                        Text("All Accounts").tag(UUID?.none)
                    }
                }
                VStack(alignment: .leading, spacing: 9) {
                    Toggle("Recent searches", isOn: $searches)
                    HStack {
                        Toggle("Cached issues and Spotlight results", isOn: $cache)
                        Spacer()
                        if let cacheSize {
                            Text(ByteCountFormatter.string(fromByteCount: cacheSize, countStyle: .file))
                                .foregroundStyle(.secondary).fixedSize()
                        }
                    }
                }
                .toggleStyle(.checkbox)
                .padding(.vertical, 3)
                HStack {
                    Spacer()
                    if clearing { ProgressView().controlSize(.small) }
                    Button("Clear Selected…") { confirming = true }
                        .disabled(!searches && !cache || session.accounts.isEmpty)
                        .alert("Clear local data for \(scope)?", isPresented: $confirming) {
                            Button("Cancel", role: .cancel) {}
                            Button("Clear", role: .destructive) { clear() }
                        } message: {
                            Text(confirmation)
                        }
                }
            }
            .disabled(clearing)
        }
        .formStyle(.grouped)
        .onChange(of: session.accounts.map(\.id), initial: true) { _, ids in
            // Never silently widen a selection to All Accounts after a sign-out.
            confirming = false
            if selected.map(ids.contains) != true { selected = ids.first }
        }
        .task(id: selected) {
            cacheSize = nil
            let bytes = await DiskCache.size(for: selected)
            if !Task.isCancelled { cacheSize = bytes }
        }
    }

    private var confirmation: String {
        var lines: [String] = []
        if searches { lines.append(String(localized: "Recent searches")) }
        if cache { lines.append(String(localized: "Cached issues and Spotlight results")) }
        if cache && offline {
            lines.append(String(localized: "Offline accounts can’t reload issues until they reconnect."))
        }
        if cache {
            lines += session.accounts.filter { selected == nil || selected == $0.id }.compactMap { account in
                Quota.shared.pauses[account.id].map {
                    QuotaBanner.paused(session.distinctName(account), resumes: $0.resumes)
                }
            }
        }
        return lines.joined(separator: "\n")
    }

    private func clear() {
        let id = selected
        if searches { session.clearRecentSearches(including: id) }
        guard cache else { return }
        clearing = true
        Task {
            await session.clearCache(for: id)
            let bytes = await DiskCache.size(for: id)
            if id == selected { cacheSize = bytes }
            clearing = false
        }
    }
}
