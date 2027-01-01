import Foundation
import Synchronization
import XCTest

@testable import Conductor

private final class OAuthStub: StubProtocol {
    static let cloud = UUID()
    static let host = "oauth-\(UUID().uuidString.lowercased()).atlassian.net"
    struct State {
        var requests: [URLRequest] = []
        var refreshStatus = 200
        /// The endpoint that never answers.
        var timesOut: String?
        var user = "tester"
        var deny = false
        var pagedProjects = false
        var graphBodies: [[String: JSONValue]] = []
        var starReply: String?
        var hold: String?
        var resume: (@Sendable () -> Void)?
    }
    static let state = Mutex(State())

    override class func canInit(with request: URLRequest) -> Bool {
        [host, "cdn.invalid", "api.atlassian.com", "conductor-auth.netlify.app"].contains(request.url?.host() ?? "")
    }
    override func startLoading() {
        let fixture = Self.state.withLock { state in
            state.requests.append(request)
            return state
        }
        let url = request.url!
        if fixture.timesOut == url.lastPathComponent {
            // As URLSession's own failures do, it names the request.
            let error = URLError(.timedOut, userInfo: [NSURLErrorFailingURLErrorKey: url])
            client?.urlProtocol(self, didFailWithError: error)
            return
        }
        let auth = request.value(forHTTPHeaderField: "Authorization")
        let status: Int
        let body: String
        switch url.lastPathComponent {
        case "exchange", "refresh":
            status = fixture.refreshStatus
            body =
                status == 200
                ? #"{"access_token":"fresh","refresh_token":"rotated","expires_in":3600}"#
                : #"{"error":"invalid_grant"}"#
        case "accessible-resources":
            status = 200
            body = """
                [{"id":"\(Self.cloud)","url":"https://\(Self.host)","scopes":["read:jira-work"]},
                {"id":"\(UUID())","url":"https://other.atlassian.net","scopes":["read:jira-work"]},
                {"id":"\(UUID())","url":"https://wiki.atlassian.net","scopes":["read:confluence-content.all"]}]
                """
        case "myself":
            status = auth == "Bearer stale" || fixture.deny ? 401 : 200
            body = #"{"accountId":"\#(fixture.user)","displayName":"Tester"}"#
        case "graphql":
            status = 200
            let fields = (try? JSONDecoder().decode([String: JSONValue].self, from: sent)) ?? [:]
            Self.state.withLock { $0.graphBodies.append(fields) }
            if fields["query"]?.string?.contains("tenantContexts") == true {
                body = #"{"data":{"tenantContexts":[{"cloudId":"\#(Self.cloud)"}]}}"#
            } else {
                let value = fields["variables"]?.object?["input"]?.object?["isFavourite"]?.bool ?? false
                body =
                    fixture.starReply ?? """
                        {"data":{"jira":{"setEntityIsFavourite":{"success":true,"errors":[],"favouriteValue":{"isFavourite":\(value)}}}}}
                        """
            }
        case "search":
            if fixture.pagedProjects && url.query()?.contains("startAt=0") == true {
                (status, body) = (
                    200, #"{"isLast":false,"values":[{"id":"8","key":"AA","name":"Another","favourite":false}]}"#
                )
            } else {
                status = fixture.deny ? 403 : 200
                body = #"{"isLast":true,"values":[{"id":"7","key":"QA","name":"Updated name","favourite":false}]}"#
            }
        case "board":
            (status, body) = (200, #"{"values":[]}"#)
        default:
            (status, body) = (200, "[]")
        }
        if fixture.hold == url.lastPathComponent {
            nonisolated(unsafe) let stub = self
            Self.state.withLock {
                $0.hold = nil
                $0.resume = { stub.respond(url, status, body) }
            }
            return
        }
        respond(url, status, body)
    }
    private func respond(_ url: URL, _ status: Int, _ body: String) {
        answer(body, status: status)
    }
}

@MainActor final class OAuthTests: XCTestCase {
    private let site = URL(string: "https://\(OAuthStub.host)")!
    private var requests: [URLRequest] { OAuthStub.state.withLock { $0.requests } }
    private var rotations: Int { requests.filter { $0.url?.path == "/oauth/refresh" }.count }

    override func setUp() async throws {
        OAuthStub.state.withLock { $0 = .init() }
        URLProtocol.registerClass(OAuthStub.self)
    }

    override func tearDown() async throws {
        URLProtocol.unregisterClass(OAuthStub.self)
    }

    private func account(_ access: String = "current", expires: Date = .distantFuture) -> Account {
        var account = Account(site: site, email: "", token: "")
        account.oauth = OAuthGrant(
            cloudID: OAuthStub.cloud, tokens: .init(access: access, refresh: "original", expires: expires))
        return account
    }

    func testBrowserHandoffAndSiteChoice() async throws {
        let attempt = OAuth.Attempt()
        XCTAssertNotEqual(attempt.start, OAuth.Attempt().start)
        XCTAssertEqual(attempt.start.host(), "conductor-auth.netlify.app")
        let callback = "\(OAuth.scheme)://callback"
        for url in [
            "https://callback?ticket=x", "\(callback)?ticket=x&ticket=y", "\(callback)/bad?ticket=x",
            "\(callback)?error=access_denied",
        ] {
            do {
                _ = try await attempt.exchange(URL(string: url)!)
                XCTFail("Unexpected exchange")
            } catch { XCTAssertEqual(error.isCancelled, url.hasSuffix("access_denied")) }
        }
        XCTAssertTrue(requests.isEmpty)
        let tokens = try await attempt.exchange(URL(string: "\(callback)?ticket=test")!)
        XCTAssertEqual(requests.first?.url?.path, "/oauth/exchange")
        XCTAssertNil(requests.first?.url?.query)
        let all = try await OAuth.sites(tokens, for: nil)
        XCTAssertEqual(all.count, 2)
        let selected = try await OAuth.sites(tokens, for: account())
        XCTAssertEqual(selected.map(\.id), [OAuthStub.cloud])
        XCTAssertEqual(requests.last?.value(forHTTPHeaderField: "Authorization"), "Bearer fresh")
        do {
            _ = try await OAuth.sites(
                tokens, for: Account(site: URL(string: "https://missing.atlassian.net")!, email: "a", token: "t"))
            XCTFail("Wrong site")
        } catch OAuth.Failure.site {}
    }

    func testConcurrentExpiryRotatesOnceAndSavesTheNewPair() async throws {
        let a = account(expires: .distantPast)
        var saved: [Data] = []
        a.oauth?.save = {
            saved.append(try! JSONEncoder().encode(a))
            return true
        }
        defer { a.oauth?.save = nil }
        let client = JiraClient(account: a)
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<12 { group.addTask { _ = try await client.myself() } }
            try await group.waitForAll()
        }
        XCTAssertEqual(rotations, 1)
        XCTAssertEqual(saved.count, 1)
        let data = try XCTUnwrap(saved.first)
        XCTAssertTrue(String(decoding: data, as: UTF8.self).contains("rotated"))
        let restored = try JSONDecoder().decode(Account.self, from: data)
        _ = try await JiraClient(account: restored).myself()
        XCTAssertEqual(rotations, 1)
        XCTAssertEqual(requests.last?.value(forHTTPHeaderField: "Authorization"), "Bearer fresh")
    }

    func testRejectedAccessRetriesOnceAndLateRejectionsReuseTheNewToken() async throws {
        let a = account("stale")
        let client = JiraClient(account: a)
        _ = try await client.myself()
        _ = try await a.oauth?.access(replacing: "stale")
        XCTAssertEqual(rotations, 1)
        OAuthStub.state.withLock { $0.deny = true }
        do {
            _ = try await client.myself()
            XCTFail()
        } catch { XCTAssertTrue(error.isRejectedSignIn) }
        XCTAssertEqual(rotations, 2)
        XCTAssertEqual(requests.filter { $0.url?.lastPathComponent == "myself" }.count, 4)
    }

    func testKeychainRetryKeepsTheRotatedPair() async throws {
        let a = account(expires: .distantPast)
        var attempts = 0
        a.oauth?.save = {
            attempts += 1
            return attempts > 1
        }
        let client = JiraClient(account: a)
        do {
            _ = try await client.myself()
            XCTFail()
        } catch OAuth.Failure.save {}
        _ = try await client.myself()
        XCTAssertEqual(attempts, 2)
        XCTAssertEqual(rotations, 1)
        XCTAssertEqual(requests.last?.value(forHTTPHeaderField: "Authorization"), "Bearer fresh")
    }

    func testTemporaryFailureThenRevocation() async throws {
        let a = account(expires: .distantPast)
        let client = JiraClient(account: a)
        OAuthStub.state.withLock { $0.refreshStatus = 502 }
        do {
            _ = try await client.myself()
            XCTFail()
        } catch { XCTAssertFalse(error.isRejectedSignIn) }
        OAuthStub.state.withLock { $0.refreshStatus = 400 }
        for _ in 0..<3 {
            do {
                _ = try await client.myself()
                XCTFail()
            } catch { XCTAssertTrue(error.isRejectedSignIn) }
        }
        XCTAssertEqual(rotations, 2)
    }

    /// The sign-in failed before the comment went out: Outbox offers Retry rather than ask Jira for it.
    func testACommentWhoseSignInCannotBeRefreshedOrSavedIsNotSent() async throws {
        let refused = account(expires: .distantPast)
        let unsaved = account(expires: .distantPast)
        unsaved.oauth?.save = { false }
        for (a, status) in [(refused, 502), (unsaved, 200)] {
            OAuthStub.state.withLock { ($0.requests, $0.refreshStatus) = ([], status) }
            do {
                _ = try await JiraClient(account: a).addComment("QA-14", body: .document(markdown: "Text"))
                XCTFail("Sent without a sign-in")
            } catch {
                XCTAssertEqual(OutboxItem.Delivery.failure(error), .notSent(error.localizedDescription))
            }
            XCTAssertEqual(requests.map(\.url?.path), ["/oauth/refresh"])
        }
    }

    /// CON-503: nor did one whose refresh timed out. One that timed out itself may be in Jira.
    func testOnlyACommentThatTimedOutItselfIsChecked() async throws {
        for (endpoint, expires) in [("refresh", Date.distantPast), ("comment", .distantFuture)] {
            OAuthStub.state.withLock { ($0.requests, $0.timesOut) = ([], endpoint) }
            do {
                _ = try await JiraClient(account: account(expires: expires))
                    .addComment("QA-14", body: .document(markdown: "Text"))
                XCTFail("Sent without an answer")
            } catch {
                XCTAssertTrue(error.isOffline)
                XCTAssertEqual(
                    OutboxItem.Delivery.failure(error),
                    endpoint == "refresh" ? .notSent(error.localizedDescription) : .checking)
            }
            XCTAssertEqual(requests.map(\.url?.lastPathComponent), [endpoint])
        }
    }

    func testARevokedSignInMarksItsAccount() async throws {
        let session = Session(accounts: [])
        let st = try await session.add(account())
        defer { session.remove(st.account) }
        XCTAssertNil(st.mark)
        OAuthStub.state.withLock { ($0.deny, $0.refreshStatus) = (true, 400) }
        do {
            _ = try await st.client.myself()
            XCTFail("Atlassian revoked the sign-in")
        } catch { XCTAssertTrue(error.isRejectedSignIn) }
        XCTAssertTrue(st.mark?.isRejectedSignIn == true, "the sidebar asks to sign in by this")
    }

    func testGatewayAndMediaIsolation() async throws {
        var client = JiraClient(account: account())
        client.mediaSession = .shared
        XCTAssertEqual(client.browseURL("QA-14").host(), OAuthStub.host)
        _ = try await client.boards(project: "QA")
        _ = try await client.uploadAttachment("QA-14", data: Data(), filename: "file")
        _ = try await client.data(for: site.appending(path: "rest/api/3/attachment/content/14"))
        _ = try await client.data(for: URL(string: "https://cdn.invalid/file")!)
        _ = try await client.data(for: OAuth.api.appending(path: "ex/jira/other/rest/api/3/file"))
        _ = try await client.data(for: OAuth.api.appending(path: "graphql"))
        XCTAssertEqual(requests.count, 6)
        for request in requests.prefix(3) {
            XCTAssertEqual(request.url?.host(), "api.atlassian.com")
            XCTAssertTrue(request.url!.path.hasPrefix("/ex/jira/\(OAuthStub.cloud.uuidString.lowercased())/rest/"))
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer current")
            XCTAssertFalse(request.httpShouldHandleCookies)
        }
        for request in requests.suffix(3) { XCTAssertNil(request.value(forHTTPHeaderField: "Authorization")) }
    }

    private let project = Project(
        id: "7", key: "QA", name: "QA", projectTypeKey: nil, avatarUrls: nil, favourite: false)

    func testProjectStarsUseEachCloudSignInAndCacheOnlyConfirmedValues() async throws {
        for a in [account("current"), Account(site: site, email: "tester", token: "secret")] {
            OAuthStub.state.withLock { $0 = .init() }
            defer { DiskCache.remove(a) }
            let st = AccountState(account: a)
            st.projects = [project]
            for value in [true, false] {
                try await st.setStarred(value, project: project)
                XCTAssertEqual(st.starred.contains("QA"), value)
                await DiskCache.drained()
                XCTAssertEqual(DiskCache.load([Project].self, account: a, name: "projects")?.first?.favourite, value)
                let body = try XCTUnwrap(OAuthStub.state.withLock { $0.graphBodies.last })
                XCTAssertTrue(body["query"]?.string?.contains("setEntityIsFavourite") == true)
                let input = body["variables"]?.object?["input"]?.object
                XCTAssertEqual(
                    input?["entityId"], .string("ari:cloud:jira:\(OAuthStub.cloud.uuidString.lowercased()):project/7"))
                XCTAssertEqual(input?["isFavourite"], .bool(value))
            }
            let token = a.oauth == nil
            XCTAssertEqual(requests.count, token ? 3 : 2)
            for request in requests {
                XCTAssertEqual(
                    request.url,
                    token ? site.appending(path: "gateway/api/graphql") : OAuth.api.appending(path: "graphql"))
                XCTAssertEqual(
                    request.value(forHTTPHeaderField: "Authorization"),
                    token ? "Basic " + Data("tester:secret".utf8).base64EncodedString() : "Bearer current")
                XCTAssertFalse(request.httpShouldHandleCookies)
            }
        }
    }

    private func waitForHeldReply() async throws -> @Sendable () -> Void {
        for _ in 0..<200 {
            if let resume = OAuthStub.state.withLock({ $0.resume }) { return resume }
            try await Task.sleep(for: .milliseconds(5))
        }
        throw URLError(.timedOut)
    }

    func testRejectedStarRollsBackAndBlocksASecondToggleWhilePending() async throws {
        let st = AccountState(account: account())
        st.projects = [project]
        OAuthStub.state.withLock {
            $0.hold = "graphql"
            $0.starReply =
                #"{"data":{"jira":{"setEntityIsFavourite":{"success":false,"errors":[{"message":"Refused"}]}}}}"#
        }
        let write = Task { try await st.setStarred(true, project: project) }
        let resume = try await waitForHeldReply()
        XCTAssertEqual(st.starred, ["QA"])
        XCTAssertEqual(st.projects.first?.favourite, false)
        try await st.setStarred(false, project: project)
        XCTAssertEqual(requests.count, 1)
        resume()
        do {
            try await write.value
            XCTFail("Accepted a rejected mutation")
        } catch {}
        XCTAssertTrue(st.starred.isEmpty)
        XCTAssertTrue(st.pendingStars.isEmpty)
        XCTAssertNil(DiskCache.load([Project].self, account: st.account, name: "projects"))
    }

    func testStarNeedsAnUnambiguousAcknowledgement() async throws {
        let client = JiraClient(account: account())
        for reply in [
            #"{"errors":[{"message":"Partial data"}],"data":{"jira":{"setEntityIsFavourite":{"success":true,"errors":[],"favouriteValue":{"isFavourite":true}}}}}"#,
            #"{"data":{"jira":{"setEntityIsFavourite":{"success":true,"errors":[],"favouriteValue":{"isFavourite":false}}}}}"#,
        ] {
            OAuthStub.state.withLock { $0.starReply = reply }
            do {
                try await client.setStarred(true, projectID: project.id)
                XCTFail("Accepted an unconfirmed star")
            } catch {
                XCTAssertEqual((error as? URLError)?.code, .badServerResponse)
            }
        }
    }

    func testRefreshProjectsOnlyLoadsThatSitesProjectPagesAndPreservesThemOnFailure() async throws {
        let st = AccountState(account: account())
        defer { DiskCache.remove(st.account) }
        st.projects = [project]
        OAuthStub.state.withLock { ($0.hold, $0.pagedProjects) = ("search", true) }
        let first = Task { try await st.refreshProjects() }
        let resume = try await waitForHeldReply()
        XCTAssertTrue(st.refreshingProjects)
        try await st.refreshProjects()
        resume()
        try await first.value
        XCTAssertFalse(st.refreshingProjects)
        XCTAssertEqual(st.projects.map(\.name), ["Another", "Updated name"])
        XCTAssertEqual(requests.count, 2)
        let url = try XCTUnwrap(requests.first?.url)
        XCTAssertTrue(url.path.hasSuffix("/project/search"))
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
        XCTAssertEqual(query?.first { $0.name == "expand" }?.value, "favourite")
        XCTAssertTrue(requests.last?.url?.query()?.contains("startAt=1") == true)

        try await st.setStarred(true, project: project)
        OAuthStub.state.withLock { $0.deny = true }
        do {
            try await st.refreshProjects()
            XCTFail("Expected Jira to refuse the refresh")
        } catch { XCTAssertEqual((error as? JiraError)?.status, 403) }
        XCTAssertFalse(st.refreshingProjects)
        XCTAssertEqual(st.starred, ["QA"])
        XCTAssertEqual(st.projects.count, 2)
        await DiskCache.drained()
        XCTAssertEqual(DiskCache.load([Project].self, account: st.account, name: "projects")?.last?.favourite, true)
        XCTAssertEqual(requests.count, 5)
    }

    func testOlderCatalogCannotUndoNewerProjectRefresh() async throws {
        let st = AccountState(account: account())
        defer { DiskCache.remove(st.account) }
        OAuthStub.state.withLock { $0.hold = "search" }
        let catalog = Task { await st.refreshCatalog() }
        let resume = try await waitForHeldReply()
        OAuthStub.state.withLock { $0.pagedProjects = true }
        try await st.refreshProjects()
        resume()
        await catalog.value
        XCTAssertEqual(st.projects.map(\.key), ["AA", "QA"])
    }

    func testSlowCatalogKeepsNewStarAndFreshProjectName() async throws {
        let st = AccountState(account: account())
        defer { DiskCache.remove(st.account) }
        st.projects = [project]
        OAuthStub.state.withLock { $0.hold = "search" }
        let refresh = Task { await st.refreshCatalog() }
        let resume = try await waitForHeldReply()
        try await st.setStarred(true, project: project)
        resume()
        await refresh.value
        XCTAssertEqual(st.starredProjects.first?.name, "Updated name")
        await DiskCache.drained()
        XCTAssertEqual(DiskCache.load([Project].self, account: st.account, name: "projects")?.first?.favourite, true)
    }

    func testSwitchPreservesStateAndRejectsAnotherBrowserUser() async throws {
        let original = Account(site: site, email: "tester@example.invalid", token: "legacy")
        let legacy = try JSONDecoder().decode(Account.self, from: JSONEncoder().encode(original))
        XCTAssertNil(legacy.oauth)
        let session = Session(accounts: [])
        let st = try await session.add(legacy)
        defer { session.remove(st.account) }
        let old = st.account
        OAuthStub.state.withLock { $0.user = "someone-else" }
        do {
            _ = try await session.add(account(), replacing: old)
            XCTFail()
        } catch OAuth.Failure.identity {}
        XCTAssertEqual(session.accounts, [old])
        OAuthStub.state.withLock { $0.user = "tester" }
        let same = try await session.add(account(), replacing: old)
        XCTAssertTrue(same === st)
        XCTAssertEqual(st.id, old.id)
        XCTAssertEqual(st.account.email, old.email)
        XCTAssertTrue(st.account.token.isEmpty)
        XCTAssertNotNil(st.account.oauth)
        let grant = st.account.oauth
        var wrongSite = account()
        wrongSite.oauth = OAuthGrant(
            cloudID: UUID(), tokens: .init(access: "other", refresh: "unused", expires: .distantFuture))
        do {
            _ = try await session.add(wrongSite, replacing: st.account)
            XCTFail("The host name alone cannot identify a Jira tenant")
        } catch OAuth.Failure.identity {}
        XCTAssertTrue(st.account.oauth === grant)
        let restored = try await session.add(legacy, replacing: st.account)
        XCTAssertTrue(restored === st)
        XCTAssertEqual(session.accounts, [old])
        XCTAssertFalse(grant?.save?() ?? true)
    }
}
