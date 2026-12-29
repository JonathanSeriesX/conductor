import CryptoKit
import Foundation
import Synchronization

/// Only sign-in and refresh go through the service that holds the client secret.
enum OAuth {
    static let scheme = "org.evgenii.conductor.oauth"
    static let api = URL(string: "https://api.atlassian.com")!
    private static let service = URL(string: "https://conductor-auth.netlify.app/oauth")!

    enum Failure: LocalizedError {
        case signIn, site, identity, save
        var errorDescription: String? {
            switch self {
            case .signIn: String(localized: "Couldn’t sign in with Atlassian. Try again.")
            case .site: String(localized: "Atlassian didn’t grant access to this Jira site.")
            case .identity: String(localized: "Sign in with the same Atlassian account.")
            case .save: String(localized: "Couldn’t save the sign-in to the Keychain.")
            }
        }
    }

    struct Attempt {
        private let verifier = encode(SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) })

        private static func encode(_ data: Data) -> String {
            data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        }

        var start: URL {
            let challenge = Self.encode(Data(SHA256.hash(data: Data(verifier.utf8))))
            return service.appending(path: "start").appending(queryItems: [.init(name: "challenge", value: challenge)])
        }

        func exchange(_ url: URL) async throws -> Tokens {
            guard let c = URLComponents(url: url, resolvingAgainstBaseURL: false),
                c.scheme == scheme, c.host == "callback", c.path.isEmpty, c.port == nil,
                c.user == nil, c.password == nil, c.fragment == nil, let items = c.queryItems, items.count == 1
            else { throw Failure.signIn }
            if items[0].name == "error", items[0].value == "access_denied" { throw CancellationError() }
            guard items[0].name == "ticket", let ticket = items[0].value, !ticket.isEmpty else { throw Failure.signIn }
            return try await tokens("exchange", ["ticket": ticket, "verifier": verifier])
        }
    }

    struct Tokens: Codable {
        let access: String
        let refresh: String
        let expires: Date
    }

    static func tokens(_ path: String, _ body: [String: String]) async throws -> Tokens {
        struct Reply: Decodable {
            let accessToken: String
            let refreshToken: String
            let expiresIn: TimeInterval
        }
        var request = URLRequest(url: service.appending(path: path))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(body)
        let start = Date()
        let reply: Reply = try await fetch(request)
        guard !reply.accessToken.isEmpty, !reply.refreshToken.isEmpty, reply.expiresIn > 0 else {
            throw Failure.signIn
        }
        return Tokens(
            access: reply.accessToken, refresh: reply.refreshToken,
            expires: start.addingTimeInterval(reply.expiresIn))
    }

    struct Site: Decodable, Identifiable {
        let id: UUID
        let url: URL
        let scopes: [String]
    }

    static func sites(_ tokens: Tokens, for account: Account?) async throws -> [Site] {
        var request = URLRequest(url: api.appending(path: "oauth/token/accessible-resources"))
        request.setValue("Bearer " + tokens.access, forHTTPHeaderField: "Authorization")
        let resources: [Site] = try await fetch(request)
        let sites = resources.filter { site in
            guard site.scopes.contains("read:jira-work"), site.url.scheme == "https",
                site.url.user == nil, site.url.password == nil, site.url.port == nil,
                !Account(site: site.url, email: "", token: "").isServer
            else { return false }
            if let grant = account?.oauth { return site.id == grant.cloudID }
            return account == nil || site.url.host() == account?.site.host()
        }
        guard !sites.isEmpty else { throw Failure.site }
        return sites
    }

    private struct ErrorBody: Decodable { let error: String }

    private static func fetch<T: Decodable>(_ request: URLRequest) async throws -> T {
        var request = request
        request.httpShouldHandleCookies = false
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = 30
        let (data, response) = try await URLSession.shared.data(for: request, delegate: StopAtRedirect())
        let status = (response as? HTTPURLResponse)?.statusCode
        if status == 400, (try? JSONDecoder().decode(ErrorBody.self, from: data))?.error == "invalid_grant" {
            throw JiraError(status: 401, data: Data(), oauth: true)
        }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        guard status == 200, let value = try? decoder.decode(T.self, from: data) else { throw Failure.signIn }
        return value
    }
}

/// Every copy of a client shares one rotating token pair. Rotation never changes the sign-in identity.
final class OAuthGrant: Codable, Sendable {
    let cloudID: UUID
    private let pair: Mutex<OAuth.Tokens>
    @MainActor private var refreshing: Task<String, Error>?
    @MainActor private var rejected = false
    @MainActor private var unsaved = false
    @MainActor var save: (() -> Bool)?
    @MainActor var onRejection: ((JiraError) -> Void)?

    init(cloudID: UUID, tokens: OAuth.Tokens) {
        self.cloudID = cloudID
        pair = Mutex(tokens)
    }

    private enum CodingKeys: CodingKey { case cloudID, tokens }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        cloudID = try c.decode(UUID.self, forKey: .cloudID)
        pair = Mutex(try c.decode(OAuth.Tokens.self, forKey: .tokens))
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(cloudID, forKey: .cloudID)
        try c.encode(pair.withLock { $0 }, forKey: .tokens)
    }

    @MainActor func access(replacing stale: String? = nil) async throws -> String {
        if rejected { throw JiraError(status: 401, data: Data(), oauth: true) }
        if let refreshing { return try await refreshing.value }
        let current = pair.withLock { $0 }
        if current.access != stale, current.expires.timeIntervalSinceNow > 60 {
            // The Keychain may have been locked when the previous pair rotated.
            if unsaved { try persist() }
            return current.access
        }
        let task = Task {
            defer { refreshing = nil }
            do {
                let fresh = try await OAuth.tokens("refresh", ["refresh_token": current.refresh])
                pair.withLock { $0 = fresh }
                try persist()
                return fresh.access
            } catch let error as JiraError where error.isRejectedSignIn {
                rejected = true
                onRejection?(error)
                throw error
            }
        }
        refreshing = task
        return try await task.value
    }

    @MainActor private func persist() throws {
        unsaved = save?() == false
        if unsaved { throw OAuth.Failure.save }
    }
}
