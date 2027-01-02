import SwiftUI
import Synchronization
import XCTest

@testable import Conductor

/// Answers every request to *.quota-test.atlassian.net and to the Jira Server quota-test.invalid as its host is set to:
/// with a status and headers, or as a site that does not answer for nil. Set to nothing, all is well and nearly empty.
private final class QuotaStub: StubProtocol {
    typealias Reply = (status: Int, headers: [String: String])?
    struct Site {
        /// Given one each, then `rest`.
        var next: [Reply] = []
        var rest: Reply = (200, [:])
        var asked: [String] = []
    }
    static let sites = Mutex<[String: Site]>([:])

    static func set(_ account: Account, next: [Reply] = [], _ rest: Reply = (200, [:])) {
        sites.withLock { $0[account.site.host()!] = Site(next: next, rest: rest) }
    }
    static func asked(_ account: Account) -> [String] { sites.withLock { $0[account.site.host()!]?.asked ?? [] } }

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host()?.contains("quota-test.") == true
    }
    override func startLoading() {
        let end = request.url!.lastPathComponent
        let reply = Self.sites.withLock { sites -> Reply in
            let host = request.url!.host()!
            sites[host, default: Site()].asked.append("\(request.httpMethod!) \(end)")
            return sites[host]!.next.isEmpty ? sites[host]!.rest : sites[host]!.next.removeFirst()
        }
        guard let reply else {
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
            return
        }
        let body =
            switch end {
            case "myself": #"{"accountId":"me","displayName":"Me"}"#
            case "jql": #"{"issues":[],"isLast":true}"#
            case "approximate-count": #"{"count":0}"#
            case "search": #"{"values":[],"isLast":true}"#
            case "comment": #"{"comments":[],"total":0}"#
            case "autocompletedata": #"{"visibleFieldNames":[],"visibleFunctionNames":[]}"#
            default: "[]"
            }
        answer(reply.status == 200 ? body : "{}", status: reply.status, headers: reply.headers)
    }
}

/// Jira Cloud's used-up quota (CON-459), told apart from a burst, an outage and a rejected sign-in by the headers
/// Atlassian documents. Nothing here reaches a real site.
@MainActor final class QuotaTests: XCTestCase {
    private let work = Account(site: URL(string: "https://work.quota-test.atlassian.net")!, email: "a@b.c", token: "t")
    private let home = Account(site: URL(string: "https://home.quota-test.atlassian.net")!, email: "a@b.c", token: "t")
    private let server = Account(site: URL(string: "https://quota-test.invalid")!, email: "", token: "t")
    private var said: [String] = []
    private var sink: ((String) -> Void)?

    private static let burst = ["RateLimit-Reason": "jira-burst-based", "Retry-After": "0"]
    private static func quota(_ more: [String: String] = [:], pool: String = "global") -> QuotaStub.Reply {
        (429, more.merging(["RateLimit-Reason": "jira-quota-\(pool)-based"]) { a, _ in a })
    }
    /// Half an hour on, to the second, as Jira writes it.
    private let reset = Date(timeIntervalSince1970: (Date.now.timeIntervalSince1970 + 1800).rounded())
    private var timed: QuotaStub.Reply {
        Self.quota(["Retry-After": "1800", "X-RateLimit-Reset": reset.formatted(.iso8601)])
    }

    override func setUp() async throws {
        QuotaStub.sites.withLock { $0 = [:] }
        URLProtocol.registerClass(QuotaStub.self)
        sink = Speech.sink
        Speech.sink = { [unowned self] in said.append($0) }
        // Sites that other tests left offline would hold these ones' recovery.
        for host in Connectivity.shared.offlineHosts { Connectivity.shared.reportSuccess(host: host) }
    }
    override func tearDown() async throws {
        if let sink { Speech.sink = sink }
        URLProtocol.unregisterClass(QuotaStub.self)
        for a in [work, home, server] {
            Quota.shared.resume(a.id)
            Connectivity.shared.reportSuccess(host: a.site.host()!)
            Outbox.shared.forget(account: a.id)
            Drafts.shared.forget(account: a.id)
        }
    }

    /// Asks as a page does, and returns what it failed with.
    private func ask(_ account: Account) async -> (any Error)? {
        do { _ = try await JiraClient(account: account).myself() } catch { return error }
        return nil
    }

    // MARK: What counts

    func testAUsedUpQuotaPausesItsOwnAccountUntilTheTimeGiven() async throws {
        QuotaStub.set(work, timed)
        let error = await ask(work)
        XCTAssertEqual(error?.isQuota, true)
        XCTAssertEqual(error?.localizedDescription, "Conductor has used up its Jira Cloud request quota.")
        XCTAssertEqual(Quota.shared.pauses[work.id], .init(resumes: reset))
        XCTAssertTrue(Quota.shared.holds(work.id))
        XCTAssertEqual(QuotaStub.asked(work), ["GET myself"], "half an hour is not waited out in place")

        let other = await ask(home)
        XCTAssertNil(other)
        XCTAssertNil(Quota.shared.pauses[home.id])
        XCTAssertFalse(Quota.shared.holds(home.id))

        // Neither offline nor signed out.
        XCTAssertFalse(Connectivity.shared.offlineHosts.contains(work.site.host()!))
        XCTAssertEqual(error?.isRejectedSignIn, false)
        let state = AccountState(account: work)
        state.error = error
        XCTAssertNil(state.mark)
    }

    func testAQuotaWithoutATimeSaysNone() async throws {
        QuotaStub.set(work, Self.quota(pool: "tenant"))
        do {
            try await JiraClient(account: work).editIssue("QA-1", fields: [:])
            XCTFail("The write passed")
        } catch { XCTAssertTrue(error.isQuota) }
        XCTAssertEqual(QuotaStub.asked(work), ["PUT QA-1"])
        XCTAssertEqual(Quota.shared.pauses[work.id], .init(resumes: nil))
        XCTAssertTrue(Quota.shared.holds(work.id), "nor is Jira asked every 20 seconds")

        // A refusal that leaves the time out does not take back the one another gave.
        Quota.shared.refused(work.id, until: reset)
        Quota.shared.refused(work.id, until: nil)
        XCTAssertEqual(Quota.shared.pauses[work.id], .init(resumes: reset))
    }

    func testABurstAnOutageAndARejectedTokenAreNoQuota() async throws {
        QuotaStub.set(work, next: [(429, Self.burst)])
        var error = await ask(work)
        XCTAssertNil(error)
        XCTAssertEqual(QuotaStub.asked(work).count, 2, "sent once more, as ever")

        let refusals: [QuotaStub.Reply] = [
            (429, Self.burst), (429, ["Retry-After": "60"]),
            (429, ["RateLimit-Reason": "jira-per-issue-on-write", "Retry-After": "0"]), (503, ["Retry-After": "0"]),
            (401, [:]), nil,
        ]
        for refusal in refusals {
            QuotaStub.set(work, refusal)
            error = await ask(work)
            XCTAssertEqual(error?.isQuota, false, "\(String(describing: refusal))")
            XCTAssertEqual(error?.isRejectedSignIn, refusal?.status == 401)
            XCTAssertEqual(Connectivity.shared.offlineHosts.contains(work.site.host()!), refusal == nil)
            XCTAssertTrue(Quota.shared.pauses.isEmpty, "\(String(describing: refusal))")
        }
    }

    func testAServerHasNoQuota() async {
        QuotaStub.set(server, timed)
        let error = await ask(server)
        XCTAssertEqual(error?.isQuota, false)
        XCTAssertNil(Quota.shared.pauses[server.id])
    }

    func testTheTimeComesFromJirasHeaders() throws {
        let now = try Date("2027-01-02T14:29:13Z", strategy: .iso8601)
        func resumes(_ headers: [String: String]) -> String? {
            let response = HTTPURLResponse(
                url: work.site, statusCode: 429, httpVersion: nil, headerFields: headers)
            return Quota.resumes(response, now: now)?.formatted(.iso8601)
        }
        let reset = "2027-01-02T15:00:00Z"
        XCTAssertEqual(resumes(["X-RateLimit-Reset": reset, "Retry-After": "1847"]), reset)
        XCTAssertEqual(resumes(["Retry-After": "1847"]), reset)
        XCTAssertEqual(resumes(["Retry-After": "1848"]), "2027-01-02T15:01:00Z", "never earlier than Jira asks")
        // This Mac's clock is a day off, or the time is no time: the wait alone counts.
        for bad in ["2027-01-01T15:00:00Z", "2027-01-03T15:00:00Z", "soon"] {
            XCTAssertEqual(resumes(["X-RateLimit-Reset": bad, "Retry-After": "1847"]), reset)
            XCTAssertNil(resumes(["X-RateLimit-Reset": bad]))
        }
        for bad in ["0", "-5", "inf", "99999999999999"] { XCTAssertNil(resumes(["Retry-After": bad]), bad) }
        XCTAssertNil(resumes([:]))
    }

    // MARK: Recovery

    func testTheNextAnswerEndsThePause() async {
        QuotaStub.set(work, next: [timed])
        let before = ContinuousClock.now
        _ = await ask(work)
        await Quota.shared.answered(work.id, sent: before)
        XCTAssertNotNil(Quota.shared.pauses[work.id], "an answer to a request from before the refusal")
        let error = await ask(work)
        XCTAssertNil(error)
        XCTAssertNil(Quota.shared.pauses[work.id])
        XCTAssertFalse(Quota.shared.holds(work.id))
    }

    /// Two refusals are one pause and one announcement. Nothing automatic asks until the time is past; then the retry
    /// loop's own round finds Jira back, and everything reloads once.
    func testAutomaticRequestsWaitForTheTimeAndThenFindJiraBack() async throws {
        let session = Session(accounts: [work, home])
        defer { for a in [work, home] { session.remove(a) } }
        await session.restore()
        let state = try XCTUnwrap(session.state(work.id))
        await waitFor("the catch-up of the launch is not over") {
            [work, home].allSatisfy { QuotaStub.asked($0).contains("GET issueLinkType") }
                && session.states.allSatisfy { $0.warmProgress == nil }
        }
        said = []
        QuotaStub.set(work, timed)
        for _ in 0..<2 { _ = await ask(work) }
        XCTAssertEqual(said.count, 1, "\(said)")
        XCTAssertEqual(said.first?.hasPrefix("Updates for \(work.label) are paused until"), true, "\(said)")

        QuotaStub.set(work)
        QuotaStub.set(home)
        let all = WindowRefresh.Scope(oauth: true, other: true)
        XCTAssertFalse(all.includes(work))
        XCTAssertTrue(all.includes(home))
        func due(_ a: Account) -> Bool {
            Notifier.shared.due(a, at: .distantFuture, setting: 0, background: false, returning: false)
        }
        XCTAssertFalse(due(work))
        XCTAssertTrue(due(home))
        await session.reconnect(automatic: true)
        await state.fetchDetails(["QA-1"])
        await state.prefetchLists()
        await state.warm()
        XCTAssertEqual(QuotaStub.asked(work), [])
        XCTAssertEqual(session.reloadTick, 0)
        XCTAssertNotNil(Quota.shared.pauses[work.id])

        // The time is past.
        said = []
        Quota.shared.refused(work.id, until: .now + 0.05)
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertTrue(all.includes(work))
        XCTAssertTrue(due(work))
        await session.reconnect(automatic: true)
        XCTAssertNil(Quota.shared.pauses[work.id])
        XCTAssertEqual(session.reloadTick, 1)
        XCTAssertEqual(said.count { $0.hasSuffix("have resumed.") }, 1)
        await waitFor("the pass the quota cut short does not go on") { QuotaStub.asked(work).contains("GET field") }
        XCTAssertTrue(QuotaStub.asked(home).isEmpty, "the other account is left alone")
    }

    /// CON-552: a token refused as the pause ends is not asked for again every 20 s either.
    func testATokenRefusedOnceTheTimeIsPastIsNotTriedAgain() async throws {
        let session = Session(accounts: [work])
        defer { session.remove(work) }
        await session.restore()
        let state = try XCTUnwrap(session.state(work.id))
        await waitFor("the catch-up of the launch is not over") {
            QuotaStub.asked(self.work).contains("GET issueLinkType") && state.warmProgress == nil
        }
        Quota.shared.refused(work.id, until: .now + 0.05)
        try await Task.sleep(for: .milliseconds(60))
        QuotaStub.set(work, (401, [:]))
        for _ in 0..<2 {
            await session.reconnect(automatic: true)
            XCTAssertEqual(QuotaStub.asked(work).count { $0 == "GET myself" }, 1)
            XCTAssertEqual(state.mark?.isRejectedSignIn, true)
        }
        QuotaStub.set(work)
        await session.reconnect()  // Retry
        await waitFor { state.mark == nil && Quota.shared.pauses[self.work.id] == nil }
    }

    /// Refresh, or opening a list, asks all the same. A refusal leaves the rows and shows no alert.
    func testARefreshByTheUserGoesOutAndKeepsTheRows() async throws {
        QuotaStub.set(work, timed)
        let state = AccountState(account: work)
        let issue = try JSONDecoder().decode(Issue.self, from: Data(issueJSON().utf8))
        var filters = Smart.assigned.filters(account: work.id)
        filters.text = ""
        state.lists["list-" + DiskCache.hash(filters.jql)] = [issue]
        _ = await ask(work)
        let asked = QuotaStub.asked(work).count
        let store = IssueListStore()
        await store.load(filters, accounts: [state], refresh: 1)
        XCTAssertGreaterThan(QuotaStub.asked(work).count, asked)
        XCTAssertEqual(store.rows.map(\.issue.key), ["QA-1"])
        XCTAssertNil(store.error)
        XCTAssertNil(state.mark)
    }

    /// At launch the cached account keeps its place, and one without a cache is not called offline.
    func testALaunchOutOfQuotaIsNoOutage() async throws {
        QuotaStub.set(work, timed)
        let session = Session(accounts: [work])
        defer { session.remove(work) }
        await session.restore()
        XCTAssertEqual(session.unreachable[work.id]?.isQuota, true)
        XCTAssertFalse(Connectivity.shared.isOffline)
        QuotaStub.set(work)
        await session.reconnect(automatic: true)
        XCTAssertNil(session.state(work.id), "held until the time")
        // The launch check's other requests, cancelled with it, may still trickle in.
        XCTAssertFalse(QuotaStub.asked(work).contains("GET myself"))
        await session.reconnect()  // Retry
        XCTAssertNotNil(session.state(work.id))
        XCTAssertNil(session.unreachable[work.id])
        XCTAssertNil(Quota.shared.pauses[work.id])
    }

    // MARK: Writes

    func testACommentRefusedForTheQuotaWaitsInTheOutbox() async throws {
        QuotaStub.set(work, timed)
        let session = Session(accounts: [work])
        let state = AccountState(account: work)
        state.me = try JSONDecoder().decode(
            JiraUser.self, from: Data(#"{"accountId":"me","displayName":"Me"}"#.utf8))
        session.attach(state)
        let target = IssueTarget(accountID: work.id, key: "QA-1")
        Drafts.shared.send(target, text: "Typed for a while", mentions: [:])
        do {
            _ = try await state.client.addComment("QA-1", body: .document(markdown: "Typed for a while"), parentId: nil)
            XCTFail("The comment passed")
        } catch {
            Drafts.shared.failedMessage(target, root: nil, issue: nil, error: error, session: session)
            Drafts.shared.sent(target, ok: false)
        }
        func item() -> OutboxItem? { Outbox.shared.items.first { $0.accountID == work.id } }
        let kept = try XCTUnwrap(item())
        XCTAssertEqual(kept.delivery, .notSent(JiraError.quotaReason))
        guard case .message("QA-1", nil, let message) = kept.content else { return XCTFail("\(kept.content)") }
        XCTAssertEqual(message.text, "Typed for a while")

        // Retry before the quota is back keeps it as it was.
        Outbox.shared.retry(kept, session: session)
        XCTAssertEqual(item()?.delivery, .sending)
        await waitFor { item()?.delivery != .sending }
        XCTAssertEqual(item()?.delivery, .notSent(JiraError.quotaReason))
        XCTAssertEqual(QuotaStub.asked(work).filter { $0.hasPrefix("POST") }.count, 1)
    }

    // MARK: The banner

    func testTheBannerSaysWhatIsKnown() throws {
        let now = Date.now
        let soon = now + 600
        let time = soon.formatted(date: .omitted, time: .shortened)
        let why = "Conductor has used up its Jira Cloud request quota. What you see may be out of date."
        func text(_ resumes: Date?, _ unsent: Int) -> String {
            QuotaBanner.text("Work", resumes: resumes, unsent: unsent, now: now)
        }
        XCTAssertEqual(text(soon, 0), "Updates for Work are paused until \(time). \(why)")
        XCTAssertEqual(text(nil, 0), "Updates for Work are paused. \(why)")
        XCTAssertEqual(text(now - 1, 0), "Updates for Work are paused. \(why)")
        XCTAssertEqual(text(nil, 1), "Updates for Work are paused. \(why) 1 item is waiting in the Outbox.")
        XCTAssertEqual(
            text(soon, 3), "Updates for Work are paused until \(time). \(why) 3 items are waiting in the Outbox.")
        // Two accounts of one name go by their sites.
        let session = Session(accounts: [work, home])
        session.attach(AccountState(account: work))
        XCTAssertEqual(session.distinctName(work), "B")
        session.attach(AccountState(account: home))
        XCTAssertEqual(session.distinctName(work), work.label)
    }

    /// The Outbox itself shows what waits: its strip leaves that out, and has no button to where the user is (CON-538).
    func testTheOutboxHasNoButtonToItself() async throws {
        let session = Session(accounts: [work])
        Quota.shared.refused(work.id, until: nil)
        Outbox.shared.add(
            OutboxItem(
                accountID: work.id,
                content: .message(key: "QA-1", root: nil, message: .init(text: "Waits", mentions: [:])),
                delivery: .notSent(JiraError.quotaReason)))
        func labels(_ element: AnyObject) -> [String] {
            [element.accessibilityLabel?()].compactMap { $0 }
                + (element.accessibilityChildren?() ?? []).flatMap { labels($0 as AnyObject) }
        }
        for inOutbox in [false, true] {
            let strip = SpokenWindow(
                VStack {
                    QuotaBanners(inOutbox: inOutbox) { _ in true }
                    Button("Below the strip") {}
                }
                .environment(session).frame(width: 900))
            defer { strip.close() }
            let root = try XCTUnwrap(strip.window.contentView)
            await waitFor("nothing shows") { labels(root).contains("Below the strip") }
            XCTAssertEqual(labels(root).contains("Open Outbox"), !inOutbox, "\(labels(root))")
        }
    }

    /// One strip for each account the window shows, none for the rest, gone with the pause.
    func testOnlyTheWindowsOwnAccountsHaveABanner() {
        let session = Session(accounts: [work, home])
        func height(_ shows: @escaping (UUID) -> Bool) -> CGFloat {
            let host = NSHostingView(rootView: QuotaBanners(shows: shows).environment(session).frame(width: 900))
            return host.fittingSize.height
        }
        XCTAssertEqual(height { _ in true }, 0)
        Quota.shared.refused(work.id, until: reset)
        Quota.shared.refused(work.id, until: nil)
        let one = height { _ in true }
        XCTAssertGreaterThan(one, 20)
        XCTAssertEqual(height { [work] in $0 == work.id }, one)
        XCTAssertEqual(height { [home] in $0 == home.id }, 0)
        Quota.shared.refused(home.id, until: reset)
        XCTAssertEqual(height { _ in true }, one * 2)
        for a in [work, home] { Quota.shared.resume(a.id) }
        XCTAssertEqual(height { _ in true }, 0)
    }
}
