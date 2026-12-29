import Foundation
import Synchronization
import XCTest

@testable import Conductor

private final class OAuthStub: URLProtocol {
    static let cloud = UUID()
    static let host = "oauth-\(UUID().uuidString.lowercased()).atlassian.net"
    struct State {
        var requests: [URLRequest] = []
        var refreshStatus = 200
        var user = "tester"
        var deny = false
    }
    static let state = Mutex(State())

    override class func canInit(with request: URLRequest) -> Bool {
        [host, "cdn.invalid", "api.atlassian.com", "conductor-auth.netlify.app"].contains(request.url?.host() ?? "")
    }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        let fixture = Self.state.withLock { state in
            state.requests.append(request)
            return state
        }
        let url = request.url!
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
        case "board":
            (status, body) = (200, #"{"values":[]}"#)
        default:
            (status, body) = (200, "[]")
        }
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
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

    func testGatewayAndMediaIsolation() async throws {
        var client = JiraClient(account: account())
        client.mediaSession = .shared
        XCTAssertEqual(client.browseURL("QA-14").host(), OAuthStub.host)
        _ = try await client.boards(project: "QA")
        _ = try await client.uploadAttachment("QA-14", data: Data(), filename: "file")
        _ = try await client.data(for: site.appending(path: "rest/api/3/attachment/content/14"))
        _ = try await client.data(for: URL(string: "https://cdn.invalid/file")!)
        _ = try await client.data(for: OAuth.api.appending(path: "ex/jira/other/rest/api/3/file"))
        XCTAssertEqual(requests.count, 5)
        for request in requests.prefix(3) {
            XCTAssertEqual(request.url?.host(), "api.atlassian.com")
            XCTAssertTrue(request.url!.path.hasPrefix("/ex/jira/\(OAuthStub.cloud.uuidString.lowercased())/rest/"))
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer current")
            XCTAssertFalse(request.httpShouldHandleCookies)
        }
        for request in requests.suffix(2) { XCTAssertNil(request.value(forHTTPHeaderField: "Authorization")) }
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
