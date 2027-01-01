import Synchronization
import UserNotifications
import XCTest

@testable import Conductor

private final class NotificationStub: StubProtocol {
    struct Request {
        let url: URL
        let authorization: String?
        var path: String { url.path() }
        var host: String? { url.host() }
        var offset: Int { Int(query("startAt") ?? "") ?? 0 }
        var jql: String { query("jql") ?? "" }
        var wantsComments: Bool { jql.contains("updated >=") }

        func query(_ name: String) -> String? {
            URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == name }?.value
        }

        /// Jira includes only the fields requested by the search.
        func issue(_ key: String, comments: String = #"{"comments":[],"total":0}"#, updated: Int = 0) -> String {
            let fields: [String: String] = [
                "summary": #""Fixture issue""#,
                "status": #"{"id":"done","name":"Done","statusCategory":{"key":"done","name":"Done"}}"#,
                "issuetype": #"{"id":"task","name":"Task"}"#,
                "updated": #""\#(date(updated))""#,
                "comment": comments,
            ]
            let included =
                query("fields")?.split(separator: ",").compactMap { field in
                    fields[String(field)].map { #""\#(field)":\#($0)"# }
                } ?? []
            return #"{"key":"\#(key)","id":"\#(key)","fields":{\#(included.joined(separator: ","))}}"#
        }
    }

    struct Reply {
        var status = 200
        var body: String

        static func search(_ issues: [String] = [], total: Int? = nil) -> Self {
            Self(body: #"{"issues":[\#(issues.joined(separator: ","))],"total":\#(total ?? issues.count)}"#)
        }
    }

    static let cloud = UUID()
    static let handler = Mutex<(@Sendable (Request) -> Reply)?>(nil)
    static let requests = Mutex<[Request]>([])

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host()?.hasSuffix(".notice-test.invalid") == true
            || request.url?.path().hasPrefix("/ex/jira/\(cloud.uuidString.lowercased())/") == true
    }

    override func startLoading() {
        let incoming = Request(url: request.url!, authorization: request.value(forHTTPHeaderField: "Authorization"))
        Self.requests.withLock { $0.append(incoming) }
        let handler = Self.handler.withLock { $0 }
        let reply = handler?(incoming) ?? Reply(status: 500, body: "{}")
        answer(reply.body, status: reply.status)
    }
}

private let started = Date(timeIntervalSince1970: 1_800_000_000)

private func date(_ seconds: Int) -> String {
    started.addingTimeInterval(Double(seconds)).formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true))
}

private func comment(_ id: Int, by author: String, at time: Int, body: String) -> String {
    #"{"id":"\#(id)","author":\#(author),"body":\#(body),"created":"\#(date(time))","updated":"\#(date(time))"}"#
}

private func commentPage(_ comments: [String], total: Int? = nil) -> String {
    #"{"comments":[\#(comments.joined(separator: ","))],"total":\#(total ?? comments.count)}"#
}

@MainActor final class NotificationTests: XCTestCase {
    private let notifier = Notifier()

    override func setUp() async throws {
        NotificationStub.requests.withLock { $0 = [] }
        URLProtocol.registerClass(NotificationStub.self)
    }

    override func tearDown() async throws {
        URLProtocol.unregisterClass(NotificationStub.self)
        NotificationStub.handler.withLock { $0 = nil }
    }

    private func account(_ site: String = "office", user: String = "first") -> Account {
        Account(site: URL(string: "http://\(site).notice-test.invalid:8080/jira")!, email: user, token: user)
    }

    private func poll(_ account: Account, at seconds: Int) async -> [Notifier.Notice] {
        var notices: [Notifier.Notice] = []
        await notifier.poll(account, at: started.addingTimeInterval(Double(seconds))) { notices.append($0) }
        return notices
    }

    func testDefaultIntervalsOfBothBuilds() {
        var oauth = account()
        oauth.oauth = OAuthGrant(
            cloudID: NotificationStub.cloud, tokens: .init(access: "test", refresh: "test", expires: .distantFuture))
        for (appStore, background, minutes) in [
            (false, false, 5), (false, true, 10), (true, false, 5), (true, true, 5),
        ] {
            func every(_ account: Account, _ setting: Int) -> Int {
                Notifier.minutes(account, setting: setting, background: background, appStore: appStore)
            }
            XCTAssertEqual(every(oauth, 0), minutes, "App Store \(appStore), background \(background)")
            XCTAssertEqual(every(account(), 0), 3)
            for setting in [1, 3, 30] { XCTAssertEqual(every(oauth, setting), setting) }
        }
    }

    func testOAuthNotificationsContinueInBackgroundAndRespectTheSelectedInterval() async {
        var oauth = Account(site: URL(string: "https://notice-test.atlassian.net")!, email: "oauth", token: "")
        oauth.oauth = OAuthGrant(
            cloudID: NotificationStub.cloud, tokens: .init(access: "test", refresh: "test", expires: .distantFuture))
        let token = Account(site: oauth.site, email: "token", token: "t")
        let server = account()
        for a in [oauth, token, server] {
            _ = await poll(a, at: 0)
            for background in [true, false] {
                for setting in [0, 1, 3, 5, 10, 30] {
                    let minutes = Notifier.minutes(a, setting: setting, background: background)
                    let due = started.addingTimeInterval(Double(minutes * 60))
                    XCTAssertFalse(
                        notifier.due(
                            a, at: due.addingTimeInterval(-1), setting: setting, background: background,
                            returning: false))
                    XCTAssertTrue(notifier.due(a, at: due, setting: setting, background: background, returning: false))
                    XCTAssertEqual(
                        notifier.due(a, at: due, setting: setting, background: background, returning: true),
                        a.oauth != nil)
                }
            }
        }
        NotificationStub.handler.withLock {
            $0 = { request in
                if request.path.hasSuffix("/myself") { return .init(body: #"{"accountId":"me","displayName":"Me"}"#) }
                guard request.wantsComments else { return .search() }
                let posted = comment(20, by: #"{"accountId":"other","displayName":"Alex"}"#, at: 33, body: #""Reply""#)
                return .search([request.issue("QA-14", comments: commentPage([posted]))])
            }
        }
        let first = await poll(oauth, at: 60)
        XCTAssertEqual(first.map(\.body), ["Reply"])
        XCTAssertEqual(NotificationStub.requests.withLock { $0.filter { $0.path.hasSuffix("/search/jql") }.count }, 3)
        let again = await poll(oauth, at: 100)
        XCTAssertTrue(again.isEmpty, "A second scan across activation must not duplicate a banner")
    }

    /// macOS hands the click that launched the app only to a delegate set before the launch ends. No window, and so
    /// no restore, has run in the test host.
    func testLaunchListensForClickedNotifications() {
        XCTAssertTrue(UNUserNotificationCenter.current().delegate === Notifier.shared)
    }

    func testTurningNotificationsBackOnSkipsWhatHappenedWhileTheyWereOff() async {
        let a = account()
        let now = Int(Date.now.timeIntervalSince(started))
        NotificationStub.handler.withLock {
            $0 = { request in
                if request.path.hasSuffix("/myself") { return .init(body: #"{"name":"me","displayName":"Me"}"#) }
                guard request.wantsComments else { return .search() }
                let author = #"{"name":"other","displayName":"Alex"}"#
                let missed = comment(1, by: author, at: now - 3600, body: #""While off""#)
                let new = comment(2, by: author, at: now + 30, body: #""Back on""#)
                return .search([request.issue("QA-14", comments: commentPage([missed, new]))])
            }
        }
        _ = await poll(a, at: now - 7200)
        defer { UserDefaults.conductor.removeObject(forKey: "notificationsEnabled") }
        UserDefaults.conductor.set(false, forKey: "notificationsEnabled")
        await notifier.poll()
        UserDefaults.conductor.set(true, forKey: "notificationsEnabled")
        let first = await poll(a, at: now + 60)
        XCTAssertEqual(first.map(\.body), ["Back on"])
    }

    /// The same with the switch of System Settings, which the app only hears of as it asks (CON-503).
    func testTurningNotificationsBackOnInSystemSettingsSkipsWhatHappenedWhileTheyWereOff() async {
        let a = account()
        let now = Int(Date.now.timeIntervalSince(started))
        NotificationStub.handler.withLock {
            $0 = { request in
                if request.path.hasSuffix("/myself") { return .init(body: #"{"name":"me","displayName":"Me"}"#) }
                guard request.wantsComments else { return .search() }
                let author = #"{"name":"other","displayName":"Alex"}"#
                let missed = comment(1, by: author, at: now - 3600, body: #""While off""#)
                return .search([request.issue("QA-14", comments: commentPage([missed]))])
            }
        }
        let session = Session(accounts: [a])
        session.attach(AccountState(account: a))
        for (answer, news) in [(UNError.notificationsNotAllowed, [String]()), (.attachmentInvalidURL, ["While off"])] {
            notifier.reset(a.id)
            _ = await poll(a, at: now - 7200)
            notifier.authorize = { throw UNError(answer) }
            notifier.start(session)
            await notifier.poll()
            let first = await poll(a, at: now + 60)
            XCTAssertEqual(first.map(\.body), news, "only an answer that they are off skips")
        }
    }

    func testSameIssueAndCommentIDsOnDifferentSitesAndTwoAccountsOnOneSite() async {
        let a = account()
        let b = account(user: "second")
        let c = account("other")
        let d = account(user: "third")
        NotificationStub.handler.withLock {
            $0 = { request in
                if request.path.hasSuffix("/myself") {
                    if request.host == "office.notice-test.invalid", request.authorization == "Bearer first" {
                        return .init(body: #"{"name":"author","displayName":"Alex"}"#)
                    }
                    return .init(body: #"{"name":"watcher","displayName":"Alex"}"#)
                }
                guard request.wantsComments else { return .search() }
                let posted = comment(20, by: #"{"name":"author","displayName":"Alex"}"#, at: 33, body: #""Reply""#)
                return .search([request.issue("QA-14", comments: commentPage([posted]))])
            }
        }
        for account in [a, b, c, d] {
            let first = await poll(account, at: 0)
            XCTAssertTrue(first.isEmpty)
        }
        let own = await poll(a, at: 180)
        XCTAssertTrue(own.isEmpty)
        let otherActor = await poll(b, at: 180)
        let independentSite = await poll(c, at: 180)
        let sameSite = await poll(d, at: 180)
        XCTAssertEqual(otherActor.map(\.body), ["Reply"])
        XCTAssertEqual(otherActor.map(\.target), [IssueTarget(accountID: b.id, key: "QA-14")])
        XCTAssertEqual(
            otherActor.map { $0.url.absoluteString }, ["http://office.notice-test.invalid:8080/jira/browse/QA-14"])
        XCTAssertEqual(independentSite.map(\.target), [IssueTarget(accountID: c.id, key: "QA-14")])
        XCTAssertEqual(independentSite.map { $0.url.host() }, ["other.notice-test.invalid"])
        XCTAssertTrue(sameSite.isEmpty)
    }

    func testSigningOutDuringDeliveryDropsOldRepliesAndRechecksIdentityOnNewSite() async {
        let a = account()
        var moved = account("new")
        moved.id = a.id
        NotificationStub.handler.withLock {
            $0 = { request in
                if request.path.hasSuffix("/myself") {
                    let user = request.host == "office.notice-test.invalid" ? "visitor" : "author"
                    return .init(body: #"{"name":"\#(user)","displayName":"Alex"}"#)
                }
                guard request.wantsComments else { return .search() }
                let author = #"{"name":"author","displayName":"Alex"}"#
                let first = comment(1, by: author, at: 20, body: #""First""#)
                let second = comment(2, by: author, at: 25, body: #""Second""#)
                return .search([request.issue("QA-14", comments: commentPage([first, second]))])
            }
        }
        _ = await poll(a, at: 0)
        var delivered: [String] = []
        await notifier.poll(a, at: started.addingTimeInterval(30)) { notice in
            delivered.append(notice.body)
            notifier.reset(a.id)
        }
        XCTAssertEqual(delivered, ["First"])
        notifier.reset(moved.id, signedInAt: started)
        let own = await poll(moved, at: 60)
        XCTAssertTrue(own.isEmpty)
        let identities = NotificationStub.requests.withLock { $0.filter { $0.path.hasSuffix("/myself") } }
        XCTAssertEqual(identities.map(\.host), [a.site.host(), moved.site.host()])
    }

    func testCommentSearchAndThreadPaginationRecoverFromLaterPageFailure() async {
        let a = account()
        let fail = Mutex(true)
        let author = #"{"name":"visitor","displayName":"Visitor"}"#
        let first = comment(10, by: author, at: 10, body: #""First issue""#)
        let old = comment(11, by: author, at: -100, body: #""Before launch""#)
        let new = comment(12, by: author, at: 20, body: #""Second issue""#)
        let older = comment(13, by: author, at: 15, body: #""Another page""#)
        NotificationStub.handler.withLock {
            $0 = { request in
                if request.path.hasSuffix("/myself") { return .init(body: #"{"name":"me","displayName":"Me"}"#) }
                if request.wantsComments {
                    return .search(
                        [
                            request.offset == 0
                                ? request.issue("QA-14", comments: commentPage([first]))
                                : request.issue("QA-15", comments: commentPage([old], total: 3))
                        ], total: 2)
                }
                if request.path.hasSuffix("/QA-15/comment") {
                    guard request.query("orderBy") == "-created" else { return .init(status: 400, body: "{}") }
                    if request.offset == 0 { return .init(body: commentPage([new], total: 3)) }
                    if fail.withLock({ $0 }) { return .init(status: 500, body: "{}") }
                    return .init(body: commentPage([older, old], total: 3))
                }
                return .search()
            }
        }
        _ = await poll(a, at: 0)
        let firstPass = await poll(a, at: 180)
        XCTAssertEqual(firstPass.map(\.body), ["First issue"])
        fail.withLock { $0 = false }
        let secondPass = await poll(a, at: 360)
        XCTAssertEqual(secondPass.map(\.body), ["Second issue", "Another page"])
        let requests = NotificationStub.requests.withLock { $0 }
        XCTAssertEqual(requests.filter(\.wantsComments).map(\.offset), [0, 1, 0, 1])
        XCTAssertEqual(requests.filter { $0.path.hasSuffix("/QA-15/comment") }.map(\.offset), [0, 1, 0, 1])
        XCTAssertTrue(requests.filter(\.wantsComments).allSatisfy { $0.jql.contains("watcher = currentUser()") })
    }

    func testHistoryFiltersEachActorAndDeliversDistinctEventsWithTheSameDestination() async {
        let a = account()
        let next = Mutex(false)
        let selfUser = #"{"name":"me","key":"JIRAUSER101","displayName":"Alex"}"#
        let otherUser = #"{"name":"other","key":"JIRAUSER102","displayName":"Alex"}"#
        let done = #"{"field":"status","from":"open","to":"done","toString":"Done"}"#
        let opened = #"{"field":"status","from":"done","to":"open","toString":"Open"}"#
        let assignment = #"{"field":"assignee","from":"JIRAUSER102","to":"JIRAUSER101","toString":"Alex"}"#
        let unrelatedAssignment = #"{"field":"assignee","from":"JIRAUSER101","to":"JIRAUSER102","toString":"Alex"}"#
        let change: @Sendable (Int, Int, String, [String]) -> String = { id, time, author, fields in
            #"{"id":"\#(id)","created":"\#(date(time))","author":\#(author),"items":[\#(fields.joined(separator: ","))]}"#
        }
        NotificationStub.handler.withLock {
            $0 = { request in
                if request.path.hasSuffix("/myself") { return .init(body: selfUser) }
                if request.path.hasSuffix("/search"), !request.wantsComments {
                    return .search([request.issue("QA-14", updated: next.withLock { $0 } ? 200 : 80)])
                }
                if request.query("expand") == "changelog" {
                    var changes = [
                        change(1, -3, otherUser, [done, assignment]), change(2, 20, otherUser, [done, assignment]),
                        change(3, 30, otherUser, [unrelatedAssignment]), change(4, 40, selfUser, [opened, assignment]),
                    ]
                    if next.withLock({ $0 }) { changes += [change(5, 200, otherUser, [done, assignment])] }
                    return .init(body: #"{"changelog":{"histories":[\#(changes.joined(separator: ","))]}}"#)
                }
                return .search()
            }
        }
        _ = await poll(a, at: 0)
        let first = await poll(a, at: 160)
        let titles = ["QA-14 is assigned to you", "QA-14 is now Done"]
        XCTAssertEqual(first.map(\.title), titles)
        next.withLock { $0 = true }
        let later = await poll(a, at: 220)
        XCTAssertEqual(later.map(\.title), titles)
        let overlap = await poll(a, at: 240)
        XCTAssertTrue(overlap.isEmpty)
        let requests = NotificationStub.requests.withLock { $0 }
        XCTAssertEqual(requests.filter { $0.query("expand") == "changelog" }.count, 3)
        XCTAssertTrue(requests.allSatisfy { !$0.jql.contains("CHANGED BY") })
    }

    func testServerHistoryIncludesTheFirstPartialMinuteButNotChangesBeforeSignIn() async {
        let a = account()
        let author = #"{"name":"other","displayName":"Alex"}"#
        let items = #"[{"field":"assignee","to":"me"},{"field":"status","toString":"Done"}]"#
        let history = [49, 54].map { time in
            #"{"id":"\#(time)","created":"\#(date(time))","author":\#(author),"items":\#(items)}"#
        }.joined(separator: ",")
        NotificationStub.handler.withLock {
            $0 = { request in
                if request.path.hasSuffix("/myself") { return .init(body: #"{"name":"me","displayName":"Me"}"#) }
                if request.query("expand") == "changelog" {
                    return .init(body: #"{"changelog":{"histories":[\#(history)]}}"#)
                }
                // At 01:36 Data Center omits a 00:54 change from CHANGED AFTER -1m.
                guard request.jql.contains("CHANGED"), !request.jql.contains("AFTER -1m") else { return .search() }
                return .search([request.issue("QA-14")])
            }
        }
        notifier.reset(a.id, signedInAt: started.addingTimeInterval(50))
        let first = await poll(a, at: 96)
        XCTAssertEqual(first.map(\.title), ["QA-14 is assigned to you", "QA-14 is now Done"])
        let repeatPass = await poll(a, at: 100)
        XCTAssertTrue(repeatPass.isEmpty)
    }

    func testLateIndexedCloudReplyUsesActorAndCreationTime() async {
        let a = account()
        let indexed = Mutex(false)
        let viewer = #"{"accountId":"viewer-id","displayName":"Alex"}"#
        let caller = #"{"accountId":"caller-id","displayName":"Alex"}"#
        let text =
            #"{"type":"doc","version":1,"content":[{"type":"paragraph","content":[{"type":"text","text":"Cloud reply"}]}]}"#
        NotificationStub.handler.withLock {
            $0 = { request in
                if request.path.hasSuffix("/myself") { return .init(body: viewer) }
                guard indexed.withLock({ $0 }) else { return .search() }
                if request.wantsComments {
                    let own = comment(1, by: viewer, at: 160, body: text)
                    return .search([request.issue("QA-14", comments: commentPage([own], total: 2))])
                }
                if request.path.hasSuffix("/comment") {
                    let own = comment(1, by: viewer, at: 160, body: text)
                    let flat = comment(2, by: caller, at: 165, body: text)
                    let reply = #"{"parentId":1,"# + flat.dropFirst()
                    return .init(body: commentPage([reply, own]))
                }
                return .search()
            }
        }
        _ = await poll(a, at: 0)
        let hidden = await poll(a, at: 180)
        XCTAssertTrue(hidden.isEmpty)
        indexed.withLock { $0 = true }
        let delivered = await poll(a, at: 360)
        XCTAssertEqual(delivered.map(\.body), ["Cloud reply"])
        let duplicated = await poll(a, at: 380)
        XCTAssertTrue(duplicated.isEmpty)
    }
}
