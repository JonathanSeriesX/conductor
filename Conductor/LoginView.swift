import SwiftUI

struct LoginView: View {
    /// Adds an account to those signed in: the sidebar's sheet, or the window Settings opens. `dismiss` closes
    /// either on Cancel and Add, never the main window.
    var isSheet = false
    /// A new token for this account, Jira having rejected its own. The user stays; the site may change (a Server that
    /// moved host, a renamed Cloud site), and the account keeps its id.
    var updating: Account?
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
        Account.normalizeSite(site).map { Account(site: $0, email: "", token: "").isServer } ?? false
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
            Image(systemName: "ticket.fill")
                .font(.system(size: 44, weight: .medium))
                .foregroundStyle(
                    .linearGradient(colors: [.indigo, .cyan], startPoint: .topLeading, endPoint: .bottomTrailing))
            Text(title).font(.largeTitle.weight(.semibold))
            Text(
                server
                    ? "Sign in to Jira Server or Data Center with a personal access token."
                    : "Sign in to Jira Cloud with an API token."
            )
            .foregroundStyle(.secondary).multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)

            VStack(spacing: 10) {
                TextField("Site", text: $site, prompt: Text("yourteam.atlassian.net")).focused($editingSite)
                // A personal access token names its user itself, so a Server site has no username field. While the
                // site is typed it stays, greyed, or "acme." (a Server until ".atlassian.net") would make it blink.
                // The Update card keeps the row of the account's own kind.
                if updating.map({ !$0.isServer }) ?? (!server || editingSite) {
                    TextField(
                        server ? "Username" : "Email", text: server ? .constant("") : $email,
                        prompt: server ? Text("Taken from the token") : Text(verbatim: "you@company.com")
                    )
                    .disabled(server || updating != nil)
                }
                SecureField(
                    server ? "Personal access token" : "API token", text: $token,
                    prompt: Text(server ? "Personal access token" : "API token")
                )
                // With a nil content type, macOS still offers saved passwords for this form.
                .textContentType(.oneTimeCode)
                .focused($editingToken)
            }
            .textFieldStyle(.roundedBorder)
            .autocorrectionDisabled()
            .onSubmit { if canSubmit { submit() } }

            if let error {
                Text(error).font(.callout).foregroundStyle(.red).multilineTextAlignment(.center)
            } else if !isSheet, Keychain.isUnavailable {
                // Accounts may be stored but unreadable (a denied prompt): say so rather than look signed out.
                Text("Couldn't read the Keychain (error \(Int(Keychain.lastStatus))).")
                    .font(.callout).foregroundStyle(.red).multilineTextAlignment(.center)
            }

            HStack {
                if isSheet {
                    Button("Cancel") { dismiss() }.glassButton().controlSize(.large).keyboardShortcut(.cancelAction)
                }
                Button(action: submit) {
                    if busy {
                        ProgressView().controlSize(.small).frame(maxWidth: .infinity)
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
                .disabled(openingTokenPage)
                .font(.footnote)
            } else {
                Link(
                    "Create an API token at id.atlassian.com",
                    destination: URL(string: "https://id.atlassian.com/manage-profile/security/api-tokens")!
                )
                .font(.footnote)
            }

            #if !APP_STORE
                if !isSheet {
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
                }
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
        .onAppear {
            guard let updating else { return }
            site = updating.site.absoluteString
            // A Server account's email is its username, which the greyed field does not show.
            if !updating.isServer { email = updating.email }
            // The token, not the site: a token pasted into the selected site would replace it.
            editingToken = true
        }
    }

    private var title: LocalizedStringKey {
        guard updating == nil else { return server ? "Update Personal Access Token" : "Update API Token" }
        return isSheet ? "Add Account" : "Conductor"
    }

    private func submit() {
        guard let url = Account.normalizeSite(site) else { return }
        error = nil
        busy = true
        Task {
            defer { busy = false }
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
                    guard account.email.lowercased() == updating.email.lowercased() else {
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
                try await session.add(account)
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
        isServer ? String(localized: "Update Personal Access Token…") : String(localized: "Update API Token…")
    }
}
