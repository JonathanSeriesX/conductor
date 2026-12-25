import SwiftUI
import Synchronization
import XCTest

@testable import Conductor

/// Answers the board endpoints of race.atlassian.net, and of the Jira Server race.invalid, from memory, board N's
/// configuration after N tenths of a second, so a test decides which of two picks answers first. A board's issues are
/// R-1, R-2 and R-3 of status 1, board 4's R-1 to R-250; a rank is kept as sent, and a rank of R-3 refused. Board 2
/// draws them against their rank; board 3 has a subtask of a later rank second, as Server lists it under its parent.
final class BoardStub: URLProtocol {
    /// Each rank asked for: its method, path and body.
    static let ranks = Mutex<[String]>([])
    /// Each page of cards asked for: its path, and its query but for the fields.
    static let pages = Mutex<[String]>([])

    override class func canInit(with request: URLRequest) -> Bool {
        ["race.atlassian.net", "race.invalid"].contains(request.url?.host())
    }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let url = request.url!
        let parts = url.pathComponents
        let id = parts.firstIndex(of: "board").flatMap { Int(parts[$0 + 1]) } ?? 0
        var status = 200
        let body: String
        switch parts.last {
        case "rank":
            // The loading system hands the body over as a stream.
            let stream = request.httpBodyStream!
            stream.open()
            var bytes = [UInt8](repeating: 0, count: 4096)
            let sent = try! JSONDecoder().decode(
                [String: JSONValue].self, from: Data(bytes[..<stream.read(&bytes, maxLength: 4096)]))
            Self.ranks.withLock { $0.append("\(request.httpMethod!) \(url.path()) \(sent.sorted { $0.key < $1.key })") }
            let refused = sent["issues"] == .array([.string("R-3")])
            status = refused ? 207 : 204
            body = refused ? #"{"entries":[{"issueId":3,"status":403,"errors":["No ranking for you."]}]}"# : ""
        case "configuration":
            body =
                #"{"type":"kanban","columnConfig":{"columns":[{"name":"Board \#(id)","statuses":[{"id":"1"}]}]},"ranking":{"rankCustomFieldId":7}}"#
        case "quickfilter": body = #"{"values":[]}"#
        case "issue":
            // Cloud pages by token, 120 cards at most here whatever is asked, and no longer answers under /agile/;
            // Server pages by offset and counts.
            let cloud = url.host() == "race.atlassian.net"
            let query = URLComponents(url: url, resolvingAgainstBaseURL: false)!.queryItems!.filter {
                $0.name != "fields"
            }
            func value(_ name: String) -> String? { query.first { $0.name == name }?.value }
            Self.pages.withLock {
                $0.append("\(url.path()) " + query.map { "\($0.name)=\($0.value!)" }.sorted().joined(separator: "&"))
            }
            if cloud == (parts[2] == "agile") { status = 410 }
            let total = id == 4 ? 250 : 3
            let start = Int(value(cloud ? "nextPageToken" : "startAt")?.dropFirst(cloud ? 1 : 0) ?? "0")!
            let end = min(total, start + min(Int(value("maxResults")!)!, 120))
            let paging =
                cloud
                ? end < total ? #""isLast":false,"nextPageToken":"t\#(end)""# : #""isLast":true"#
                : #""total":\#(total),"startAt":\#(start),"maxResults":100"#
            let cards = (start + 1..<end + 1).map {
                #"{"id":"\#($0)","key":"R-\#($0)","fields":{"summary":"s","status":{"id":"1","name":"To Do","statusCategory":{"key":"new","name":"To Do"}},"issuetype":{"id":"1","name":"Task","subtask":\#(id == 3 && $0 == 2)},"customfield_7":"0|i\#(id == 2 ? 9 - $0 : id == 3 && $0 == 2 ? 9 : $0):"}}"#
            }
            body = #"{"issues":[\#(cards.joined(separator: ","))],\#(paging)}"#
        default:
            status = 404
            body = "{}"
        }
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!
        nonisolated(unsafe) let me = self
        DispatchQueue.global().asyncAfter(deadline: .now() + (parts.last == "configuration" ? Double(id) / 10 : 0)) {
            me.client?.urlProtocol(me, didReceive: response, cacheStoragePolicy: .notAllowed)
            me.client?.urlProtocol(me, didLoad: Data(body.utf8))
            me.client?.urlProtocolDidFinishLoading(me)
        }
    }
}

final class MetaRaceTests: XCTestCase {
    private let client = JiraClient(
        account: Account(site: URL(string: "https://race.atlassian.net")!, email: "e", token: "t"))

    override func setUp() { URLProtocol.registerClass(BoardStub.self) }
    override func tearDown() { URLProtocol.unregisterClass(BoardStub.self) }

    @MainActor func testRetryAfterAccountRemovalCannotSignItInOrRestoreItsError() async {
        let session = Session()
        let removed = client.account
        // A retry scheduled from the sidebar can start after Remove Account has run.
        XCTAssertFalse(session.accounts.contains { $0.id == removed.id })
        await session.retry(removed)
        XCTAssertNil(session.unreachable[removed.id])
        XCTAssertNil(session.state(removed.id))
        XCTAssertFalse(session.accounts.contains { $0.id == removed.id })
    }

    /// The list in a window's first frame: the system's own for that window, else the last one shown, else "Open at
    /// launch"; never one of an account that is gone.
    @MainActor func testAWindowOpensOnItsListThenTheLastOneThenTheLaunchList() throws {
        let session = Session()
        let state = AccountState(account: client.account)
        session.attach(state)
        let gone = ListFilters(account: UUID(), project: "GONE")
        let last = ListFilters(account: state.id, project: "QA")
        let own = ListFilters(account: state.id, project: "CON")
        func json(_ f: ListFilters) throws -> String { String(decoding: try JSONEncoder().encode(f), as: UTF8.self) }
        session.lastFilters = nil
        let launch = RootView.opening(session)
        XCTAssertNotNil(launch)
        session.lastFilters = last
        XCTAssertEqual(RootView.opening(session), last)
        XCTAssertEqual(RootView.opening(session, stored: try json(own)), own)
        XCTAssertEqual(RootView.opening(session, stored: try json(gone)), last)
        session.lastFilters = gone
        XCTAssertEqual(RootView.opening(session), launch)
    }

    /// Picks board `first`, then `second` while the first's configuration is still out, as the toolbar menu does.
    @MainActor private func pick(_ first: Int, then second: Int) async -> (
        BoardStore, Task<Void, Never>, Task<Void, Never>
    ) {
        let store = BoardStore()
        store.isLoading = false
        store.board = Board(id: first, name: "\(first)", type: "kanban")
        let a = Task { await store.loadBoard(client) }
        while !store.isLoading { await Task.yield() }
        store.board = Board(id: second, name: "\(second)", type: "kanban")
        let b = Task { await store.loadBoard(client) }
        return (store, a, b)
    }

    @MainActor func testALateAnswerForABoardPickedBeforeDoesNotLand() async {
        let (store, a, b) = await pick(5, then: 1)
        await b.value
        XCTAssertEqual(store.config?.columnConfig.columns.first?.name, "Board 1")
        XCTAssertFalse(store.isLoading)
        await a.value
        XCTAssertEqual(store.config?.columnConfig.columns.first?.name, "Board 1", "board 5's late configuration landed")
        XCTAssertNil(store.error)
    }

    @MainActor func testAnEarlierPickAnsweringFirstLeavesTheSpinnerToTheNewerOne() async {
        let (store, a, b) = await pick(1, then: 5)
        await a.value
        XCTAssertNil(store.config, "board 1's configuration landed under board 5")
        XCTAssertTrue(store.isLoading, "board 1's load cleared the spinner while board 5's was still out")
        await b.value
        XCTAssertEqual(store.config?.columnConfig.columns.first?.name, "Board 5")
        XCTAssertFalse(store.isLoading)
    }

    /// CON-348: Cloud's cards come from the calls that replace the Agile ones it retires, page by page on the last
    /// one's token. A refresh behind cards asks for a large page at once; every page names the issues just written.
    @MainActor func testACloudBoardPagesByToken() async throws {
        let store = BoardStore()
        store.board = Board(id: 4, name: "4", type: "kanban")
        BoardStub.pages.withLock { $0 = [] }
        for _ in 0..<2 {
            await store.loadIssues(client)
            XCTAssertNil(store.error)
            XCTAssertEqual(store.issues.map(\.key), (1...250).map { "R-\($0)" })
            XCTAssertFalse(store.truncated)
        }
        let first = try await client.boardIssues(4, sprint: 8, jql: "a = b", written: ["9"])
        _ = try await client.boardIssues(4, sprint: 8, jql: "a = b", nextPageToken: first.nextPageToken)
        let board = "/rest/software/1.0/board/4"
        XCTAssertEqual(
            BoardStub.pages.withLock { $0 },
            [
                "\(board)/issue maxResults=100",
                "\(board)/issue maxResults=1000&nextPageToken=t100",
                "\(board)/issue maxResults=1000&nextPageToken=t220",
                "\(board)/issue maxResults=1000",
                "\(board)/issue maxResults=1000&nextPageToken=t120",
                "\(board)/issue maxResults=1000&nextPageToken=t240",
                "\(board)/sprint/8/issue jql=a = b&maxResults=100&reconcileIssues=9",
                "\(board)/sprint/8/issue jql=a = b&maxResults=100&nextPageToken=t100&reconcileIssues=9",
            ])
    }

    /// A Server has only the Agile calls, which count: a board's pages after the first go out together by offset and land
    /// in Jira's order, each asked once.
    @MainActor func testAServerBoardPagesByOffset() async {
        let server = JiraClient(account: Account(site: URL(string: "https://race.invalid")!, email: "", token: "t"))
        let store = BoardStore()
        store.board = Board(id: 4, name: "4", type: "kanban")
        BoardStub.pages.withLock { $0 = [] }
        await store.loadIssues(server)
        XCTAssertNil(store.error)
        XCTAssertEqual(store.issues.map(\.key), (1...250).map { "R-\($0)" })
        let path = "/rest/agile/1.0/board/4/issue maxResults=100&startAt="
        XCTAssertEqual(BoardStub.pages.withLock { $0 }.sorted(), ["\(path)0", "\(path)100", "\(path)200"])
    }

    /// CON-298: a card dropped between two others is there at once, is ranked there in Jira and stays there over a
    /// reload from before Jira's board index followed (the stub's order never does); a refused one goes back.
    @MainActor func testACardDroppedInItsColumnIsRankedThereAndStays() async throws {
        let state = AccountState(account: client.account)
        let store = BoardStore()
        store.board = Board(id: 0, name: "0", type: "kanban")
        await store.loadBoard(client)
        let column = try XCTUnwrap(store.columns.first)
        XCTAssertEqual(store.issues.map(\.key), ["R-1", "R-2", "R-3"])
        BoardStub.ranks.withLock { $0 = [] }

        let up = store.rank("R-2", before: true, "R-1", in: column, state: state)
        XCTAssertEqual(store.issues.map(\.key), ["R-2", "R-1", "R-3"])
        await store.loadIssues(client)  // while the rank is on its way
        await up?.value
        await store.loadIssues(client)
        XCTAssertEqual(store.issues.map(\.key), ["R-2", "R-1", "R-3"])
        await store.rank("R-2", before: false, "R-3", in: column, state: state)?.value
        XCTAssertEqual(store.issues.map(\.key), ["R-1", "R-3", "R-2"])
        XCTAssertNil(store.error)

        let refused = store.rank("R-3", before: true, "R-1", in: column, state: state)
        XCTAssertEqual(store.issues.map(\.key), ["R-3", "R-1", "R-2"])
        await refused?.value
        XCTAssertEqual(store.issues.map(\.key), ["R-1", "R-3", "R-2"])
        XCTAssertEqual(store.error, "No ranking for you.")

        func sent(_ key: String, _ side: String, _ other: String) -> String {
            let body: [String: JSONValue] = ["issues": .array([.string(key)]), side: .string(other)]
            return "PUT /rest/agile/1.0/issue/rank \(body.sorted { $0.key < $1.key })"
        }
        XCTAssertEqual(
            BoardStub.ranks.withLock { $0 },
            [
                sent("R-2", "rankBeforeIssue", "R-1"), sent("R-2", "rankAfterIssue", "R-3"),
                sent("R-3", "rankBeforeIssue", "R-1"),
            ])
    }

    /// CON-298 on Server: a subtask under its parent does not make a board one in another order.
    @MainActor func testABoardWithSubtasksUnderTheirParentsIsRanked() async throws {
        for (board, ranked) in [(0, true), (2, false), (3, true)] {
            let answer = try await client.isRanked(board: board)
            XCTAssertEqual(answer, ranked, "board \(board)")
        }
    }

    /// A card whose move Jira refused is not in the column it was dropped on, and a board sorted by something else
    /// than Rank has no place for it: nothing is ranked, the order returns.
    @MainActor func testNothingIsRankedAfterARefusedMoveOrOnABoardInAnotherOrder() async throws {
        for (board, status) in [(0, "3"), (2, "1")] {
            try await dropWithoutARank(board: board, status: status)
        }
    }

    @MainActor private func dropWithoutARank(board: Int, status: String) async throws {
        let store = BoardStore()
        store.board = Board(id: board, name: "\(board)", type: "kanban")
        await store.loadIssues(client)
        BoardStub.ranks.withLock { $0 = [] }
        let other = BoardConfiguration.Column(name: "Drop", statuses: [.init(id: status)], min: nil, max: nil)
        await store.rank(
            "R-3", before: true, "R-1", in: other, state: AccountState(account: client.account))?.value
        XCTAssertEqual(store.issues.map(\.key), ["R-1", "R-2", "R-3"])
        XCTAssertEqual(BoardStub.ranks.withLock { $0 }, [])
        XCTAssertNil(store.error)
    }
}

/// Answers every request to writes.atlassian.net as a Mac with no network would: a page that moves to another issue
/// shows what memory holds and nothing Jira says.
final class OfflineWriteStub: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { request.url?.host() == "writes.atlassian.net" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() { client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet)) }
}

/// Holds a write's request until the test lets it answer.
actor WriteGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { waiters.append($0) }
    }
    func open() {
        isOpen = true
        waiters.forEach { $0.resume() }
        waiters = []
    }
}

actor WriteLog {
    private(set) var entries: [String] = []
    func add(_ entry: String) { entries.append(entry) }
}

/// The optimistic write queue (CON-330) under rapid presses, ↓ and ↑ between issues, failures and two windows on one
/// issue. Writes go through `IssueDetailStore.perform` as the page's `set` sends them; Jira is `OfflineWriteStub`.
final class WriteQueueRaceTests: XCTestCase {
    override func setUp() { URLProtocol.registerClass(OfflineWriteStub.self) }
    override func tearDown() { URLProtocol.unregisterClass(OfflineWriteStub.self) }

    private let me = try! JSONDecoder().decode(
        JiraUser.self, from: Data(#"{"accountId":"me","displayName":"Me"}"#.utf8))

    @MainActor private func account() -> AccountState {
        AccountState(account: Account(site: URL(string: "https://writes.atlassian.net")!, email: "e", token: "t"))
    }

    /// A whole page (its thread loaded), so leaving it keeps it among the recent pages as `load` does.
    @MainActor private func page(_ target: IssueTarget, assignee: JiraUser? = nil) throws -> IssueDetailStore {
        let json =
            #"{"id":"1","key":"\#(target.key)","fields":{"summary":"S","status":{"id":"1","name":"To Do","statusCategory":{"key":"new","name":"To Do"}},"issuetype":{"id":"1","name":"Task"},"comment":{"comments":[],"total":0}}}"#
        var issue = try JSONDecoder().decode(Issue.self, from: Data(json.utf8))
        issue.fields.assignee = assignee
        return IssueDetailStore(
            seed: PageSeed(
                target: target, issue: issue, children: [], related: [:], editMeta: nil, transitions: [], sprints: []))
    }

    /// As `IssueDetailView.set` for the assignee: staged, shown at once, announced to `others` (the same issue in other
    /// windows), and taken back on failure where it still shows.
    @MainActor private func assign(
        _ store: IssueDetailStore, _ state: AccountState, _ user: JiraUser?, others: [IssueDetailStore] = [],
        _ op: @escaping @Sendable () async throws -> Void
    ) throws -> Task<Bool, Never> {
        let target = try XCTUnwrap(store.displayed)
        let finish = state.writes.stage(try XCTUnwrap(store.issue), \.fields.assignee, user)
        store.issue?.fields.assignee = user
        for o in others { o.apply(Session.IssueChange(targets: [target], change: { $0.fields.assignee = user })) }
        return store.perform(
            state, key: target.key,
            finish: { ok in
                guard let rollback = finish(ok) else { return }
                if store.displayed == target, var issue = store.issue {
                    rollback(&issue)
                    store.issue = issue
                }
                for o in others { o.apply(Session.IssueChange(targets: [target], change: rollback)) }
            }, refresh: {}, { _ in try await op() })
    }

    /// I, then ↓ before Jira answers; the assignment fails; ↑ back. The page came back from the recent pages as it was
    /// left, assigned to me, and with no network it stayed so: Jira never had the assignment.
    @MainActor func testAnAssignmentThatFailedWhileThePageWasAwayIsNotShownOnReturn() async throws {
        let state = account()
        let a = IssueTarget(accountID: state.id, key: "WQ-11")
        let b = IssueTarget(accountID: state.id, key: "WQ-12")
        let store = try page(a)
        let gate = WriteGate()
        let write = try assign(store, state, me) {
            await gate.wait()
            throw URLError(.notConnectedToInternet)
        }
        await store.load(state, key: b.key, full: false)
        XCTAssertEqual(store.displayed, b)
        await gate.open()
        let ok = await write.value
        XCTAssertFalse(ok)
        XCTAssertFalse(state.writes.hasEdits(a.key))
        await store.load(state, key: a.key, full: false)
        XCTAssertEqual(store.displayed, a)
        XCTAssertNil(store.issue?.fields.assignee, "the failed assignment came back with the page")
    }

    /// I to unassign, ↓ and ↑ while Jira is still answering: the page comes back unassigned, and stays so once Jira
    /// accepts. A nil value staged must win over the assignee the page was left with.
    @MainActor func testAnUnassignmentStillOutWhenThePageComesBackShowsUnassigned() async throws {
        let state = account()
        let a = IssueTarget(accountID: state.id, key: "WQ-31")
        let b = IssueTarget(accountID: state.id, key: "WQ-32")
        let store = try page(a, assignee: me)
        let gate = WriteGate()
        let write = try assign(store, state, nil) { await gate.wait() }
        await store.load(state, key: b.key, full: false)
        await store.load(state, key: a.key, full: false)
        XCTAssertEqual(store.displayed, a)
        XCTAssertNil(store.issue?.fields.assignee, "the page came back assigned while the unassignment was out")
        await gate.open()
        let ok = await write.value
        XCTAssertTrue(ok)
        XCTAssertNil(store.issue?.fields.assignee)
        XCTAssertFalse(state.writes.hasEdits(a.key))
    }

    /// I in one window, then I in a second window on the same issue, which reads the first's change and unassigns.
    /// The unassignment goes out only after the assignment has answered, whatever order Jira answers in, and both
    /// windows end on the last write Jira accepted.
    @MainActor func testAssignInOneWindowAndUnassignInAnotherSettleOnTheLastSuccess() async throws {
        for (firstOK, secondOK) in [(true, true), (true, false), (false, true), (false, false)] {
            let label = "assign \(firstOK ? "ok" : "fails"), unassign \(secondOK ? "ok" : "fails")"
            let state = account()
            let t = IssueTarget(accountID: state.id, key: "WQ-21")
            let (w1, w2) = (try page(t), try page(t))
            let (g1, g2) = (WriteGate(), WriteGate())
            let log = WriteLog()
            let first = try assign(w1, state, me, others: [w2]) {
                await log.add("assign")
                await g1.wait()
                if !firstOK { throw URLError(.timedOut) }
            }
            XCTAssertEqual(w2.issue?.fields.assignee, me, label)
            let to = IssueActions.isMine(assignee: w2.issue?.fields.assignee?.accountId, me: me.accountId) ? nil : me
            XCTAssertNil(to, "window 2's I read the issue from before window 1's press: \(label)")
            let second = try assign(w2, state, to, others: [w1]) {
                await log.add("unassign")
                await g2.wait()
                if !secondOK { throw URLError(.timedOut) }
            }
            XCTAssertNil(w1.issue?.fields.assignee, label)
            await g2.open()  // the unassignment's answer is ready first; it must still wait its turn
            while await log.entries.isEmpty { await Task.yield() }
            for _ in 0..<50 { await Task.yield() }
            let started = await log.entries
            XCTAssertEqual(started, ["assign"], "both writes were out at once: \(label)")
            await g1.open()
            _ = await (first.value, second.value)
            let ended = await log.entries
            XCTAssertEqual(ended, ["assign", "unassign"], label)
            let expected: JiraUser? = secondOK ? nil : firstOK ? me : nil
            XCTAssertEqual(w1.issue?.fields.assignee, expected, "window 1: \(label)")
            XCTAssertEqual(w2.issue?.fields.assignee, expected, "window 2: \(label)")
            XCTAssertFalse(state.writes.hasEdits(t.key), label)
        }
    }

    /// A comment sent, then ↓ before Jira's receipt; ↑ back: it is on the thread, as Jira's own once that came, and
    /// gone if Jira refused it. With no network nothing but memory can say so.
    @MainActor func testACommentSentBeforeLeavingThePageIsThereOnReturn() async throws {
        for refused in [false, true] {
            let state = account()
            let a = IssueTarget(accountID: state.id, key: refused ? "WQ-43" : "WQ-41")
            let b = IssueTarget(accountID: state.id, key: "WQ-42")
            let store = try page(a)
            let gate = WriteGate()
            let sent = Sent(.document(markdown: "Sent"), parent: nil, author: me, among: [])
            let real = Comment(
                id: "9", author: me, body: .document(markdown: "Sent"), created: .now, updated: .now, parentId: nil)
            // As the page's `change`.
            let (apply, finish) = state.writes.stage(try XCTUnwrap(store.issue), \.thread, sent.draft.id) {
                sent.show(in: &$0)
            }
            if var issue = store.issue {
                apply(&issue)
                store.issue = issue
            }
            let post = store.perform(state, key: a.key, finish: { _ = finish($0) }, refresh: {}) { _ in
                await gate.wait()
                if refused { throw URLError(.notConnectedToInternet) }
                await MainActor.run { sent.receipt = real }
            }
            await store.load(state, key: b.key, full: false)
            await store.load(state, key: a.key, full: false)
            XCTAssertEqual(store.issue?.thread?.map(\.id), [sent.draft.id], "gone while still on its way")
            await store.load(state, key: b.key, full: false)
            await gate.open()
            let ok = await post.value
            XCTAssertEqual(ok, !refused)
            XCTAssertNil(store.issue?.thread, "it landed on another issue's page")
            await store.load(state, key: a.key, full: false)
            XCTAssertEqual(store.displayed, a)
            XCTAssertEqual(store.issue?.thread, refused ? [] : [real])
            XCTAssertEqual(store.issue?.fields.comment?.total, refused ? 0 : 1)
        }
    }
}

/// Takes or refuses a comment posted to bin.atlassian.net, a little later; everything else is not found.
final class BinStub: URLProtocol {
    static let refuses = Mutex(false)
    override class func canInit(with request: URLRequest) -> Bool { request.url?.host() == "bin.atlassian.net" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        let posts = request.httpMethod == "POST" && request.url?.lastPathComponent == "comment"
        let status = !posts ? 404 : Self.refuses.withLock { $0 } ? 403 : 201
        nonisolated(unsafe) let me = self
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.6) {
            me.client?.urlProtocol(
                me,
                didReceive: HTTPURLResponse(
                    url: me.request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!,
                cacheStoragePolicy: .notAllowed)
            me.client?.urlProtocol(me, didLoad: Data(#"{"errorMessages":["No"]}"#.utf8))
            me.client?.urlProtocolDidFinishLoading(me)
        }
    }
}

final class BinRestoreTests: XCTestCase {
    override func setUp() { URLProtocol.registerClass(BinStub.self) }
    override func tearDown() { URLProtocol.unregisterClass(BinStub.self) }

    /// An item restored leaves the list at once and the disk only once Jira has it; refused, it is back in its place.
    /// Emptying the Bin meanwhile takes the others and never that one.
    @MainActor func testARestoredItemIsGoneAtOnceAndBackIfJiraRefusesIt() async throws {
        let file = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString)/items.json")
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let session = Session()
        let state = AccountState(
            account: Account(site: URL(string: "https://bin.atlassian.net")!, email: "e", token: "t"))
        session.attach(state)
        let all = (1...3).map {
            BinItem(
                id: UUID(), date: Date(timeIntervalSinceReferenceDate: Double($0)), accountID: state.id, key: "B-\($0)",
                kind: .comment(.document(markdown: "\($0)")))
        }
        func onDisk() throws -> [String] {
            try JSONDecoder().decode([BinItem].self, from: Data(contentsOf: file)).map(\.key)
        }
        for (refuses, empties) in [(false, false), (true, false), (false, true), (true, true)] {
            let label = "refuses \(refuses), empties \(empties)"
            BinStub.refuses.withLock { $0 = refuses }
            try FileManager.default.createDirectory(
                at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(all).write(to: file)
            let bin = Bin(file: file)
            let sent = bin.restore(all[1], session: session)
            XCTAssertEqual(bin.shown.map(\.key), ["B-1", "B-3"], label)
            XCTAssertEqual(try onDisk(), ["B-1", "B-2", "B-3"], label)
            if empties {
                bin.empty()
                XCTAssertTrue(bin.shown.isEmpty, label)
                try await Task.sleep(for: .milliseconds(450))  // past the writer's delay, before Jira answers
                XCTAssertEqual(try onDisk(), ["B-2"], "\(label): emptied with one on its way")
            }
            do {
                try await sent.value
                XCTAssertFalse(refuses, label)
            } catch {
                XCTAssertTrue(refuses, label)
                XCTAssertEqual(error.localizedDescription, "No", label)
            }
            let left = empties ? (refuses ? ["B-2"] : []) : refuses ? ["B-1", "B-2", "B-3"] : ["B-1", "B-3"]
            XCTAssertEqual(bin.shown.map(\.key), left, label)
            for _ in 0..<200 where try onDisk() != left { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertEqual(try onDisk(), left, label)
        }
    }
}

/// CON-306 on the testers' 1512×982 screen: menu bar to y 949, Dock up to y 54 (AppKit's y, up).
final class WindowFitTests: XCTestCase {
    private let visible = CGRect(x: 0, y: 54, width: 1512, height: 895)

    func testAWindowInsideTheFreeAreaStaysAsItIs() {
        let f = CGRect(x: 300, y: 100, width: 640, height: 600)
        XCTAssertEqual(WindowFit.fitted(f, in: visible, minHeight: 600), f)
        XCTAssertEqual(WindowFit.cascaded(f, from: [], in: visible, step: 28, minHeight: 600), f)
    }

    /// Tester D: a New Issue window at (14, 322) from the top grew to 653 pt after a clone, its bottom at 975.
    func testANewIssueWindowGrownUnderTheDockMovesUpWhole() {
        let grown = CGRect(x: 14, y: 982 - 322 - 653, width: 640, height: 653)
        let f = WindowFit.fitted(grown, in: visible, minHeight: grown.height)
        XCTAssertEqual(f, CGRect(x: 14, y: 54, width: 640, height: 653))
    }

    /// Tester A: an issue window 820 tall cascaded to 135 from the top, 27 pt under the Dock.
    func testAnIssueWindowUnderTheDockShrinksKeepingItsCascadedTop() {
        let stepped = CGRect(x: 40, y: 982 - 135 - 820, width: 980, height: 820)
        let f = WindowFit.fitted(stepped, in: visible, minHeight: 508)
        XCTAssertEqual(f.maxY, stepped.maxY, "the cascade's offset was lost")
        XCTAssertEqual(f.minY, visible.minY)
        XCTAssertEqual(f.minX, 40)
    }

    func testAnIssueWindowAtItsLeastHeightMovesUpInstead() {
        let low = CGRect(x: 40, y: 0, width: 980, height: 540)  // 486 pt above the Dock
        XCTAssertEqual(
            WindowFit.fitted(low, in: visible, minHeight: 508), CGRect(x: 40, y: 54, width: 980, height: 508))
    }

    func testTallerThanTheFreeAreaKeepsTheTitleBarBelowTheMenuBar() {
        let tall = CGRect(x: 14, y: 0, width: 640, height: 960)
        let f = WindowFit.fitted(tall, in: visible, minHeight: tall.height)
        XCTAssertEqual(f.maxY, visible.maxY)
        XCTAssertEqual(f.height, 960)
    }

    func testOffTheRightEdgeComesBackLeftEdgeFirst() {
        let f = WindowFit.fitted(CGRect(x: 1200, y: 100, width: 640, height: 500), in: visible, minHeight: 500)
        XCTAssertEqual(f.maxX, visible.maxX)
        let wide = WindowFit.fitted(CGRect(x: 100, y: 100, width: 1600, height: 500), in: visible, minHeight: 500)
        XCTAssertEqual(wide.minX, visible.minX)
    }

    /// Tester D: every window of a ⌘N burst opened at the same spot under the Dock.
    func testANewIssueBurstCascadesInsideTheFreeAreaOnNoOtherWindow() {
        let spot = CGRect(x: 14, y: 982 - 322 - 653, width: 640, height: 653)
        var placed: [CGRect] = []
        for _ in 0..<5 {
            let f = WindowFit.cascaded(spot, from: placed, in: visible, step: 28, minHeight: spot.height)
            XCTAssertTrue(visible.contains(f), "\(f) leaves the free area")
            XCTAssertFalse(WindowFit.covers(f, placed), "\(f) lies on another window")
            XCTAssertEqual(f.size, spot.size)
            placed.append(f)
        }
    }

    func testACascadeWithEverySpotTakenEnds() {
        let f = CGRect(x: 0, y: 54, width: 1512, height: 895)
        XCTAssertEqual(WindowFit.cascaded(f, from: [f], in: visible, step: 28, minHeight: f.height), f)
    }
}
/// The Composer's per-keystroke work on a long text (CON-315): the mention query reads only the caret's last
/// characters and the sizing text stops once it is past the box's height, with the results the whole text gave.
final class ComposerLongTextTests: XCTestCase {
    @MainActor func testEditorBindingKeepsExactUnicodeAndNativeStorage() {
        var draft = ""
        let composer = Composer(
            text: Binding(get: { draft }, set: { draft = $0 }), mentions: .constant([:]))
        let value = String(repeating: "Cafe\u{301} 👩🏽‍💻 日本語\r\n", count: 1600)
        let fromEditor = NSMutableString(string: value)
        composer.editorText.wrappedValue = fromEditor as String
        fromEditor.append("!")
        XCTAssertTrue(draft.isContiguousUTF8)
        XCTAssertTrue(draft.utf8.elementsEqual(value.utf8))
        draft = "new draft"
        XCTAssertEqual(composer.editorText.wrappedValue, draft)
        composer.editorText.wrappedValue = ""
        XCTAssertTrue(draft.isEmpty)
    }

    /// The query as it was found before: the pattern over all the text before the caret.
    private func whole(_ head: Substring, _ known: [String]) -> String? {
        guard let m = head.firstMatch(of: /@([\p{L}\p{N}][\p{L}\p{N} .'-]{0,30})$/) else { return nil }
        let name = String(m.1)
        return known.contains(where: { name.hasPrefix($0 + " ") || name == $0 }) ? nil : name
    }

    func testTheMentionQueryMatchesTheWholeTextsAnswer() {
        let long = String(repeating: "Steps to reproduce, café 🙂 ünïcödé\r\n", count: 900)  // over 31 000 characters
        let tails = [
            "", "@", "@a", "@Ann", "@Ann Lee", "@Ann Lee ", "@Ann Lee x", "hi @Zoë O'Neil-Smith", "e-mail a@b.c",
            "@" + String(repeating: "a", count: 31), "@" + String(repeating: "a", count: 32),
            "@x " + String(repeating: "b", count: 29), "@x @y", "@😀", "@Ann\n", "@1 2 3", "@@Bob", "x@Bob",
        ]
        for tail in tails {
            for known in [[], ["Ann Lee"], ["Bob", "Zoë O'Neil-Smith"]] {
                for text in [tail, long + tail] {
                    let head = text[...]
                    XCTAssertEqual(
                        Composer.mentionQuery(before: head, known: known), whole(head, known), "\(tail) \(known)")
                }
            }
        }
        XCTAssertEqual(Composer.mentionQuery(before: (long + "@Ann Le")[...], known: ["Ann Lee"]), "Ann Le")
        XCTAssertNil(Composer.mentionQuery(before: (long + "@Ann Lee ")[...], known: ["Ann Lee"]))
    }

    func testTheMentionQueryBeforeACaretMidText() {
        let text = String(repeating: "x\n", count: 16_000) + "@Ann" + String(repeating: " tail", count: 2_000)
        let caret = text.range(of: "@Ann")!.upperBound
        XCTAssertEqual(Composer.mentionQuery(before: text[..<caret], known: [String]()), "Ann")
    }

    func testTheSizingTextKeepsAShortOrUnbrokenTextWhole() {
        XCTAssertEqual(Composer.sizingText("", maxHeight: 420), "")
        XCTAssertEqual(Composer.sizingText("one\ntwo", maxHeight: 420), "one\ntwo")
        let lines = String(repeating: "line\n", count: 42)  // 42 breaks: the cut needs 43 for 420 pt
        XCTAssertEqual(Composer.sizingText(lines, maxHeight: 420), lines)
        let unbroken = String(repeating: "word ", count: 7_000)
        XCTAssertEqual(Composer.sizingText(unbroken, maxHeight: 420), unbroken)
    }

    func testTheSizingTextOfALongTextReachesPastTheMaxHeight() {
        let text = String(repeating: "Paragraph café 🙂\r\n\n", count: 1_800)  // over 31 000 characters
        for maxHeight: CGFloat in [260, 420] {
            let cut = Composer.sizingText(text, maxHeight: maxHeight)
            XCTAssertTrue(text.hasPrefix(cut))
            XCTAssertLessThan(cut.count, 1_000)
            // Each line at least 10 pt high: more than maxHeight in all.
            let lines = cut.utf8.filter { $0 == 0x0A }.count
            XCTAssertGreaterThan(CGFloat(lines) * 10, maxHeight)
            // Ends on a line feed, never half a "\r\n" (whose lone "\r" would fail hasPrefix above).
            XCTAssertEqual(cut.utf8.last, 0x0A)
        }
    }
}

final class IssueWindowsTests: XCTestCase {
    /// One window for an issue, and a closed one goes to the next issue with nothing of the last. All in one turn of the
    /// run loop, before any of them comes on screen.
    @MainActor func testAClosedWindowTakesTheNextIssueAfresh() throws {
        let session = Session()
        try XCTSkipUnless(session.accounts.isEmpty)
        let hint = UserDefaults.standard.data(forKey: "lastIssueWindows")
        defer {
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1))  // the closed windows' bookkeeping
            UserDefaults.standard.set(hint, forKey: "lastIssueWindows")
        }
        // Signed in: a window whose account is gone closes itself.
        let state = AccountState(
            account: Account(site: URL(string: "https://windows.invalid")!, email: "e", token: "t"))
        state.colorName = "blue"  // not dealt one, which is saved
        session.attach(state)
        let (a, b, c) = (
            IssueTarget(accountID: state.id, key: "QA-1"), IssueTarget(accountID: state.id, key: "QA-2"),
            IssueTarget(accountID: state.id, key: "QA-3")
        )
        IssueWindows.open(a)
        let first = try XCTUnwrap(IssueWindows.window(for: a))
        IssueWindows.open(a)
        XCTAssertTrue(IssueWindows.window(for: a) === first)
        IssueWindows.open(b)
        let second = try XCTUnwrap(IssueWindows.window(for: b))
        defer { second.close() }
        XCTAssertFalse(second === first)

        let page = try XCTUnwrap(first.delegate as? IssueWindowController).page
        let store = page.store
        first.close()
        XCTAssertNil(IssueWindows.window(for: a))
        XCTAssertTrue(store.paused, "a closed window's page must ask Jira for nothing")

        IssueWindows.open(c)
        defer { first.close() }
        XCTAssertTrue(IssueWindows.window(for: c) === first)
        XCTAssertEqual(page.target, c)
        XCTAssertFalse(page.store === store)
        XCTAssertFalse(page.store.paused)
        XCTAssertTrue(first.isRestorable)
    }
}
