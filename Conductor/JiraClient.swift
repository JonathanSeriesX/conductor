import CryptoKit
import Foundation
import Security
import Synchronization

struct Account: Codable, Sendable, Equatable, Identifiable {
    var id: UUID
    var site: URL  // https://team.atlassian.net
    var email: String
    var token: String
    var oauth: OAuthGrant?
    var cloudUserID: String?

    /// Copies held by outstanding requests share this sign-in's lifetime. Signing back in reuses the id.
    final class CacheAccess: Sendable {
        let removed = Mutex(false)
        var isRemoved: Bool { removed.withLock { $0 } }
        let images = ImageCache()
        let cloudID = Mutex<(host: String, id: UUID)?>(nil)
        let mentions = Mutex((loaded: false, names: [String: String]()))
        /// Each attachment's Media Services id, which never changes, and the questions under way (see `mediaIDs(of:)`).
        let mediaIDs = Mutex(
            (loaded: false, ids: [String: String](), asking: [String: Task<String?, Never>]()))
    }
    var cacheAccess = CacheAccess()
    var images: ImageCache { cacheAccess.images }
    /// The Media Services ids known so far, by attachment id.
    var mediaIDs: [String: String] { cacheAccess.mediaIDs.withLock { $0.ids } }
    private enum CodingKeys: String, CodingKey { case id, site, email, token, oauth, cloudUserID }
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.id == rhs.id && lhs.site == rhs.site && lhs.email == rhs.email && lhs.token == rhs.token
            && lhs.oauth === rhs.oauth
    }

    /// The id is derived from host + email so a re-added account (or a dev launch) matches windows restored from a previous run.
    init(site: URL, email: String, token: String) {
        self.site = site
        self.email = email
        self.token = token
        let digest = SHA256.hash(data: Data("\(site.host() ?? "")|\(email.lowercased())".utf8))
        var bytes = Array(digest.prefix(16))
        bytes[6] = (bytes[6] & 0x0F) | 0x50
        bytes[8] = (bytes[8] & 0x3F) | 0x80  // UUID v5 shape
        id = NSUUID(uuidBytes: bytes) as UUID
    }

    var label: String { "\(site.host() ?? "") (\(email))" }

    /// The same user on the same site: what the id says, but for an account that kept its id through a new site.
    func isTwin(of other: Account) -> Bool {
        site.host() == other.site.host() && email.lowercased() == other.email.lowercased()
    }

    /// Jira Server / Data Center: any host Atlassian does not run. It speaks REST v2 (wiki-markup text where Cloud
    /// has ADF, usernames where Cloud has account ids) and signs in with a personal access token as a bearer.
    var isServer: Bool {
        let host = site.host() ?? ""
        return !["atlassian.net", "jira.com", "jira-dev.com"].contains { host == $0 || host.hasSuffix("." + $0) }
    }

    /// Accepts "team", "team.atlassian.net", or a full URL; a Server URL keeps its context path ("/jira").
    static func normalizeSite(_ raw: String) -> URL? {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.isEmpty { return nil }
        if !s.contains("://") { s = "https://" + s }
        guard var comps = URLComponents(string: s), var host = comps.host, !host.isEmpty else { return nil }
        // "team" is a Cloud site; "localhost:8080" and "[::1]" are a Server of one's own.
        if !host.contains("."), !host.contains(":"), host != "localhost", comps.port == nil { host += ".atlassian.net" }
        comps.host = host
        // A pasted issue or board link: the site is what comes before Jira's own paths.
        var path = comps.path
        for marker in ["/browse/", "/secure/", "/projects/", "/issues/", "/jira/software/", "/plugins/", "/rest/"] {
            if let r = path.range(of: marker) { path = String(path[..<r.lowerBound]) }
        }
        comps.path = path.hasSuffix("/") ? String(path.dropLast()) : path
        comps.query = nil
        comps.fragment = nil
        return comps.url
    }

    /// The site over plain http, for a Server typed without a scheme whose https try met no TLS there
    /// (`localhost:8080`): nil for anything else, so Cloud, a typed https:// and a bad certificate stay on https.
    static func plainHTTPSite(_ raw: String, after error: any Error) -> URL? {
        guard !raw.contains("://"), (error as? URLError)?.code == .secureConnectionFailed,
            let url = normalizeSite(raw), Account(site: url, email: "", token: "").isServer,
            var comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
        else { return nil }
        comps.scheme = "http"
        return comps.url
    }

    /// A Server's own page for a new personal access token.
    static func tokenPage(on site: URL) -> URL {
        site.appending(path: "secure/ViewProfile.jspa").appending(queryItems: [
            URLQueryItem(name: "selectedTab", value: "com.atlassian.pats.pats-plugin:jira-user-personal-access-tokens")
        ])
    }

    /// The token page for the site as typed, worked out when its link is clicked, never while typing: a Server typed
    /// without a scheme gets one HTTPS probe, and the page over http only where `plainHTTPSite` would sign in
    /// over it (no TLS there). A typed scheme, a path, Cloud and a bad certificate stay as they are.
    static func tokenPage(
        for raw: String, probe: @Sendable (URL) async throws -> Void = Account.probeHTTPS
    ) async -> URL? {
        guard let site = normalizeSite(raw), ["http", "https"].contains(site.scheme?.lowercased()),
            site.user == nil, site.password == nil
        else { return nil }
        guard !raw.contains("://"), Account(site: site, email: "", token: "").isServer else {
            return tokenPage(on: site)
        }
        do { try await probe(site) } catch {
            if let http = plainHTTPSite(raw, after: error) { return tokenPage(on: http) }
        }
        return tokenPage(on: site)
    }

    /// A HEAD to the site over https that carries nothing of the user's: no token, no cookies or stored credentials,
    /// no cache, and no redirect followed. Only whether TLS answered counts; the system's certificate checks stand.
    static func probeHTTPS(_ site: URL) async throws {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForRequest = 5
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }
        var req = URLRequest(url: site)
        req.httpMethod = "HEAD"
        _ = try await session.data(for: req, delegate: StopAtRedirect())
    }
}

struct JiraError: LocalizedError, Sendable {
    let status: Int
    /// The app's quota on the site is used up (see `Quota`), not a passing 429.
    let quota: Bool
    let messages: [String]
    static var quotaReason: String { String(localized: "Conductor has used up its Jira Cloud request quota.") }
    var errorDescription: String? {
        messages.isEmpty ? String(localized: "Jira returned HTTP \(status)") : messages.joined(separator: "\n")
    }
    private struct Body: Decodable {
        let errorMessages: [String]?
        let errors: [String: String]?
    }
    /// `server`: a 401 there means the personal access token, as there is no email to get wrong.
    init(status: Int, data: Data, server: Bool = false, oauth: Bool = false, quota: Bool = false) {
        self.status = status
        self.quota = quota
        let b = try? JSONDecoder().decode(Body.self, from: data)
        var m = b?.errorMessages ?? []
        // Jira names the field in the message itself ("Summary can't exceed…"), and one bad parent comes back
        // under two keys with one text; the key prefix would only make it read like a log line.
        for v in (b?.errors ?? [:]).values.sorted() where !m.contains(v) { m.append(v) }
        if quota {
            m = [Self.quotaReason]
        } else if oauth, status == 401 {
            m = [String(localized: "Sign in with Atlassian again.")]
        } else if m.isEmpty, status == 401 {
            m = [
                server
                    ? String(localized: "Invalid personal access token.")
                    : String(localized: "Invalid email or API token.")
            ]
        }
        messages = m
    }
}

struct JiraClient: Sendable {
    /// `var`: a new token for the same account goes in place (`Session.add`).
    var account: Account
    var sprintField: String?
    /// Every numeric field named like story points; which one a project uses shows up in its editmeta.
    var pointsFields: [String] = []
    /// Server only: epics are an issue type and a custom field there, where Cloud has `parent` and levels.
    var epics: EpicFields?

    private var server: Bool { account.isServer }
    private var api: URL { account.site.appending(path: server ? "rest/api/2" : "rest/api/3") }
    private var agile: URL { account.site.appending(path: "rest/agile/1.0") }
    /// Where a board's cards are read. Cloud's Agile API stops serving them on 30 January 2027 (CHANGE-3193, CON-348);
    /// Server has only that one.
    private var boardCards: URL { server ? agile : account.site.appending(path: "rest/software/1.0") }
    private var authHeader: String {
        server
            ? "Bearer " + account.token
            : "Basic " + Data("\(account.email):\(account.token)".utf8).base64EncodedString()
    }
    /// Jira's answers name people, and the shared session's HTTP cache kept them on disk past sign-out (CON-427).
    /// Nothing is stored there now, and what an earlier version left is deleted; `DiskCache` holds the only copies.
    /// Call before the first request: the shared session takes the cache it finds then.
    static func dropHTTPCache(in dir: URL = .cachesDirectory.appending(path: Bundle.main.bundleIdentifier ?? "")) {
        for name in ["Cache.db", "Cache.db-shm", "Cache.db-wal", "fsCachedData"] {
            try? FileManager.default.removeItem(at: dir.appending(path: name))
        }
        URLCache.shared = URLCache(memoryCapacity: 0, diskCapacity: 0)
    }

    /// Jira returns both site URLs and gateway URLs for media. Public CDN URLs get no credentials.
    private func perform(_ original: URLRequest, session: URLSession = .shared, delegate: StopAtRedirect? = nil)
        async throws -> (Data, URLResponse)
    {
        // A write may have waited in the queue, for a token refresh or for the rate limiter during sign-out.
        func send(_ request: URLRequest) async throws -> (Data, URLResponse) {
            guard !account.cacheAccess.isRemoved else { throw CancellationError() }
            let result = try await session.data(for: request, delegate: delegate)
            guard !account.cacheAccess.isRemoved else { throw CancellationError() }
            return result
        }
        var request = original
        let url = original.url!
        guard let grant = account.oauth else {
            if url.host == account.site.host { request.setValue(authHeader, forHTTPHeaderField: "Authorization") }
            return try await send(request)
        }
        let prefix = "/ex/jira/" + grant.cloudID.uuidString.lowercased()
        if var parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
            parts.scheme == "https", parts.port == nil, parts.user == nil, parts.password == nil
        {
            if parts.host == account.site.host(), parts.percentEncodedPath.hasPrefix("/rest/") {
                parts.host = OAuth.api.host()
                parts.percentEncodedPath = prefix + parts.percentEncodedPath
                request.url = parts.url
            }
        }
        guard let target = request.url, target.scheme == "https", target.host() == OAuth.api.host(),
            target.port == nil, target.user == nil, target.password == nil,
            target.standardized.path.hasPrefix(prefix + "/rest/")
                || (request.httpMethod == "POST" && target == OAuth.api.appending(path: "graphql"))
        else { return try await send(original) }

        guard !account.cacheAccess.isRemoved else { throw CancellationError() }
        let access = try await grant.access()
        try Task.checkCancellation()
        request.setValue("Bearer " + access, forHTTPHeaderField: "Authorization")
        let first = try await send(request)
        guard (first.1 as? HTTPURLResponse)?.statusCode == 401 else { return first }
        // Only a definitive rejection can replay a write. Other requests may have rotated this pair already.
        let fresh = try await grant.access(replacing: access)
        try Task.checkCancellation()
        request.setValue("Bearer " + fresh, forHTTPHeaderField: "Authorization")
        let retry = try await send(request)
        if (retry.1 as? HTTPURLResponse)?.statusCode == 401 {
            throw JiraError(status: 401, data: retry.0, oauth: true)
        }
        return retry
    }

    /// Server names people by username in queries and payloads where Cloud takes an account id.
    private var userKey: String { server ? "username" : "accountId" }
    /// Server has no ADF: a description, comment or work-log note goes as wiki markup, its own where it came with some.
    private func text(_ fields: [String: JSONValue]) -> [String: JSONValue] {
        guard let d = fields["description"], d.object != nil, let data = try? JSONEncoder().encode(d),
            let doc = try? JSONDecoder().decode(ADFNode.self, from: data)
        else { return fields }
        var f = fields
        f["description"] = text(doc)
        return f
    }
    private func text(_ body: ADFNode) -> JSONValue {
        if server { return .string(body.attr("wiki") ?? body.wiki) }
        var body = body.asSent
        body.attrs?["wiki"] = nil  // a Server document put back or cloned here
        if body.attrs?.isEmpty == true { body.attrs = nil }
        return (try? JSONValue(body)) ?? .null
    }

    /// The fields that make `key` the parent (nil: none). A Server issue names its epic in a custom field; only a
    /// subtask has a `parent` there.
    func parentFields(_ key: String?, subtask: Bool) -> [String: JSONValue] {
        if server, !subtask, let link = epics?.link { return [link: key.map(JSONValue.string) ?? .null] }
        return ["parent": key.map { .object(["key": .string($0)]) } ?? .null]
    }

    /// Issues whose parent is one of `keys`; on Server, also those whose epic is.
    func childrenJQL(_ keys: [String]) -> String {
        let list = keys.map { "\"\($0)\"" }.joined(separator: ",")
        guard server, let link = epics?.link.split(separator: "_").last else { return "parent in (\(list))" }
        return "(parent in (\(list)) OR cf[\(link)] in (\(list)))"
    }

    /// Issues at `level` of the hierarchy (0 standard, 1 epic), where a parent is looked for. Server has no levels:
    /// its epics are an issue type, and every other type but the subtasks is standard.
    func levelJQL(_ level: Int) -> String {
        guard server, let epic = epics?.type else { return "hierarchyLevel = \(level)" }
        return level == 0 ? "issuetype in standardIssueTypes() AND issuetype != \(epic)" : "issuetype = \(epic)"
    }

    /// What a list row carries: everything the issue page's right column shows, so a page opened from a row is
    /// complete there at once; only the description, comments, attachments and links wait for the full record.
    var listFields: String {
        var f =
            "summary,status,assignee,reporter,priority,issuetype,created,updated,lastViewed,project,watches,parent,subtasks,labels,duedate,components,fixVersions,timetracking"
        if let sprintField { f += "," + sprintField }
        if let link = epics?.link { f += "," + link }
        for p in pointsFields { f += "," + p }
        return f
    }
    var detailFields: String {
        var f =
            "summary,description,status,assignee,reporter,priority,issuetype,labels,created,updated,lastViewed,comment,attachment,project,parent,subtasks,issuelinks,worklog,timetracking,watches,duedate,components,fixVersions"
        if !server { f += ",softArchived" }
        if let sprintField { f += "," + sprintField }
        if let link = epics?.link { f += "," + link }
        for p in pointsFields { f += "," + p }
        return f
    }

    // MARK: Requests

    /// A proxy can return 503 after Jira has already posted a comment or created an issue: only reads go out again,
    /// the count endpoint, which takes its JQL in a POST body, among them. A write waits out Jira's rate limiter
    /// alone, a 429 with the time to wait, which turned it away undone: without that a bulk Change Status that ran
    /// into the limit failed on the rest of its rows.
    static func canRetry(_ status: Int, _ method: String, path: String, told: Bool) -> Bool {
        let reads = method == "GET" || (method == "POST" && path == "search/approximate-count")
        return reads ? status == 429 || status == 503 : status == 429 && told
    }

    private func request(
        _ path: String, query: [String: String] = [:], method: String = "GET", body: (any Encodable)? = nil,
        upload: (type: String, body: Data)? = nil, base: URL? = nil, reconcile: [String] = []
    ) async throws -> Data {
        try Task.checkCancellation()  // a write whose turn comes as the app quits without it
        var comps = URLComponents(url: (base ?? api).appending(path: path), resolvingAgainstBaseURL: false)!
        if !query.isEmpty {
            comps.queryItems =
                query.map { URLQueryItem(name: $0.key, value: $0.value) }
                + reconcile.map { URLQueryItem(name: "reconcileIssues", value: $0) }
            // URLComponents leaves a "+" as it is, and Jira reads that as a space: the label "c++" found nothing.
            comps.percentEncodedQuery = comps.percentEncodedQuery?.replacing("+", with: "%2B")
        }
        var req = URLRequest(url: comps.url!)
        req.httpShouldHandleCookies = false
        req.httpMethod = method
        req.timeoutInterval = 30
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        if let body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONEncoder().encode(body)
        }
        if let upload {
            req.timeoutInterval = 60  // Jira may take its time to store a large file once the last byte is there
            req.setValue("no-check", forHTTPHeaderField: "X-Atlassian-Token")
            req.setValue(upload.type, forHTTPHeaderField: "Content-Type")
            req.httpBody = upload.body
        }
        let host = account.site.host() ?? ""
        var retried = false
        while true {
            let (data, resp): (Data, URLResponse)
            let sent = ContinuousClock.now
            do { (data, resp) = try await perform(req, delegate: path == "graphql" ? StopAtRedirect() : nil) } catch {
                await Connectivity.shared.report(error, host: host, sent: sent)
                throw error
            }
            let http = resp as? HTTPURLResponse
            let status = http?.statusCode ?? 0
            // Jira names the user whose token it took, a Server also an anonymous one. Cloud answers some to whoever asks.
            let user = ["X-AUSERNAME", "X-AACCOUNTID"].lazy.compactMap { http?.value(forHTTPHeaderField: $0) }.first
            // A captive portal's or a proxy's own page, in Jira's place or where it redirected to: Jira is out of reach,
            // and nothing is said of the token (CON-552). Cloud's own refusal may come as HTML too.
            let html = http?.mimeType == "text/html"
            if user == nil,
                (200..<300).contains(status) && html
                    || status == 401 && (server && html || http?.url?.host() != req.url?.host())
            {
                // The system words only the errors it makes itself: one made here would show its code.
                let words = String(localized: "Couldn’t reach \(host)")
                let error = URLError(.cannotConnectToHost, userInfo: [NSLocalizedDescriptionKey: words])
                await Connectivity.shared.report(error, host: host, sent: sent)
                throw error
            }
            await Connectivity.shared.received(host: host)
            // Server answers a token it no longer takes as an anonymous visitor: projects and lists came back empty,
            // and replaced the cached ones, where Cloud says 401.
            if server, user == "anonymous" { throw JiraError(status: 401, data: Data(), server: true) }
            if (200..<300).contains(status) {
                // GraphQL has limits of its own: its answer says nothing of Jira's quota.
                if path != "graphql" { await Quota.shared.answered(account.id, sent: sent) }
                if user != nil || account.oauth != nil { await Connectivity.shared.accepted(account, sent: sent) }
                return data
            }
            // Never retry earlier than Jira asks. Return a long cooldown to the caller instead of waiting here.
            let retryAfter = http?.value(forHTTPHeaderField: "Retry-After")
            let after = retryAfter.flatMap { Int($0) } ?? 2
            guard !retried, after <= 30, Self.canRetry(status, method, path: path, told: retryAfter != nil) else {
                let quota = !server && Quota.isExhausted(http)
                if quota { await Quota.shared.refused(account.id, until: Quota.resumes(http)) }
                throw JiraError(status: status, data: data, server: server, quota: quota)
            }
            retried = true
            try await Task.sleep(for: .seconds(max(after, 0)))
        }
    }

    private func get<T: Decodable>(
        _ path: String, query: [String: String] = [:], base: URL? = nil, reconcile: [String] = []
    ) async throws -> T {
        try decoder.decode(T.self, from: try await request(path, query: query, base: base, reconcile: reconcile))
    }

    private func send<T: Decodable>(_ path: String, method: String, body: some Encodable) async throws -> T {
        try decoder.decode(T.self, from: try await request(path, method: method, body: body))
    }

    var decoder: JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .custom { dec in
            let s = try dec.singleValueContainer().decode(String.self)
            if let date = Self.fastDate(s) ?? Self.jiraDate.date(from: s) ?? Self.isoDate.date(from: s) { return date }
            throw DecodingError.dataCorrupted(.init(codingPath: dec.codingPath, debugDescription: "Bad date \(s)"))
        }
        if let sprintField { d.userInfo[.sprintField] = sprintField }
        d.userInfo[.pointsFields] = pointsFields
        if server { d.userInfo[.serverSite] = account.site }
        if let epics {
            d.userInfo[.epicLinkField] = epics.link
            d.userInfo[.epicType] = epics.type
        }
        return d
    }

    /// "2026-10-05T09:56:55.551+0300" (or "+03:00", or "Z") read digit by digit, to the value the formatters below
    /// give; nil for anything else, which they then read as before. A page of a hundred issues carries hundreds of
    /// dates and a long thread two per comment: through `DateFormatter` they were a quarter of decoding either.
    static func fastDate(_ s: String) -> Date? {
        var s = s
        return s.withUTF8 { b -> Date? in
            let n = b.count
            guard n >= 24, b[4] == 45, b[7] == 45, b[10] == 84, b[13] == 58, b[16] == 58, b[19] == 46 else {
                return nil
            }
            func num(_ from: Int, _ count: Int) -> Int? {
                var v = 0
                for i in from..<from + count {
                    let d = Int(b[i]) - 48
                    guard d >= 0, d <= 9 else { return nil }
                    v = v * 10 + d
                }
                return v
            }
            guard let y = num(0, 4), let mo = num(5, 2), let d = num(8, 2), let h = num(11, 2), let mi = num(14, 2),
                let sec = num(17, 2), let ms = num(20, 3), y >= 1583, (1...12).contains(mo), h < 24, mi < 60, sec < 60
            else { return nil }
            let leap = y % 4 == 0 && (y % 100 != 0 || y % 400 == 0)
            guard d >= 1, d <= [31, leap ? 29 : 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31][mo - 1] else { return nil }
            var offset = 0
            if b[23] == 90 {  // Z
                guard n == 24 else { return nil }
            } else {
                guard b[23] == 43 || b[23] == 45, n == 28 || (n == 29 && b[26] == 58), let oh = num(24, 2),
                    let om = num(n - 2, 2), oh < 24, om < 60
                else { return nil }
                offset = (b[23] == 43 ? 1 : -1) * (oh * 3600 + om * 60)
            }
            // Days since 1970 from the civil date (Howard Hinnant's days_from_civil).
            let yy = mo <= 2 ? y - 1 : y
            let (era, yoe) = (yy / 400, yy % 400)
            let doy = (153 * (mo > 2 ? mo - 3 : mo + 9) + 2) / 5 + d - 1
            let days = era * 146097 + yoe * 365 + yoe / 4 - yoe / 100 + doy - 719468
            // As the formatter arrives at it: whole milliseconds since 1970, then seconds since 2001.
            let millis = (days * 86400 + h * 3600 + mi * 60 + sec - offset) * 1000 + ms
            return Date(timeIntervalSinceReferenceDate: Double(millis) / 1000 - 978_307_200)
        }
    }

    // Jira emits "2026-10-05T09:56:55.551+0300"; sprints emit ISO with Z. DateFormatter is thread-safe to read.
    private static let jiraDate: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd'T'HH:mm:ss.SSSZ"
        return f
    }()
    nonisolated(unsafe) private static let isoDate: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    /// Only the account's own cache may reuse a response, even for a public CDN URL.
    var mediaSession = sharedMediaSession
    private static let sharedMediaSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        return URLSession(configuration: config)
    }()

    /// Raw bytes for images hosted on the site (avatars, thumbnails). Adds auth only for our own host.
    func data(for url: URL) async throws -> Data {
        var req = URLRequest(url: url)
        req.httpShouldHandleCookies = false
        let (data, resp) = try await perform(req, session: mediaSession)
        let http = resp as? HTTPURLResponse
        let status = http?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            throw JiraError(status: status, data: data, server: server, quota: !server && Quota.isExhausted(http))
        }
        return data
    }

    // MARK: Endpoints

    func myself() async throws -> JiraUser { try await get("myself") }

    /// Server: the base URL the site is configured with, which its own links carry. It need not be the address
    /// signed in through (Jira at localhost:8080 that names itself by a tailnet host).
    func baseURL() async throws -> URL {
        struct Info: Decodable { let baseUrl: URL }
        let info: Info = try await get("serverInfo")
        return info.baseUrl
    }

    /// Sprint and story points are custom fields whose ids differ per site; so are a Server's epic fields.
    func customFieldIds() async throws -> (sprint: String?, points: [String], epics: EpicFields?) {
        let fields: [FieldInfo] = try await get("field")
        func custom(_ type: String) -> String? {
            fields.first { $0.schema?.custom == "com.pyxis.greenhopper.jira:\(type)" }?.id
        }
        let points = fields.filter { ["story points", "story point estimate"].contains($0.name.lowercased()) }.map(\.id)
        var epics: EpicFields?
        if server, let link = custom("gh-epic-link") {
            // Jira Software's own record of which issue type is the epic; its name may be translated.
            struct Properties: Decodable { let epicTypeId: String? }
            let p: Properties? = try? await get(
                "api/epicproperties", base: account.site.appending(path: "rest/greenhopper/1.0"))
            epics = EpicFields(link: link, name: custom("gh-epic-label"), type: p?.epicTypeId)
        }
        return (custom("gh-sprint"), points, epics)
    }

    func projects() async throws -> [Project] {
        if server { return try await get("project") }  // the whole list at once; no paging and no favourites
        var all: [Project] = []
        while true {
            let page: ProjectPage = try await get(
                "project/search",
                query: ["maxResults": "100", "startAt": "\(all.count)", "orderBy": "name", "expand": "favourite"])
            all += page.values
            if page.isLast || page.values.isEmpty { return all }
        }
    }

    /// REST returns each project's star but only GraphQL can change it. API tokens use the site's
    /// gateway and need one tenant lookup. OAuth already knows the site ID.
    private func projectCloudID() async throws -> UUID {
        if let grant = account.oauth { return grant.cloudID }
        guard let host = account.site.host() else { throw URLError(.badURL) }
        let cache = account.cacheAccess
        if let known = cache.cloudID.withLock({ $0 }), known.host == host { return known.id }
        let data = try await graphQL(
            "query SiteID($host: String!) { tenantContexts(hostNames: [$host]) { cloudId } }",
            variables: ["host": .string(host)])
        guard case .array(let sites) = data["tenantContexts"], let value = sites.first?.object?["cloudId"]?.string,
            let id = UUID(uuidString: value)
        else { throw URLError(.badServerResponse) }
        cache.cloudID.withLock { $0 = (host, id) }
        return id
    }

    func setStarred(_ starred: Bool, projectID: String) async throws {
        guard !server else { throw URLError(.unsupportedURL) }
        let site = try await projectCloudID()
        let entity = "ari:cloud:jira:\(site.uuidString.lowercased()):project/\(projectID)"
        let data = try await graphQL(
            """
            mutation ProjectStar($input: JiraSetIsFavouriteInput!) {
              jira { setEntityIsFavourite(input: $input) { success errors { message } favouriteValue { isFavourite } } }
            }
            """, variables: ["input": .object(["entityId": .string(entity), "isFavourite": .bool(starred)])])
        guard let result = data["jira"]?.object?["setEntityIsFavourite"]?.object,
            result["success"] == .bool(true), result["errors"] == .array([]),
            result["favouriteValue"]?.object?["isFavourite"] == .bool(starred)
        else { throw URLError(.badServerResponse) }
    }

    private func graphQL(_ query: String, variables: [String: JSONValue]) async throws -> [String: JSONValue] {
        let base = account.oauth == nil ? account.site.appending(path: "gateway/api") : OAuth.api
        let body: [String: JSONValue] = ["query": .string(query), "variables": .object(variables)]
        let reply = try await request("graphql", method: "POST", body: body, base: base)
        let json = try decoder.decode([String: JSONValue].self, from: reply)
        // GraphQL can return a partial result and errors together with HTTP 200.
        guard json["errors"] == nil || json["errors"] == .array([]), let data = json["data"]?.object
        else { throw URLError(.badServerResponse) }
        return data
    }

    func favouriteFilters() async throws -> [Filter] { try await get("filter/favourite") }

    /// A list's JQL as Server takes it. Server refuses to sort by status category ("Not able to sort using field
    /// 'statusCategory'"), which a list sorted by status asks for first (`ListFilters.Sort.clause`): there the list
    /// goes by status alone, in the site's own order.
    // ponytail: a Server list sorted by status follows that site order; a client-side sort would only hold for a
    // list that is all loaded.
    static func serverJQL(_ jql: String) -> String {
        jql.replacingOccurrences(of: #"statusCategory (ASC|DESC), "#, with: "", options: .regularExpression)
    }

    /// How many issues a query matches, give or take; enough for a progress bar.
    func approximateCount(jql: String) async throws -> Int {
        if server {
            let page: SearchPage = try await get("search", query: ["jql": Self.serverJQL(jql), "maxResults": "0"])
            return page.total ?? 0
        }
        struct Body: Encodable { let jql: String }
        struct Count: Decodable { let count: Int }
        let c: Count = try await send("search/approximate-count", method: "POST", body: Body(jql: jql))
        return c.count
    }

    /// The most rows one search page brings with the list's fields: Cloud stops at 100, Server at 1,000.
    var largestPage: Int { server ? 1000 : 100 }

    /// Server pages by offset; its `nextPageToken` is the next offset, so callers page the same way.
    /// `written`: ids of issues just written (`IssueWrites.recent`). Cloud's search index runs seconds behind a write:
    /// the list reloaded right after one still held the issue it had lost, or had it in its old place (CON-342). Cloud
    /// checks the issues named as they are now, 50 at most; Server's index does not lag.
    func search(
        jql: String, nextPageToken: String? = nil, fields: String? = nil, maxResults: Int = 50, written: [String] = []
    ) async throws -> SearchPage {
        try await page(
            server ? "search" : "search/jql",
            query: [
                "jql": server ? Self.serverJQL(jql) : jql, "maxResults": "\(maxResults)",
                "fields": fields ?? listFields,
            ], nextPageToken: nextPageToken, written: written)
    }

    /// Every child of `keys`, oldest first, to the last page: a search alone brings 50. Subtasks have a card of their
    /// own. `written`: as `search` takes it.
    func children(_ keys: [String], written: [String]) async throws -> [Issue] {
        var (issues, token) = ([Issue](), nil as String?)
        repeat {
            let page = try await search(
                jql: childrenJQL(keys) + " ORDER BY created ASC", nextPageToken: token, maxResults: largestPage,
                written: written)
            issues += page.issues
            token = page.isLast == true || page.issues.isEmpty ? nil : page.nextPageToken
        } while token != nil
        return issues.filter { !$0.fields.issuetype.isSubtask }
    }

    /// One page of issues, for `search` and `boardIssues`.
    private func page(
        _ path: String, query: [String: String], base: URL? = nil, nextPageToken: String?, written: [String]
    ) async throws -> SearchPage {
        var q = query
        if server {
            let start = Int(nextPageToken ?? "") ?? 0
            q["startAt"] = "\(start)"
            let page: SearchPage = try await get(path, query: q, base: base)
            let end = start + page.issues.count
            let more = end < (page.total ?? 0) && !page.issues.isEmpty
            return SearchPage(
                issues: await serverDetails(page.issues), nextPageToken: more ? "\(end)" : nil, isLast: !more,
                total: page.total)
        }
        // Every page of a search must name the same issues, whatever was written since: its token carries them.
        let carried = nextPageToken?.split(separator: "|").map(String.init)
        if let token = carried?.first { q["nextPageToken"] = token }
        let ids = carried.map { Array($0.dropFirst()) } ?? written
        let page: SearchPage = try await get(path, query: q, base: base, reconcile: ids)
        return SearchPage(
            issues: page.issues, nextPageToken: page.nextPageToken.map { ([$0] + ids).joined(separator: "|") },
            isLast: page.isLast)
    }

    /// The keys a query matches, in its order, up to `limit`, and whether it matches more: a list's rows and their
    /// order without the rows. Asked for keys alone, Cloud serves 5,000 a request, Server 1,000. `written`: as `search`
    /// takes it.
    func keys(jql: String, limit: Int, written: [String] = []) async throws -> (keys: [String], more: Bool) {
        struct Page: Decodable {
            struct Key: Decodable { let key: String }
            let issues: [Key]
            let nextPageToken: String?
            let isLast: Bool?
            let total: Int?
        }
        var (keys, token) = ([String](), nil as String?)
        while keys.count < limit {
            var q = ["jql": jql, "fields": "key", "maxResults": "\(min(server ? 1000 : 5000, limit - keys.count))"]
            if server {
                q["jql"] = Self.serverJQL(jql)
                q["startAt"] = "\(keys.count)"
                let page: Page = try await get("search", query: q)
                keys += page.issues.map(\.key)
                guard !page.issues.isEmpty, keys.count < page.total ?? 0 else { return (keys, false) }
            } else {
                if let token { q["nextPageToken"] = token }
                let page: Page = try await get("search/jql", query: q, reconcile: written)
                keys += page.issues.map(\.key)
                guard page.isLast != true, let next = page.nextPageToken, !page.issues.isEmpty else {
                    return (keys, false)
                }
                token = next
            }
        }
        return (Array(keys.prefix(limit)), true)
    }

    /// Every change on the issue's History tab, newest first.
    func changelog(_ key: String) async throws -> [ChangeGroup] {
        if server {
            struct R: Decodable {
                struct C: Decodable { let histories: [ChangeGroup] }
                let changelog: C
            }
            let r: R = try await get("issue/\(key)", query: ["fields": "summary", "expand": "changelog"])
            return r.changelog.histories.reversed()
        }
        let all = try await Self.pagedChangelog { start in
            try await get("issue/\(key)/changelog", query: ["maxResults": "100", "startAt": "\(start)"])
        }
        return all.reversed()
    }

    /// Every change, oldest first, from pages asked by their offset. With a total beyond the first page, the rest go
    /// out `width` at a time, sized as the first came back (Jira may clamp the 100 asked); they are stitched by
    /// offset, so a page that came back shorter leaves a gap asked for on its own, and a change seen twice is kept
    /// once. Without a usable total, one page after another, as before.
    static func pagedChangelog(
        width: Int = 4, fetch: @escaping @Sendable (_ startAt: Int) async throws -> ChangelogPage
    ) async throws -> [ChangeGroup] {
        let first = try await fetch(0)
        var pages: [Int: ChangelogPage] = [0: first]
        let step = first.values.count
        if first.isLast == false, step > 0, let total = first.total, total > step {
            let starts = stride(from: step, to: total, by: step)
            try await withThrowingTaskGroup(of: (Int, ChangelogPage).self) { group in
                for (n, start) in starts.enumerated() {
                    if n >= width, let r = try await group.next() { pages[r.0] = r.1 }
                    group.addTask {
                        let p = try await fetch(start)
                        return (start, p)
                    }
                }
                for try await (s, p) in group { pages[s] = p }
            }
        }
        var all: [ChangeGroup] = []
        var seen = Set<String>()
        var at = 0  // the next offset wanted
        while true {
            // A page covering `at` already here, else asked for now.
            var start = at
            let page: ChangelogPage
            if let exact = pages.removeValue(forKey: at) {
                page = exact
            } else if let hit = pages.keys.filter({ $0 < at && at - $0 < pages[$0]!.values.count }).max() {
                start = hit
                page = pages.removeValue(forKey: hit)!
            } else {
                page = try await fetch(at)
            }
            for g in page.values.dropFirst(at - start) where seen.insert(g.id).inserted { all.append(g) }
            at = start + page.values.count
            if page.isLast != false || page.values.isEmpty { return all }
        }
    }

    /// What a clone copies and nothing more: no comments, work logs, links or history. Status only because an
    /// issue can't be read without it; attachments so a Cloud description names its files as the page does.
    var cloneFields: String {
        var f = "summary,description,status,issuetype,assignee,priority,labels,parent"
        if !server { f += ",attachment" }
        if let link = epics?.link { f += "," + link }
        return f
    }

    /// The issue a New Issue window clones, with just `cloneFields`: one request instead of the full record's.
    func cloneSource(_ key: String) async throws -> Issue {
        let i: Issue = try await get("issue/\(key)", query: ["fields": cloneFields])
        return server ? await namingMentions([i])[0] : await namingFiles(i)
    }

    /// The issue endpoint returned 404. Completing comments or work logs can fail independently of looking up the issue.
    struct IssueNotFound: LocalizedError, Sendable {
        let error: JiraError
        var errorDescription: String? { error.errorDescription }
    }

    /// The full record, with every comment and every work log.
    func issue(_ key: String) async throws -> Issue {
        // Cloud takes its comments from the comment endpoint whenever there are any (see `completingComments`), so
        // the first page goes out beside the issue instead of after it: one round trip less on every open, refresh
        // and write. A page that fails is asked for again there, with its error.
        async let first: CommentPage? =
            server ? nil : try? await get("issue/\(key)/comment", query: ["startAt": "0", "maxResults": "100"])
        let i: Issue
        do {
            i = try await get("issue/\(key)", query: ["fields": detailFields])
        } catch let error as JiraError where error.status == 404 {
            throw IssueNotFound(error: error)
        }
        return try await completing(await withEpics([i])[0], firstComments: await first)
    }

    /// The fields of an issue that a change made outside the app moves: `updated` follows every edit, comment and
    /// watcher, and the refs carry a subtask's or a linked issue's summary and status, which do not move it. An epic's
    /// children move none of these.
    struct Stamp: Decodable, Equatable, Sendable {
        struct Fields: Decodable, Equatable, Sendable {
            let updated: Date?
            let watches: Watches?
            let subtasks: [IssueRef]?
            let issuelinks: [IssueLink]?
        }
        let fields: Fields

        /// The stamp of a full record, to tell a later answer of `stamp` from.
        init(_ issue: Issue) {
            let f = issue.fields
            fields = Fields(updated: f.updated, watches: f.watches, subtasks: f.subtasks, issuelinks: f.issuelinks)
        }
    }

    /// `key`'s stamp as Jira has it now: some 400 bytes, where the full record is six requests and some 200 KB.
    func stamp(_ key: String) async throws -> Stamp {
        try await get("issue/\(key)", query: ["fields": "updated,watches,subtasks,issuelinks"])
    }

    /// The issue's filled custom fields the page does not already show. A request of its own: on a site with 138
    /// custom fields these more than double the size of the page's own answer.
    func moreFields(_ key: String) async throws -> [MoreField] {
        let shown = detailFields.split(separator: ",").map { "-" + $0 }
        let page: MoreFieldsPage = try await get(
            "issue/\(key)", query: ["fields": (["*all"] + shown).joined(separator: ","), "expand": "names,schema"])
        guard server else { return page.fields }
        let wanted = page.fields.reduce(into: Set<String>()) {
            if case .rich(let doc) = $1.value { $0.formUnion(doc.mentionIDs) }
        }
        let names = await mentionNames(wanted)
        return page.fields.map {
            guard case .rich(let doc) = $0.value else { return $0 }
            return MoreField(id: $0.id, name: $0.name, value: .rich(doc.namingMentions(names)))
        }
    }

    /// What Server leaves out that Cloud sends: each epic's summary, each mentioned person's name.
    private func serverDetails(_ issues: [Issue]) async -> [Issue] {
        guard server else { return issues }
        return await namingMentions(await withEpics(issues))
    }

    /// Server writes a mention as [~username]; the page shows the person's name, as Cloud's mention carries it.
    /// Names come from the site's people (`knowing`), the people the issues already show and what earlier runs asked,
    /// then once per unknown username from Jira, four at a time.
    private func namingMentions(_ issues: [Issue]) async -> [Issue] {
        var known: [String: String] = [:]
        var wanted = Set<String>()
        for i in issues {
            let f = i.fields
            for u in [f.assignee, f.reporter].compactMap({ $0 }) + (f.comment?.comments.compactMap(\.author) ?? [])
                + (f.worklog?.worklogs.compactMap(\.author) ?? [])
            {
                known[u.accountId] = u.displayName
            }
            for doc in [f.description].compactMap({ $0 }) + (f.comment?.comments.map(\.body) ?? [])
                + (f.worklog?.worklogs.compactMap(\.comment) ?? [])
            {
                wanted.formUnion(doc.mentionIDs)
            }
        }
        guard !wanted.isEmpty else { return issues }
        let names = await mentionNames(wanted, known: known)
        return issues.map { i in
            var i = i
            i.fields.description = i.fields.description?.namingMentions(names)
            if let page = i.fields.comment {
                i.fields.comment = CommentPage(
                    comments: page.comments.map {
                        var c = $0
                        c.body = c.body.namingMentions(names)
                        return c
                    }, total: page.total)
            }
            if let page = i.fields.worklog {
                i.fields.worklog = WorklogPage(
                    worklogs: page.worklogs.map {
                        Worklog(
                            id: $0.id, author: $0.author, comment: $0.comment?.namingMentions(names),
                            started: $0.started,
                            timeSpent: $0.timeSpent, timeSpentSeconds: $0.timeSpentSeconds)
                    }, total: page.total)
            }
            return i
        }
    }

    /// The display names of the usernames `wanted`, and of whoever else is known.
    private func mentionNames(_ wanted: Set<String>, known: [String: String] = [:]) async -> [String: String] {
        guard !wanted.isEmpty else { return known }
        var names = account.cacheAccess.mentions.withLock { cache in
            if !cache.loaded {
                let disk: [String: String] = DiskCache.load(account: account, name: "mention-names") ?? [:]
                cache.names.merge(disk) { run, _ in run }
                cache.loaded = true
            }
            return cache.names
        }
        names.merge(known) { _, new in new }
        let unknown = wanted.subtracting(names.keys)
        var fetched: [String: String] = [:]
        if !unknown.isEmpty {
            await withTaskGroup(of: (String, String)?.self) { group in
                for (n, id) in unknown.enumerated() {
                    // Four at a time: a list mentioning hundreds of people sent as many requests at once.
                    if n >= 4, let r = await group.next() ?? nil { fetched[r.0] = r.1 }
                    group.addTask {
                        // Kept under the username asked, which the mark carries (Jira's own may differ in case).
                        // A username Jira refuses (a deleted or renamed user) keeps itself as its name, so it is
                        // asked once a run, not on every page; offline, the next page asks again.
                        do {
                            let u: JiraUser = try await get("user", query: ["username": id])
                            return (id, u.displayName)
                        } catch { return error.isOffline || error.isCancelled ? nil : (id, id) }
                    }
                }
                for await r in group { if let r { fetched[r.0] = r.1 } }
            }
            names.merge(fetched) { _, new in new }
        }
        // Merged, not replaced: pages named at once (a prefetch completes eight) would drop each other's names.
        let all = account.cacheAccess.mentions.withLock { [names] in
            guard !account.cacheAccess.isRemoved else { return $0.names }
            $0.names.merge(names) { _, new in new }
            return $0.names
        }
        // Kept for the next launch once Jira named someone; one it refused is asked again then.
        if fetched.contains(where: { $0.key != $0.value }) {
            DiskCache.saveAsync(all.filter { $0.key != $0.value }, account: account, name: "mention-names")
        }
        return names
    }

    /// Server: the site's people name the mentions of them, without a request each.
    func knowing(_ people: [JiraUser]) {
        guard server else { return }
        let names = Dictionary(people.map { ($0.accountId, $0.displayName) }) { first, _ in first }
        account.cacheAccess.mentions.withLock {
            if !account.cacheAccess.isRemoved { $0.names.merge(names) { _, new in new } }
        }
    }

    /// Server: each issue's epic, read from its epic-link field as a bare key, gets its summary, status and type,
    /// all in one search.
    private func withEpics(_ issues: [Issue]) async -> [Issue] {
        let keys = Set(issues.compactMap { $0.fields.parent.flatMap { $0.fields.summary.isEmpty ? $0.key : nil } })
        guard server, !keys.isEmpty else { return issues }
        let jql = "key in (" + keys.sorted().map { "\"\($0)\"" }.joined(separator: ",") + ")"
        guard
            let page: SearchPage = try? await get(
                "search", query: ["jql": jql, "fields": "summary,status,issuetype", "maxResults": "\(keys.count)"])
        else { return issues }
        var refs: [String: IssueRef] = [:]
        for e in page.issues {
            refs[e.key] = IssueRef(
                id: e.id, key: e.key,
                fields: .init(summary: e.fields.summary, status: e.fields.status, issuetype: e.fields.issuetype))
        }
        return issues.map { i in
            var i = i
            if let key = i.fields.parent?.key, let ref = refs[key] { i.fields.parent = ref }
            return i
        }
    }

    /// `issue` with all its comments and work logs, each fetched only when the copy lacks some, both at once.
    func completing(_ issue: Issue, firstComments: CommentPage? = nil) async throws -> Issue {
        async let comments = completingComments(issue, first: firstComments)
        async let worklogs = allWorklogs(issue)
        var copy = try await comments
        if let w = try await worklogs { copy.fields.worklog = w }
        return server ? await namingMentions([copy])[0] : await namingFiles(copy)
    }

    /// Cloud names a file in a document by its Media Services id alone (a picture's node has its name too, as `alt`),
    /// and that id shows only where the attachment's content URL redirects. Each such file gets its attachment's name,
    /// so the page finds it among the issue's attachments as it finds a picture; the attachment gets the id, which
    /// tells two files of one name apart.
    private func namingFiles(_ issue: Issue) async -> Issue {
        let f = issue.fields
        let docs = [f.description].compactMap { $0 } + (f.comment?.comments.map(\.body) ?? [])
        guard var atts = f.attachment, !atts.isEmpty, docs.contains(where: \.hasUnnamedFiles) else {
            return issue
        }
        let ids = await mediaIDs(of: atts)
        var names: [String: String] = [:]
        for (n, a) in atts.enumerated() {
            guard let id = ids[a.id] else { continue }
            atts[n].mediaID = id
            names[id] = a.filename
        }
        var i = issue
        i.fields.attachment = atts
        i.fields.description = f.description?.namingFiles(names)
        i.fields.comment = f.comment.map { page in
            CommentPage(
                comments: page.comments.map {
                    var c = $0
                    c.body = c.body.namingFiles(names)
                    return c
                }, total: page.total)
        }
        return i
    }

    /// The Media Services ids of `files`, by attachment id; one Jira does not give now is left out. Kept on disk: only
    /// a file never asked about costs a request.
    func mediaIDs(of files: [Attachment]) async -> [String: String] {
        let cache = account.cacheAccess
        let known = cache.mediaIDs.withLock { c in
            if !c.loaded {
                let disk: [String: String] = DiskCache.load(account: account, name: "media-ids") ?? [:]
                c.ids.merge(disk) { run, _ in run }
                c.loaded = true
            }
            return c.ids
        }
        var ids: [String: String] = [:]
        await withTaskGroup(of: (String, String)?.self) { group in
            for (n, a) in files.enumerated() {
                // Four at a time, as in `mentionNames`: a prefetch names the files of eight issues at once.
                if n >= 4, let p = await group.next() ?? nil { ids[p.0] = p.1 }
                group.addTask { await mediaID(of: a).map { (a.id, $0) } }
            }
            for await p in group { if let p { ids[p.0] = p.1 } }
        }
        if ids.keys.contains(where: { known[$0] == nil }) {
            // Queued under the lock, so an older copy never lands after a newer one.
            cache.mediaIDs.withLock { DiskCache.saveAsync($0.ids, account: account, name: "media-ids") }
        }
        return ids
    }

    /// One file's id, asked for once: the description and a comment that want it together wait for the same answer.
    private func mediaID(of a: Attachment) async -> String? {
        let cache = account.cacheAccess
        let answer = cache.mediaIDs.withLock { c -> Task<String?, Never> in
            if let id = c.ids[a.id] { return Task { id } }
            if let asking = c.asking[a.id] { return asking }
            let task = Task {
                let id = await askMediaID(of: a)
                cache.mediaIDs.withLock {
                    $0.asking[a.id] = nil
                    if let id { $0.ids[a.id] = id }
                }
                return id
            }
            c.asking[a.id] = task
            return task
        }
        return await answer.value
    }

    /// Read off the redirect of the file's content URL: …/file/<id>/binary.
    private func askMediaID(of a: Attachment) async -> String? {
        var req = URLRequest(url: a.content)
        req.httpShouldHandleCookies = false
        req.httpMethod = "HEAD"
        guard let got = try? await perform(req, delegate: StopAtRedirect()),
            let to = (got.1 as? HTTPURLResponse)?.value(forHTTPHeaderField: "Location"),
            let m = to.firstMatch(of: /\/file\/([0-9a-fA-F-]+)\//)
        else { return nil }
        return String(m.1)
    }

    /// Every work log, in Jira's order. A search result and an issue of its own both carry the oldest 20; the
    /// work-log endpoint gives up to 5,000 a page. Nil when the copy has them all already.
    private func allWorklogs(_ issue: Issue) async throws -> WorklogPage? {
        guard let page = issue.fields.worklog, page.worklogs.count < page.total else { return nil }
        var all: [Worklog] = []
        while true {
            let p: WorklogPage = try await get(
                "issue/\(issue.key)/worklog", query: ["startAt": "\(all.count)", "maxResults": "5000"])
            all += p.worklogs
            if p.worklogs.isEmpty || all.count >= p.total { return WorklogPage(worklogs: all, total: all.count) }
        }
    }

    /// `issue` with all its comments, oldest first. Jira embeds the first 20 in a search result and the newest 100
    /// in an issue; the comment endpoint pages 100 at a time, so every page is asked for at once. On Cloud always:
    /// only the endpoint's copy of a reply names its parent.
    /// `first` is the endpoint's first page when the caller already has it.
    private func completingComments(_ issue: Issue, first: CommentPage? = nil) async throws -> Issue {
        guard let page = issue.fields.comment, page.comments.count < page.total || (!server && page.total > 0) else {
            return issue
        }
        let key = issue.key
        let all = try await withThrowingTaskGroup(of: [Comment].self) { group in
            if let first { group.addTask { first.comments } }
            for start in stride(from: first == nil ? 0 : 100, to: max(page.total, first?.total ?? 0), by: 100) {
                group.addTask {
                    let p: CommentPage = try await get(
                        "issue/\(key)/comment", query: ["startAt": "\(start)", "maxResults": "100"])
                    return p.comments
                }
            }
            var out: [String: Comment] = [:]  // by id: a comment added meanwhile shifts the pages by one
            for try await p in group { for c in p { out[c.id] = c } }
            return out.values.sorted { ($0.created, Int($0.id) ?? 0) < ($1.created, Int($1.id) ?? 0) }
        }
        var copy = issue
        copy.fields.comment = CommentPage(comments: all, total: all.count)
        return copy
    }

    /// What an earlier attempt of a send left in Jira; `firstSent` is when the first one began. Inspect Jira's thread
    /// directly, never the optimistic rows or the first 20 in a search result.
    func matchingComment(_ key: String, author: String, root: String?, body: ADFNode, firstSent: Date) async throws
        -> Comment?
    {
        // The same words from before it are another comment. Jira's clock may be a minute behind, as for a new issue.
        let since = firstSent.addingTimeInterval(-60)
        var start = 0
        repeat {
            let page: CommentPage = try await get(
                "issue/\(key)/comment",
                query: [
                    "orderBy": "-created", "maxResults": start == 0 ? "5" : "100", "startAt": "\(start)",
                ])
            if let match = page.comments.first(where: {
                $0.created >= since && $0.matches(author: author, root: root, body: body, server: server)
            }) {
                return match
            }
            start += page.comments.count
            if start >= page.total { return nil }
            guard let last = page.comments.last else { throw URLError(.badServerResponse) }
            if last.created < since { return nil }
        } while true
    }

    /// The newest comments, newest first. A search result carries the oldest 20, so a new one on a longer thread
    /// shows up only here.
    func recentComments(_ key: String, since: Date) async throws -> [Comment] {
        var recent: [Comment] = []
        var start = 0
        while true {
            let page: CommentPage = try await get(
                "issue/\(key)/comment", query: ["orderBy": "-created", "maxResults": "100", "startAt": "\(start)"])
            let matching = page.comments.prefix { $0.created >= since }
            recent += matching
            start += page.comments.count
            if matching.count < page.comments.count || page.comments.isEmpty || start >= page.total { return recent }
        }
    }

    func transitions(_ key: String) async throws -> [Transition] {
        let list: TransitionList = try await get("issue/\(key)/transitions")
        return list.transitions
    }

    func transition(_ key: String, to id: String) async throws {
        struct Body: Encodable {
            struct T: Encodable { let id: String }
            let transition: T
        }
        _ = try await request("issue/\(key)/transitions", method: "POST", body: Body(transition: .init(id: id)))
    }

    func assignableUsers(_ key: String, query: String) async throws -> [JiraUser] {
        try await get(
            "user/assignable/search",
            query: ["issueKey": key, server ? "username" : "query": query, "maxResults": peopleLimit(query)])
    }

    /// An empty query is the whole list (the picker's first rows; the Assignee chip where the site hides its people), a
    /// typed one the best matches.
    /// ponytail: one page of 1000, Jira's cap; Cloud keeps the assignable ones among the site's first 1000 users, so a
    /// larger site would need startAt paging.
    private func peopleLimit(_ query: String) -> String { query.isEmpty ? "1000" : "20" }

    func assign(_ key: String, to accountId: String?) async throws {
        struct Body: Encodable {
            let accountId: String?
            let key: String
            func encode(to e: Encoder) throws {
                var c = e.container(keyedBy: AnyKey.self)
                try c.encode(accountId, forKey: AnyKey(key))
            }
        }
        _ = try await request(
            "issue/\(key)/assignee", method: "PUT", body: Body(accountId: accountId, key: server ? "name" : "accountId")
        )
    }

    /// `parentId` (Cloud only) makes it a reply: Jira takes a top-level comment there, or one deleted with replies
    /// left, and refuses a reply.
    @discardableResult
    func addComment(_ key: String, body: ADFNode, parentId: String? = nil) async throws -> Comment? {
        struct Body: Encodable {
            let body: JSONValue
            let parentId: String?
        }
        let data = try await request(
            "issue/\(key)/comment", method: "POST", body: Body(body: text(body), parentId: parentId))
        // A successful post stands even on sites that return no usable comment. Never invite a second post.
        return try? decoder.decode(Comment.self, from: data)
    }

    func updateComment(_ key: String, id: String, body: ADFNode) async throws {
        struct Body: Encodable { let body: JSONValue }
        _ = try await request("issue/\(key)/comment/\(id)", method: "PUT", body: Body(body: text(body)))
    }

    /// Saves an edit into the comment as Jira has it by now. Throws `EditConflict` where that got a change to the same part.
    func updateComment(_ key: String, id: String, _ edit: DocumentEdit) async throws {
        let now: Comment = try await get("issue/\(key)/comment/\(id)")
        try await updateComment(key, id: id, body: edit.merged(into: now.body))
    }

    func deleteComment(_ key: String, id: String) async throws {
        _ = try await request("issue/\(key)/comment/\(id)", method: "DELETE")
    }

    /// People search for @mentions; falls back to assignable users when the site hides the directory.
    func users(matching query: String) async throws -> [JiraUser] {
        try await get("user/search", query: [server ? "username" : "query": query, "maxResults": "8"])
    }

    /// Every active person on the site, by name, one page after another. Cloud lists apps and service desk customers
    /// too and pages up to 1000 (asked for more, it sends 1000). Server's user search stops at 100 matches whatever
    /// the paging, so it walks the user list's cursor instead.
    func everyone() async throws -> [JiraUser] {
        var all: [JiraUser] = []
        if server {
            struct Page: Decodable {
                let values: [JiraUser]
                let isLast: Bool?
                let nextCursor: String?
            }
            var cursor: String?
            repeat {
                var query = ["maxResults": "1000"]
                query["cursor"] = cursor
                let p: Page = try await get("user/list", query: query)
                all += p.values
                cursor = p.isLast == false ? p.nextCursor : nil
            } while cursor != nil
        } else {
            while true {
                let page: [JiraUser] = try await get(
                    "users/search", query: ["startAt": "\(all.count)", "maxResults": "1000"])
                all += page
                if page.count < 1000 { break }
            }
        }
        return Self.people(all)
    }

    /// The people among a site's users: active humans, by name.
    static func people(_ users: [JiraUser]) -> [JiraUser] {
        users.filter { $0.active == true && ($0.accountType ?? "atlassian") == "atlassian" }
            .sorted { $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending }
    }

    func assignableUsers(project: String, query: String) async throws -> [JiraUser] {
        try await get(
            "user/assignable/search",
            query: ["project": project, server ? "username" : "query": query, "maxResults": peopleLimit(query)]
        )
    }

    // MARK: Create & edit

    func createIssueTypes(project: String) async throws -> [IssueType] {
        let m: CreateMetaTypes = try await get("issue/createmeta/\(project)/issuetypes", query: ["maxResults": "50"])
        return m.issueTypes
    }

    /// On Server the epic link shows as `parent`, as Cloud's does, and the epic name is the summary's to fill.
    func createFields(project: String, issueType: String) async throws -> [CreateField] {
        let m: CreateMetaFields = try await get(
            "issue/createmeta/\(project)/issuetypes/\(issueType)", query: ["maxResults": "200"])
        guard server, let epics else { return m.fields }
        return m.fields.compactMap { f in
            if f.fieldId == epics.name { return nil }
            if f.fieldId == epics.link, !m.fields.contains(where: { $0.fieldId == "parent" }) {
                return CreateField(
                    fieldId: "parent", name: f.name, required: f.required, schema: f.schema,
                    allowedValues: f.allowedValues)
            }
            return f
        }
    }

    func createIssue(fields: [String: JSONValue]) async throws -> CreatedIssue {
        struct Body: Encodable { let fields: [String: JSONValue] }
        var f = text(fields)
        if server, let name = epics?.name, f[name] == nil, let type = epics?.type,
            f["issuetype"]?.object?["id"]?.string == type
        {
            f[name] = f["summary"]
        }
        return try await send("issue", method: "POST", body: Body(fields: f))
    }

    /// On Server the epic link stands in for `parent`, so the page offers it the same way.
    func editMeta(_ key: String) async throws -> EditMeta {
        let m: EditMeta = try await get("issue/\(key)/editmeta")
        guard server, let link = epics?.link, let field = m.fields[link], m.fields["parent"] == nil else { return m }
        var fields = m.fields
        fields["parent"] = field
        return EditMeta(fields: fields)
    }

    func editIssue(_ key: String, fields: [String: JSONValue]) async throws {
        struct Body: Encodable { let fields: [String: JSONValue] }
        _ = try await request("issue/\(key)", method: "PUT", body: Body(fields: text(fields)))
    }

    /// As `updateComment`, for the description.
    func editDescription(_ key: String, _ edit: DocumentEdit) async throws {
        struct Now: Decodable {
            struct Fields: Decodable { let description: ADFNode? }
            let fields: Fields
        }
        let now: Now = try await get("issue/\(key)", query: ["fields": "description"])
        try await editIssue(key, fields: ["description": JSONValue(edit.merged(into: now.fields.description))])
    }

    /// Deletes the issue and its subtasks, which Jira otherwise refuses for a parent.
    /// Only the live tests call it, to clean up after themselves: it is here because `request` stays private.
    func deleteIssue(key: String) async throws {
        _ = try await request("issue/\(key)", query: ["deleteSubtasks": "true"], method: "DELETE")
    }

    /// Every label on the site, for suggestions while typing one. Server has no full list and answers only its 15 most
    /// used, so the label editors there also ask `labelSuggestions` for what is typed.
    func labels() async throws -> [String] {
        if server { return try await jqlSuggestions(field: "labels", value: "").map(\.value) }
        struct Page: Decodable {
            let values: [String]
            let isLast: Bool
        }
        var all: [String] = []
        while true {
            let page: Page = try await get("label", query: ["maxResults": "1000", "startAt": "\(all.count)"])
            all += page.values
            if page.isLast || page.values.isEmpty { return all }
        }
    }

    /// The labels starting with `prefix`, at most 15; Jira matches the prefix itself.
    func labelSuggestions(_ prefix: String) async throws -> [String] {
        try await jqlSuggestions(field: "labels", value: prefix).map(\.value)
    }

    func issueTypes() async throws -> [IssueType] { try await get("issuetype") }

    // MARK: Attachments

    @discardableResult
    func uploadAttachment(_ key: String, data: Data, filename: String) async throws -> [Attachment] {
        let boundary = "conductor-\(UUID().uuidString)"
        let safeName = filename.replacingOccurrences(of: "\"", with: "_")
        var body = Data()
        body.append(
            "--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"\(safeName)\"\r\nContent-Type: application/octet-stream\r\n\r\n"
                .data(using: .utf8)!)
        body.append(data)
        body.append("\r\n--\(boundary)--\r\n".data(using: .utf8)!)
        let resp = try await request(
            "issue/\(key)/attachments", method: "POST",
            upload: ("multipart/form-data; boundary=\(boundary)", body))
        return try decoder.decode([Attachment].self, from: resp)
    }

    func deleteAttachment(id: String) async throws {
        _ = try await request("attachment/\(id)", method: "DELETE")
    }

    // MARK: Links & relations

    func linkTypes() async throws -> [LinkType] {
        let l: LinkTypeList = try await get("issueLinkType")
        return l.issueLinkTypes
    }

    /// Creates "`from` <type's outward wording> `to`", e.g. from blocks to. Jira's POST names the sides the
    /// other way round from what it later reports on each issue: the issue posted as `inwardIssue` is the one
    /// whose link reads with the outward wording.
    func link(type: String, from: String, to: String) async throws {
        struct Ref: Encodable { let key: String }
        struct T: Encodable { let name: String }
        struct Body: Encodable {
            let type: T
            let inwardIssue: Ref
            let outwardIssue: Ref
        }
        _ = try await request(
            "issueLink", method: "POST",
            body: Body(type: T(name: type), inwardIssue: Ref(key: from), outwardIssue: Ref(key: to)))
    }

    func deleteLink(id: String) async throws {
        _ = try await request("issueLink/\(id)", method: "DELETE")
    }

    func pickIssues(query: String, excluding key: String? = nil, jql: String = "ORDER BY updated DESC") async throws
        -> [IssuePickerResult.Item]
    {
        // Jira's "History Search" section only knows issues opened on the web; the "Current Search" section
        // needs a JQL scope, and an empty-text query lists recent issues of that scope.
        // It also looks for a "+" as typed, which its index never holds: "C++" would not find "C++ parser".
        var q = ["query": query.replacing("+", with: " "), "showSubTasks": "true", "currentJQL": jql]
        if let key { q["currentIssueKey"] = key }
        let r: IssuePickerResult = try await get("issue/picker", query: q)
        return r.items
    }

    // MARK: Worklogs & watching

    /// `adjustsEstimate`: subtract the time from the remaining estimate, which Jira otherwise does on its own and
    /// which leaves a "0m remaining" on an issue that never had an estimate.
    func addWorklog(_ key: String, seconds: Int, comment: ADFNode?, started: Date, adjustsEstimate: Bool) async throws {
        struct Body: Encodable {
            let timeSpentSeconds: Int
            let comment: JSONValue?
            let started: String
        }
        _ = try await request(
            "issue/\(key)/worklog", query: ["adjustEstimate": adjustsEstimate ? "auto" : "leave"], method: "POST",
            body: Body(
                timeSpentSeconds: seconds, comment: comment.map(text), started: Self.jiraDate.string(from: started)))
    }

    func deleteWorklog(_ key: String, id: String) async throws {
        // Jira's default ("auto") hands the time back to the remaining estimate, inventing one on issues that had none.
        _ = try await request("issue/\(key)/worklog/\(id)", query: ["adjustEstimate": "leave"], method: "DELETE")
    }

    func watchers(_ key: String) async throws -> [JiraUser] {
        struct R: Decodable { let watchers: [JiraUser] }
        let r: R = try await get("issue/\(key)/watchers")
        return r.watchers
    }

    func watch(_ key: String, _ on: Bool, me: String? = nil) async throws {
        let accountId: String
        if let me { accountId = me } else { accountId = try await myself().accountId }
        if on {
            // The body is the bare account id as a JSON string, not an object; Jira answers 400 to `{"accountId": …}`.
            _ = try await request("issue/\(key)/watchers", method: "POST", body: accountId)
        } else {
            _ = try await request("issue/\(key)/watchers", query: [userKey: accountId], method: "DELETE")
        }
    }

    // MARK: Boards (Agile API)

    func boards(project: String) async throws -> [Board] {
        let p: BoardPage = try await get("board", query: ["projectKeyOrId": project, "maxResults": "50"], base: agile)
        return p.values
    }

    func boardConfiguration(_ id: Int) async throws -> BoardConfiguration {
        try await get("board/\(id)/configuration", base: agile)
    }

    /// A board's active and future sprints.
    func sprints(board: Int) async throws -> [Sprint] {
        let p: SprintPage = try await get(
            "board/\(board)/sprint", query: ["state": "active,future", "maxResults": "50"], base: agile)
        return p.values
    }

    /// `jql` narrows the board, e.g. with its quick filters. `parent` comes along for swimlanes. Pages and
    /// `written` as in `search`: Cloud reads a board's cards from the same index.
    func boardIssues(
        _ id: Int, sprint: Int?, jql: String? = nil, nextPageToken: String? = nil, maxResults: Int = 100,
        written: [String] = []
    ) async throws -> SearchPage {
        var q = ["maxResults": "\(maxResults)", "fields": listFields]
        if let jql { q["jql"] = jql }
        return try await page(
            sprint.map { "board/\(id)/sprint/\($0)/issue" } ?? "board/\(id)/issue", query: q, base: boardCards,
            nextPageToken: nextPageToken, written: written)
    }

    /// Whether a board draws its cards by Rank. A filter may sort them by anything else: a rank then moves nothing on
    /// the board, only the issue in everyone's backlog. Told from the cards, as the field's name in JQL is translated,
    /// and not from subtasks: Server lists them under their parents, whatever their own rank.
    func isRanked(board: Int) async throws -> Bool {
        struct Config: Decodable {
            // Server: `{}` on a board whose filter is not ordered by Rank.
            struct Ranking: Decodable { let rankCustomFieldId: Int? }
            let ranking: Ranking?
        }
        struct Page: Decodable {
            struct Card: Decodable { let fields: [String: JSONValue] }
            let issues: [Card]
        }
        let config: Config = try await get("board/\(board)/configuration", base: agile)
        guard let field = config.ranking?.rankCustomFieldId.map({ "customfield_\($0)" }) else { return false }
        let page: Page = try await get(
            "board/\(board)/issue", query: ["maxResults": "100", "fields": "\(field),issuetype"], base: boardCards)
        let ranks = page.issues.filter { $0.fields["issuetype"]?.object?["subtask"] != .bool(true) }
            .compactMap { $0.fields[field]?.string }
        return ranks == ranks.sorted()
    }

    /// Puts an issue right before or after another in Rank.
    func rank(_ key: String, before: Bool, _ other: String) async throws {
        let body: [String: JSONValue] = [
            "issues": .array([.string(key)]), before ? "rankBeforeIssue" : "rankAfterIssue": .string(other),
        ]
        let data = try await request("issue/rank", method: "PUT", body: body, base: agile)
        // A 207 is a success that names, per issue, what Jira refused.
        struct Answer: Decodable {
            struct Entry: Decodable {
                let status: Int
                let errors: [String]?
            }
            let entries: [Entry]
        }
        if let e = (try? JSONDecoder().decode(Answer.self, from: data))?.entries.first(where: { $0.status >= 300 }) {
            throw JiraError(status: e.status, data: try JSONEncoder().encode(["errorMessages": e.errors ?? []]))
        }
    }

    func quickFilters(board: Int) async throws -> [QuickFilter] {
        if server {
            // Server's Agile API has no quick filters; the board's configuration page reads them from here.
            struct Model: Decodable {
                struct Config: Decodable {
                    struct Q: Decodable {
                        let id: Int
                        let name: String
                        let query: String
                    }
                    let quickFilters: [Q]
                }
                let quickFilterConfig: Config
            }
            let m: Model = try await get(
                "rapidviewconfig/editmodel.json", query: ["rapidViewId": "\(board)"],
                base: account.site.appending(path: "rest/greenhopper/1.0"))
            return m.quickFilterConfig.quickFilters.map { QuickFilter(id: $0.id, name: $0.name, jql: $0.query) }
        }
        let p: QuickFilterPage = try await get("board/\(board)/quickfilter", query: ["maxResults": "50"], base: agile)
        return p.values
    }

    // MARK: Filters & JQL assist

    func jqlAutocomplete() async throws -> JQLAutocomplete { try await get("jql/autocompletedata") }

    func jqlSuggestions(field: String, value: String) async throws -> [JQLSuggestions.Result] {
        let s: JQLSuggestions = try await get(
            "jql/autocompletedata/suggestions", query: ["fieldName": field, "fieldValue": value])
        return s.results
    }

    func browseURL(_ key: String) -> URL { account.site.appending(path: "browse/\(key)") }
    /// A board on the web: `rapidView=ID` redirects to the right team- or company-managed URL. Without an id,
    /// `/projects/KEY` lands on the project's own board; `RapidBoard.jspa?projectKey=` picks a wrong board.
    func boardURL(project: String, board: Int? = nil) -> URL {
        guard let board else { return account.site.appending(path: "projects/\(project)") }
        return account.site.appending(path: "secure/RapidBoard.jspa").appending(queryItems: [
            URLQueryItem(name: "rapidView", value: String(board))
        ])
    }
}

/// A Server's epic fields: the custom field naming an issue's epic, the epic's own name field, the epic issue type.
struct EpicFields: Codable, Hashable, Sendable {
    let link: String
    let name: String?
    let type: String?
}

// MARK: - Keychain

@MainActor enum Keychain {
    /// The last read failed for a reason other than "no item" (locked, a denied prompt). The accounts are still in
    /// there; nothing may write until a read succeeds.
    private(set) static var isUnavailable = false
    /// The last read found the data protection keychain locked (-25308 until the session's first unlock): it answers
    /// once the user logs in, so launch waits on its spinner rather than show the sign-in card.
    private(set) static var isLocked = false
    /// The last read's status, for the sign-in card to say why no accounts came back.
    private(set) static var lastStatus: OSStatus = errSecSuccess

    /// The data protection keychain grants access by entitlement (team + bundle id), so a rebuilt binary never
    /// raises the "wants to use your confidential information" dialog that the legacy keychain's per-binary ACL
    /// does. It needs a signing team; ad-hoc builds (CI releases) stay on the legacy keychain.
    private static let dataProtected: Bool = {
        guard let task = SecTaskCreateFromSelf(nil) else { return false }
        return SecTaskCopyValueForEntitlement(task, "com.apple.application-identifier" as CFString, nil) != nil
    }()

    private static var query: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "org.evgenii.conductor",
            kSecAttrAccount as String: "accounts",
            kSecUseDataProtectionKeychain as String: dataProtected,
        ]
    }

    static func load() -> [Account] {
        // A hosted unit test must never restore real accounts or start their background sync.
        if ConductorApp.hostingTests { return [] }
        var q = query
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &out)
        isUnavailable = status != errSecSuccess && status != errSecItemNotFound
        isLocked = status == errSecInteractionNotAllowed
        lastStatus = status
        guard status == errSecSuccess, let data = out as? Data else {
            if isUnavailable { NSLog("Keychain read failed: %d", status) }
            return []
        }
        // An unreadable credential must not make the next sign-in overwrite every other account.
        guard let accounts = try? JSONDecoder().decode([Account].self, from: data) else {
            isUnavailable = true
            lastStatus = errSecDecode
            return []
        }
        return accounts
    }

    @discardableResult static func save(_ accounts: [Account]) -> Bool {
        if ConductorApp.hostingTests { return true }
        guard !isUnavailable, let data = try? JSONEncoder().encode(accounts) else { return false }
        if accounts.isEmpty {
            let status = SecItemDelete(query as CFDictionary)
            return status == errSecSuccess || status == errSecItemNotFound
        }
        // Updated in place: a delete followed by a failed add (the keychain locked) left no accounts at all.
        var status = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var q = query
            q[kSecValueData as String] = data
            status = SecItemAdd(q as CFDictionary, nil)
        }
        if status != errSecSuccess { NSLog("Keychain write failed: %d", status) }
        return status == errSecSuccess
    }
}

/// Ends a request at its redirect, to read where it points.
final class StopAtRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest
    ) async -> URLRequest? { nil }
}
