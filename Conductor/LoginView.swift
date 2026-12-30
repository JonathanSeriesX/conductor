import AuthenticationServices
import SwiftUI

struct LoginView: View {
    /// Cancel and success dismiss the account window or update sheet, never the main window.
    var isSheet = false
    /// Reconnect or change methods in place. A replacement must identify the same user.
    var updating: Account?
    @Environment(\.webAuthenticationSession) private var browser
    @State private var useToken: Bool
    @State private var serverHint = false
    @State private var work: Task<Void, Never>?
    @State private var choices: (tokens: OAuth.Tokens, sites: [OAuth.Site])?
    @State private var selectedSite: UUID?

    init(isSheet: Bool = false, updating: Account? = nil) {
        self.isSheet = isSheet
        self.updating = updating
        _useToken = State(initialValue: updating.map { $0.oauth == nil } ?? false)
    }

    @Environment(Session.self) private var session
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismissWindow) private var dismissWindow
    @State private var site = ""
    @State private var email = ""
    @State private var token = ""
    @State private var error: String?

    @State private var busy = false
    @State private var openingTokenPage = false
    @Environment(\.openURL) private var openURL
    @FocusState private var editingSite: Bool
    @FocusState private var editingToken: Bool
    private var server: Bool {
        Account.normalizeSite(site).map { Account(site: $0, email: "", token: "").isServer } ?? serverHint
    }
    private var canSubmit: Bool {
        Account.normalizeSite(site) != nil && (server || email.contains("@")) && !token.isEmpty && !busy
    }

    var body: some View {
        // As a window the card is the window: a background behind it, not a backdrop that fills a frame.
        if isSheet { card } else { card.padding(.top, 8).background(Backdrop()) }
    }

    private var card: some View {
        VStack(spacing: 18) {
            Image(decorative: "Tickets")
                .frame(height: 47)
            Text(title).font(.largeTitle.weight(.semibold)).accessibilityAddTraits(.isHeader)
            if useToken {
                tokenFields
            } else if let updating {
                Text(verbatim: updating.label).foregroundStyle(Color.supportingText).multilineTextAlignment(.center)
            }
            if let error {
                Label(error, systemImage: "exclamationmark.triangle").font(.callout).foregroundStyle(.primary)
                    .multilineTextAlignment(.center)
            } else if !isSheet, Keychain.isUnavailable {
                // Accounts may be stored but unreadable (a denied prompt): say so rather than look signed out.
                Text("Couldn't read the Keychain (error \(Int(Keychain.lastStatus))).")
                    .font(.callout).foregroundStyle(Color.warningText).multilineTextAlignment(.center)
            }

            if useToken {
                tokenActions
                if updating?.isServer != true {
                    Button("Sign in with Atlassian instead") { changeMethod() }
                        .buttonStyle(.link).font(.footnote).disabled(busy)
                }
            } else {
                cloudActions
            }

            #if !APP_STORE
                VStack(spacing: 4) {
                    Text("Non-commercial use only").fontWeight(.semibold)
                    Link(
                        "For commercial use, get the Mac App Store version.",
                        destination: URL(string: "https://conductor.evgenii.org")!
                    )
                    .font(.footnote)
                }
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(10)
                .frame(maxWidth: .infinity)
                .background(.red.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
            #endif
        }
        .padding(32)
        .frame(width: 400)
        // Signed in, or about to be: the list window takes over. The system restores this card from a launch that
        // had no account, and only the main window checks the accounts, so it waited for good with none sent; and
        // an account the 20 s retry brings back after an offline launch now returns the list.
        .onChange(of: !isSheet && (session.isSignedIn || session.isRestoring), initial: true) { _, takeOver in
            guard takeOver else { return }
            // A turn later: by then a main window the system restores beside the card is there, and a card dismissed
            // in the turn it appeared stayed open.
            Task {
                // Closed windows stay in the list: only one on screen or in the Dock counts.
                if !NSApp.windows.contains(where: {
                    $0.identifier?.rawValue.hasPrefix("main") == true && ($0.isVisible || $0.isMiniaturized)
                }) {
                    openWindow(id: "main")
                }
                dismissWindow(id: "login")
            }
        }
        .onChange(of: error) { if let error { Speech.post(error) } }
        .onDisappear {
            work?.cancel()
            choices = nil
            token = ""
        }
        .onAppear {
            guard let updating else {
                useToken = false
                error = nil
                return
            }
            site = updating.site.absoluteString
            // A Server account's email is its username, which the greyed field does not show.
            if !updating.isServer, updating.email.contains("@") { email = updating.email }
            // The token, not the site: a token pasted into the selected site would replace it.
            editingToken = useToken
        }
    }

    private var cloudActions: some View {
        VStack(spacing: 14) {
            if let choices {
                Picker("Site", selection: $selectedSite) {
                    ForEach(choices.sites) { site in
                        Text(verbatim: site.url.host() ?? site.url.absoluteString).tag(Optional(site.id))
                    }
                }
                .disabled(busy)
            }
            Button(action: signIn) {
                HStack {
                    if busy { ActivityIndicator().controlSize(.small) }
                    Text(choices == nil ? "Sign in with Atlassian" : "Add Account")
                        .font(.title3.weight(.semibold))
                }
                .frame(maxWidth: .infinity, minHeight: 36)
            }
            .glassButton(prominent: true)
            .controlSize(.extraLarge)
            .keyboardShortcut(.defaultAction)
            .disabled(busy)

            Group {
                Button("Use an API token instead") { changeMethod() }
                if updating == nil {
                    Button("Jira Server or Data Center") { changeMethod(forServer: true) }
                }
            }
            .buttonStyle(.link).font(.body).disabled(busy)
            if isSheet {
                Button("Cancel") { dismiss() }.glassButton().keyboardShortcut(.cancelAction)
            }
        }
    }

    private func changeMethod(forServer: Bool = false) {
        serverHint = forServer
        if updating == nil { site = "" }
        error = nil
        choices = nil
        token = ""
        useToken.toggle()
        editingToken = useToken && updating != nil
        editingSite = useToken && updating == nil
    }

    private func signIn() {
        busy = true
        error = nil
        work = Task {
            defer {
                busy = false
                work = nil
            }
            do {
                let tokens: OAuth.Tokens
                let resource: OAuth.Site
                if let choices, let selected = choices.sites.first(where: { $0.id == selectedSite }) {
                    tokens = choices.tokens
                    resource = selected
                } else {
                    let attempt = OAuth.Attempt()
                    let callback = try await browser.authenticate(
                        using: attempt.start, callback: .customScheme(OAuth.scheme), additionalHeaderFields: [:])
                    try Task.checkCancellation()
                    tokens = try await attempt.exchange(callback)
                    let sites = try await OAuth.sites(tokens, for: updating)
                    try Task.checkCancellation()
                    guard sites.count == 1 else {
                        selectedSite = sites[0].id
                        choices = (tokens, sites)
                        return
                    }
                    resource = sites[0]
                }
                var account = Account(site: resource.url, email: "", token: "")
                account.oauth = OAuthGrant(cloudID: resource.id, tokens: tokens)
                try await session.add(account, replacing: updating)
                choices = nil
                if isSheet { dismiss() }
            } catch {
                choices = nil
                if !error.isCancelled && (error as? ASWebAuthenticationSessionError)?.code != .canceledLogin {
                    self.error = error.localizedDescription
                }
            }
        }
    }

    @ViewBuilder private var tokenFields: some View {
        Text(
            server
                ? "Sign in to Jira Server or Data Center with a personal access token."
                : "Sign in to Jira Cloud with an API token."
        )
        .foregroundStyle(Color.supportingText).multilineTextAlignment(.center)
        .fixedSize(horizontal: false, vertical: true)

        VStack(spacing: 10) {
            TextField(
                "Site", text: $site,
                prompt: serverHint ? Text(verbatim: "jira.example.com") : Text("yourteam.atlassian.net")
            ).accessibilityLabel("Site").focused($editingSite).disabled(
                updating?.oauth != nil)
            // A personal access token names its user itself, so a Server site has no username field. While the
            // site is typed it stays, greyed, or "acme." (a Server until ".atlassian.net") would make it blink.
            // The Update card keeps the row of the account's own kind.
            if updating.map({ !$0.isServer }) ?? (!server || (editingSite && !serverHint)) {
                TextField(
                    server ? "Username" : "Email", text: server ? .constant("") : $email,
                    prompt: server ? Text("Taken from the token") : Text(verbatim: "you@company.com")
                )
                .accessibilityLabel(server ? Text("Username") : Text("Email"))
                .disabled(server || (updating != nil && updating?.oauth == nil))
            }
            SecureField(
                server ? "Personal access token" : "API token", text: $token,
                prompt: Text(server ? "Personal access token" : "API token")
            )
            // With a nil content type, macOS still offers saved passwords for this form.
            .accessibilityLabel(server ? Text("Personal access token") : Text("API token"))
            .textContentType(.oneTimeCode)
            .focused($editingToken)
        }
        .textFieldStyle(.roundedBorder)
        .autocorrectionDisabled()
        .onSubmit { if canSubmit { submit() } }
    }

    @ViewBuilder private var tokenActions: some View {
        HStack {
            if isSheet {
                Button("Cancel") { dismiss() }.glassButton().controlSize(.large).keyboardShortcut(.cancelAction)
            }
            Button(action: submit) {
                if busy {
                    ActivityIndicator().controlSize(.small).frame(maxWidth: .infinity)
                } else {
                    Text(updating != nil ? "Update" : isSheet ? "Add" : "Sign In").frame(maxWidth: .infinity)
                }
            }
            .glassButton(prominent: true)
            .controlSize(.large)
            .disabled(!canSubmit)
            .keyboardShortcut(.defaultAction)
        }

        if server {
            // A site typed without a scheme is tried over https on the click, not while typed (CON-324).
            Button("Create a personal access token in your Jira profile") {
                let typed = site
                openingTokenPage = true
                Task {
                    defer { openingTokenPage = false }
                    if let page = await Account.tokenPage(for: typed), site == typed { openURL(page) }
                }
            }
            .buttonStyle(.link)
            .disabled(openingTokenPage || Account.normalizeSite(site) == nil)
            .font(.footnote)
        } else {
            Link(
                "Create an API token at id.atlassian.com",
                destination: URL(string: "https://id.atlassian.com/manage-profile/security/api-tokens")!
            )
            .font(.footnote)
        }
    }

    private var title: LocalizedStringKey {
        if !useToken, updating != nil { return updating?.oauth == nil ? "Update Sign-In" : "Reconnect" }
        guard updating == nil else { return server ? "Update Personal Access Token" : "Update API Token" }
        return isSheet ? "Add Account" : "Conductor"
    }

    private func submit() {
        guard let url = Account.normalizeSite(site) else { return }
        error = nil
        busy = true
        work = Task {
            defer {
                busy = false
                work = nil
            }
            do {
                let token = token.trimmingCharacters(in: .whitespaces)
                var url = url
                var account = Account(site: url, email: email.trimmingCharacters(in: .whitespaces), token: token)
                if account.isServer {
                    let me: JiraUser
                    do { me = try await JiraClient(account: account).myself() } catch {
                        // https is tried first; a site typed without a scheme that speaks no TLS gets one try over http.
                        guard let http = Account.plainHTTPSite(site, after: error) else { throw error }
                        url = http
                        account = Account(site: url, email: account.email, token: token)
                        me = try await JiraClient(account: account).myself()
                    }
                    account = Account(site: url, email: me.accountId, token: token)
                }
                if let updating {
                    // A Server token names its own user: another one's would sign this account in as them.
                    guard account.isServer == updating.isServer,
                        updating.oauth != nil || account.email.lowercased() == updating.email.lowercased()
                    else {
                        self.error = String(localized: "This token belongs to another user.")
                        return
                    }
                    guard !session.accounts.contains(where: { $0.id != updating.id && $0.isTwin(of: account) }) else {
                        self.error = String(localized: "This account is already signed in.")
                        return
                    }
                    // A new site keeps the account's id, and with it its sidebar slot, name, colour and windows.
                    account.id = updating.id
                }
                try await session.add(account, replacing: updating)
                // The first account: the onChange above hands the card over to the list window.
                if isSheet { dismiss() }
            } catch {
                // A site that failed to sign in, a mistyped one too, left Working Offline up with nothing to retry.
                if let host = url.host() { session.forget(host: host) }
                self.error = error.localizedDescription
            }
        }
    }
}

extension Account {
    /// Opens the sign-in card for a new token: the sidebar's menu and error mark, and a list that is empty for it.
    var updateTokenTitle: String {
        if oauth != nil { return String(localized: "Reconnect") }
        return isServer ? String(localized: "Update Personal Access Token…") : String(localized: "Update API Token…")
    }
}
