import AppKit
import SwiftUI
import Synchronization
import XCTest

@testable import Conductor

/// Answers paging.atlassian.net from memory: issue P-1 with the newest 100 of its 250 comments, the comment endpoint
/// 100 a page, and board 7's 250 cards by token; every request's path and `startAt` is kept.
final class PagingStub: StubProtocol {
    static let asked = Mutex<[String]>([])
    /// The `fields` each request named, by the path's last component.
    static let fieldsAsked = Mutex<[String: String]>([:])
    /// What every request fails with, once set.
    static let failure = Mutex<URLError.Code?>(nil)

    override class func canInit(with request: URLRequest) -> Bool { request.url?.host() == "paging.atlassian.net" }

    private static func comment(_ n: Int) -> String {
        let at = String(format: "2026-10-05T%02d:%02d:00.000Z", n / 60, n % 60)
        return #"{"id":"\#(n)","body":{"type":"doc","version":1,"content":[]},"created":"\#(at)","updated":"\#(at)"}"#
    }
    private static func issue(_ key: String, comments: String = "") -> String {
        issueJSON(key, more: comments)
    }

    private static func worklogs(_ range: Range<Int>) -> String {
        range.map {
            #"{"id":"\#($0)","timeSpent":"1m","timeSpentSeconds":60,"started":"2026-10-05T09:56:55.551+0300"}"#
        }.joined(separator: ",")
    }

    override func startLoading() {
        if let code = Self.failure.withLock({ $0 }) {
            client?.urlProtocol(self, didFailWithError: URLError(code))
            return
        }
        let url = request.url!
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let start = query.first { $0.name == "startAt" }?.value.flatMap(Int.init) ?? 0
        let offset = query.first { $0.name == "nextPageToken" }?.value.flatMap(Int.init) ?? 0
        let size = query.first { $0.name == "maxResults" }?.value.flatMap(Int.init) ?? 50
        let last = url.lastPathComponent
        Self.asked.withLock { $0.append("\(last) \(start)") }
        if let f = query.first(where: { $0.name == "fields" })?.value { Self.fieldsAsked.withLock { $0[last] = f } }
        let path = url.path()
        // Board 8 answers nothing; board 9 its configuration but not its cards, as sprint 5 of board 7.
        if path.contains("/board/8/") || (path.contains("/board/9/") && last == "issue") || path.contains("/sprint/5/")
        {
            return answer("{}", status: 500)
        }
        let body: String
        switch last {
        case "configuration":
            body = #"{"type":"kanban","columnConfig":{"columns":[{"name":"To Do","statuses":[{"id":"1"}]}]}}"#
        case "approximate-count":
            body = #"{"count":5076}"#
        case "jql":  // a refresh: the keys asked for, summarised "fresh", a little later
            let jql = query.first { $0.name == "jql" }?.value ?? ""
            if jql.contains("project = LONGLIST") {
                if jql.contains("updated >=") { return answer(#"{"issues":[],"isLast":true}"#) }
                let end = min(offset + size, 5076)
                let keys = query.first { $0.name == "fields" }?.value == "key"
                let page = (offset..<end).map { i in
                    keys ? #"{"key":"LONGLIST-\#(i + 1)"}"# : Self.issue("LONGLIST-\(i + 1)")
                }
                let next = end < 5076 ? #""nextPageToken":"\#(end)""# : #""isLast":true"#
                return answer(#"{"issues":[\#(page.joined(separator: ","))],\#(next)}"#)
            }
            let inside = jql.split(separator: "(").last?.split(separator: ")").first ?? ""
            let page = inside.split(separator: ",").map {
                Self.issue(String($0).trimmingCharacters(in: CharacterSet(charactersIn: "\""))).replacingOccurrences(
                    of: #""summary":"s""#, with: #""summary":"fresh""#)
            }
            let me = Unchecked(value: self)
            let reply = #"{"issues":[\#(page.joined(separator: ","))],"isLast":true}"#
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) { me.value.answer(reply) }
            return
        case "comment":
            let page = (start..<min(start + 100, 250)).map { Self.comment($0 + 1) }.joined(separator: ",")
            body = #"{"comments":[\#(page)],"total":250,"startAt":\#(start),"maxResults":100}"#
        case "changelog":  // CL-1's 250 changes, never more than 40 a page whatever was asked
            let end = min(start + 40, 250)
            let at = { (n: Int) in String(format: "2026-10-05T%02d:%02d:00.000Z", n / 60, n % 60) }
            let page = (start..<end).map { #"{"id":"\#($0)","created":"\#(at($0))","items":[]}"# }
            body =
                #"{"values":[\#(page.joined(separator: ","))],"startAt":\#(start),"maxResults":40,"total":250,"isLast":\#(end >= 250)}"#
        case "C-1":
            body = Self.issue("C-1")
        case "W-1":  // the oldest 20 of its 100 work logs
            body = Self.issue("W-1", comments: #","worklog":{"worklogs":[\#(Self.worklogs(0..<20))],"total":100}"#)
        case "worklog":  // never more than 60 a page whatever was asked
            body = #"{"worklogs":[\#(Self.worklogs(start..<min(start + 60, 100)))],"total":100}"#
        case "P-1":
            let newest = (150..<250).map { Self.comment($0 + 1) }.joined(separator: ",")
            body = Self.issue("P-1", comments: #","comment":{"comments":[\#(newest)],"total":250}"#)
        default:  // board 7's cards
            let end = min(offset + size, 250)
            let page = (offset..<end).map { Self.issue("P-\($0 + 1)") }.joined(separator: ",")
            let next = end < 250 ? #""nextPageToken":"\#(end)""# : #""isLast":true"#
            body = #"{"issues":[\#(page)],\#(next)}"#
        }
        answer(body)
    }
}

/// Two projects of 120 issues each on sync.atlassian.net. What changed since the last sync: nothing, or one issue a page
/// without end. The issues carry no `updated`, which keeps them out of Spotlight.
final class SyncStub: StubProtocol {
    static let endless = Mutex(false)
    static let changedPages = Mutex(0)

    override class func canInit(with request: URLRequest) -> Bool { request.url?.host() == "sync.atlassian.net" }

    override func startLoading() {
        let query = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let value = { (name: String) in query.first { $0.name == name }?.value }
        let start = value("nextPageToken").flatMap(Int.init) ?? 0
        let jql = value("jql") ?? ""
        let project = jql.contains(#""B""#) ? "B" : "A"
        func issue(_ n: Int) -> String {
            value("fields") == "key"
                ? #"{"key":"\#(project)-\#(n)"}"#
                : issueJSON("\(project)-\(n)", id: "\(n)")
        }
        var body = "{}"
        if request.url!.lastPathComponent == "jql" {
            let changed = jql.contains("updated >=")
            if changed { Self.changedPages.withLock { $0 += 1 } }
            let all = !changed ? 120 : Self.endless.withLock { $0 } ? .max : 0
            let size = changed ? 1 : value("maxResults").flatMap(Int.init) ?? 50
            let end = min(start + size, all)
            let page = (start..<end).map { issue($0 % 120 + 1) }.joined(separator: ",")
            body = #"{"issues":[\#(page)],\#(end < all ? #""nextPageToken":"\#(end)""# : #""isLast":true"#)}"#
        }
        answer(body)
    }
}

/// CON-330: what a list writes and asks for behind the screen.
final class ListSyncTests: XCTestCase {
    private let account = Account(site: URL(string: "https://sync.atlassian.net")!, email: "e", token: "t")
    private var folder: URL {
        DiskCache.folder(account)
    }
    override func setUp() {
        URLProtocol.registerClass(SyncStub.self)
        SyncStub.endless.withLock { $0 = false }
        SyncStub.changedPages.withLock { $0 = 0 }
        try? FileManager.default.removeItem(at: folder)
    }
    override func tearDown() {
        URLProtocol.unregisterClass(SyncStub.self)
        try? FileManager.default.removeItem(at: folder)
    }

    @MainActor private func list(_ project: String, _ state: AccountState) -> ListFilters {
        var f = ListFilters()
        f.account = state.id
        f.project = project
        return f
    }

    /// A list left and come back to is still what its file holds: its next sync moves the file's date and no more.
    @MainActor func testAListComeBackToIsNotWrittenAgainUnchanged() async throws {
        let state = AccountState(account: account)
        let store = IssueListStore()
        let (a, b) = (list("A", state), list("B", state))
        let name = IssueListStore.wholeName(a.jql)
        let file = folder.appending(path: name + ".json")
        func written(after date: Date) async throws -> Date {
            for _ in 0..<400 {
                if let d = DiskCache.modified(account: account, name: name), d > date { return d }
                try await Task.sleep(for: .milliseconds(5))
            }
            throw CocoaError(.fileNoSuchFile)
        }
        await store.load(a, accounts: [state])
        XCTAssertEqual(store.rows.count, 120)
        _ = try await written(after: .distantPast)
        // Every save of the first load has landed: one still queued would see the mark's date and write the rows back.
        await DiskCache.drained()
        let first = try XCTUnwrap(DiskCache.modified(account: account, name: name))
        XCTAssertGreaterThan(try Data(contentsOf: file).count, 1000)
        // Marked, under its own date: a write of the whole list would put the rows back.
        try Data("[]".utf8).write(to: file)
        try FileManager.default.setAttributes([.modificationDate: first], ofItemAtPath: file.path)
        await store.load(b, accounts: [state])
        XCTAssertEqual(store.rows.first?.issue.key, "B-1")
        await store.load(a, accounts: [state])
        XCTAssertEqual(store.rows.count, 120)
        _ = try await written(after: first)
        await DiskCache.drained()
        XCTAssertEqual(try Data(contentsOf: file), Data("[]".utf8))
    }

    /// A window closed while a sync pages through what changed: the page on its way is the last.
    @MainActor func testAClosedWindowsSyncAsksForNoMorePages() async throws {
        let state = AccountState(account: account)
        let store = IssueListStore()
        let a = list("A", state)
        await store.load(a, accounts: [state])
        SyncStub.endless.withLock { $0 = true }
        SyncStub.changedPages.withLock { $0 = 0 }
        let load = Task { await store.load(a, accounts: [state]) }
        await waitFor { SyncStub.changedPages.withLock { $0 } >= 3 }
        store.stopLoading()
        let asked = SyncStub.changedPages.withLock { $0 }
        await load.value
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertLessThanOrEqual(SyncStub.changedPages.withLock { $0 }, asked + 1)
    }

    /// Search previews stop at 10,000 rows, the oldest going first.
    @MainActor func testTheRowsKeptForPreviewsAreBounded() throws {
        let state = AccountState(account: account)
        let json = issueJSON("A-0")
        let one = try JSONDecoder().decode(Issue.self, from: Data(json.utf8))
        state.rememberRow(one)
        for n in 1...10_000 {
            let next = json.replacingOccurrences(of: "A-0", with: "A-\(n)")
            state.rememberRow(try JSONDecoder().decode(Issue.self, from: Data(next.utf8)))
        }
        XCTAssertEqual(state.peek.count, 10_000)
        XCTAssertNil(state.peek["A-0"])
        XCTAssertNotNil(state.peek["A-10000"])
    }
}

/// order.atlassian.net: QA-1 to QA-60, the first changed last, in the order the query asks for. QA-1 is a subtask of
/// QA-60, so an Updated list shows QA-60 at its top; only QA-20 was ever viewed. The list's rows and keys wait while
/// `holds`.
private final class OrderStub: StubProtocol {
    struct Held {
        var holds = false
        /// What the list's rows and keys are refused with, if at all.
        var status = 200
        var replies: [Unchecked<() -> Void>] = []
    }
    static let held = Mutex(Held())
    static func release(holding: Bool = false) {
        let replies = held.withLock { h in
            defer { h = Held(holds: holding) }
            return h.replies
        }
        for reply in replies { reply.value() }
    }

    override class func canInit(with request: URLRequest) -> Bool { request.url?.host() == "order.atlassian.net" }

    static func issue(_ n: Int) -> String {
        let at = String(format: "2026-10-05T09:%02d:00.000Z", 60 - n)
        let viewed = n == 20 ? #""2026-10-06T09:00:00.000Z""# : "null"
        let parent = n == 1 ? #","parent":{"id":"60","key":"QA-60","fields":{"summary":"s"}}"# : ""
        return issueJSON("QA-\(n)", id: "\(n)", more: #","updated":"\#(at)","lastViewed":\#(viewed)\#(parent)"#)
            .replacingOccurrences(
                of: #""issuetype":{"id":"1","name":"Task"}"#,
                with: n == 1
                    ? #""issuetype":{"id":"2","name":"Subtask","subtask":true}"#
                    : #""issuetype":{"id":"1","name":"Task"}"#)
    }

    static func order(_ jql: String) -> [Int] {
        if jql.contains(">=") { return [] }  // nothing changed since
        if jql.contains("ORDER BY statusCategory") { return Array(31...60) + Array(1...30) }
        if jql.contains("lastViewed DESC") { return [20] + (1...60).reversed().filter { $0 != 20 } }
        if jql.contains("ORDER BY key DESC") { return (1...60).reversed() }
        if jql.contains("lastViewed ASC") { return (1...60).reversed().filter { $0 != 20 } + [20] }
        return Array(1...60)
    }

    override func startLoading() {
        let query = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let value = { (name: String) in query.first { $0.name == name }?.value }
        let jql = value("jql") ?? ""
        var body = #"{"count":60}"#
        if request.url!.lastPathComponent == "jql" {
            let all = jql.contains("issuekey") ? [] : Self.order(jql)
            let start = value("nextPageToken").flatMap(Int.init) ?? 0
            let end = min(start + (value("maxResults").flatMap(Int.init) ?? 50), all.count)
            let page = all[start..<end].map { value("fields") == "key" ? #"{"key":"QA-\#($0)"}"# : Self.issue($0) }
            let next = end < all.count ? #""nextPageToken":"\#(end)""# : #""isLast":true"#
            body = #"{"issues":[\#(page.joined(separator: ","))],\#(next)}"#
        }
        let (me, text) = (Unchecked(value: self), body)
        let waits = Self.held.withLock { h in
            let waits = h.holds && jql.contains("project")
            let status = waits ? h.status : 200
            if waits { h.replies.append(Unchecked { me.value.answer(text, status: status) }) }
            return waits
        }
        if !waits { answer(body) }
    }
}

/// CON-509, CON-514: a new order moves the rows once.
final class ListOrderTests: XCTestCase {
    private let account = Account(site: URL(string: "https://order.atlassian.net")!, email: "e", token: "t")
    override func setUp() { URLProtocol.registerClass(OrderStub.self) }
    override func tearDown() {
        OrderStub.release()
        URLProtocol.unregisterClass(OrderStub.self)
        try? FileManager.default.removeItem(at: DiskCache.folder(account))
    }

    /// The rows before the pick, until Jira's answer, and after it.
    @MainActor private func sorting(by sort: ListFilters.Sort) async throws -> [[String]] {
        let state = AccountState(account: account)
        let store = IssueListStore()
        var f = ListFilters()
        (f.account, f.project) = (state.id, "QA")
        await store.load(f, accounts: [state])
        XCTAssertEqual(store.rows.count, 60)
        func shown() -> [String] { store.displayRows(toggled: []).map(\.row.issue.key) }
        var seen = [shown()]
        let list = store.shownKey
        OrderStub.held.withLock { $0.holds = true }
        f.sort = sort
        let load = Task { await store.load(f, accounts: [state]) }
        // The sync is two requests at once: its keys and what changed.
        await waitFor { OrderStub.held.withLock { $0.replies.count } == 2 }
        seen.append(shown())
        // The table goes to its new list's place with the new rows, never with the old ones.
        XCTAssertEqual(store.shownKey == list, seen[0] == seen[1])
        OrderStub.release()
        await load.value
        seen.append(shown())
        XCTAssertEqual(store.shown, f)
        XCTAssertNotEqual(store.shownKey, list)
        return seen
    }

    private func keys(_ numbers: [Int]) -> [String] { numbers.map { "QA-\($0)" } }

    /// Jira's own order of statuses: the rows wait for it where they are, a parent still by its branch's last change.
    @MainActor func testSortingByStatusMovesTheRowsOnceJirasOrderIsHere() async throws {
        let seen = try await sorting(by: .init(field: .status, descending: false))
        XCTAssertEqual(seen[0], keys([60] + Array(2...59)))
        XCTAssertEqual(seen[1], seen[0])
        XCTAssertEqual(seen[2], keys(Array(31...60) + Array(2...30)))
    }

    /// Without Jira's answer the list is the new one all the same, its rows in the order they had.
    @MainActor func testSortingByStatusEndsOnTheNewListWhenJiraRefuses() async throws {
        OrderStub.held.withLock { $0.status = 500 }
        let seen = try await sorting(by: .init(field: .status, descending: false))
        XCTAssertEqual(seen[1], seen[0])
        XCTAssertEqual(seen[2], keys(Array(2...60)))
    }

    /// A list still on its way has only some rows to sort: they too wait for the new order's first page.
    @MainActor func testSortingAListStillLoadingMovesTheRowsOnce() async throws {
        let state = AccountState(account: account)
        let store = IssueListStore()
        var f = ListFilters()
        (f.account, f.project) = (state.id, "QA")
        OrderStub.held.withLock { $0.holds = true }
        let first = Task { await store.load(f, accounts: [state]) }
        func asked(_ n: Int) async { await waitFor { OrderStub.held.withLock { $0.replies.count } == n } }
        await asked(1)
        OrderStub.release(holding: true)
        await asked(1)
        func shown() -> [String] { store.displayRows(toggled: []).map(\.row.issue.key) }
        let (rows, list) = (shown(), store.shownKey)
        XCTAssertEqual(rows, keys(Array(1...50)))
        XCTAssertFalse(store.complete)
        f.sort = .init(field: .key, descending: true)
        let sorted = Task { await store.load(f, accounts: [state]) }
        await asked(2)
        XCTAssertEqual(shown(), rows)
        XCTAssertEqual(store.shownKey, list)
        OrderStub.release()
        await first.value
        await sorted.value
        XCTAssertEqual(store.shown, f)
        XCTAssertEqual(shown(), keys((2...60).reversed()))
    }

    /// Issues never viewed stand where Jira puts them, so its answer moves nothing.
    @MainActor func testSortingByLastViewedGivesJirasOrderAtOnce() async throws {
        for descending in [true, false] {
            let seen = try await sorting(by: .init(field: .viewed, descending: descending))
            let never = (2...60).reversed().filter { $0 != 20 }
            XCTAssertEqual(seen[1], keys(descending ? [20] + never : never + [20]))
            XCTAssertEqual(seen[2], seen[1])
        }
    }

    /// A list that is all here loads no rows: no spinner comes in under the last one and pushes the others up.
    @MainActor func testRefreshingAWholeListShowsNoSpinner() async throws {
        let state = AccountState(account: account)
        let store = IssueListStore()
        var f = ListFilters()
        (f.account, f.project) = (state.id, "QA")
        await store.load(f, accounts: [state])
        // The first page, then the two requests of the sync.
        OrderStub.held.withLock { $0.holds = true }
        let load = Task { await store.load(f, accounts: [state]) }
        await waitFor { OrderStub.held.withLock { $0.replies.count } == 1 }
        OrderStub.held.withLock { h in
            for reply in h.replies { reply.value() }
            h.replies = []
        }
        await waitFor { OrderStub.held.withLock { $0.replies.count } == 2 }
        XCTAssertTrue(store.complete && store.hasMore && store.isLoading)
        XCTAssertFalse(store.isLoadingMore)
        OrderStub.release()
        await load.value
    }
}

/// epics.atlassian.net: open epics E-1 to E-4, the newest first and one to a search page, and their children, the
/// oldest first, all of E-1's before E-2's.
final class EpicStub: StubProtocol {
    struct Jira {
        var children = ["E-1": 230, "E-2": 3, "E-4": 1]
        var linkTypes = ["Blocks"]
        /// Children searches by where they start, issues whose details were fetched, and link type requests.
        var (childPages, details, linkTypeReads) = ([Int](), [String](), 0)
        /// The rows each children search asked for.
        var childSizes: [Int] = []
        /// The issues each of them named to reconcile.
        var childrenNamed: [[String]] = []
        /// How many issues each request for details named.
        var batches: [Int] = []
        /// How many issues to find instead of the epics, each of a project and so a workflow of its own.
        var projects = 0
        var transitionReads = 0
        /// The last page of the epics, or the eleventh workflow, waits here for the test.
        var holds = false
        var reply: Unchecked<() -> Void>?
    }
    static let jira = Mutex(Jira())

    override class func canInit(with request: URLRequest) -> Bool { request.url?.host() == "epics.atlassian.net" }

    override func startLoading() {
        let query = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let value = { (name: String) in query.first { $0.name == name }?.value }
        let start = value("nextPageToken").flatMap(Int.init) ?? 0
        let jql = value("jql") ?? ""
        let keys = jql.matches(of: /E-\d/).map { String($0.output) }
        func epic(_ key: String) -> String {
            #"{"id":"\#(key)","key":"\#(key)","fields":{"summary":"s","updated":"2026-12-0\#(9 - Int(key.suffix(1))!)T10:00:00.000+0000","status":{"id":"1","name":"To Do","statusCategory":{"key":"new","name":"To Do"}},"issuetype":{"id":"2","name":"Epic","hierarchyLevel":1}}}"#
        }
        func page(_ all: [String], size: Int) -> String {
            let end = min(start + size, all.count)
            let next = end < all.count ? #""nextPageToken":"\#(end)""# : #""isLast":true"#
            return #"{"issues":[\#(all[start..<end].joined(separator: ","))],\#(next)}"#
        }
        let (status, body, holds): (Int, String, Bool) = Self.jira.withLock { j in
            switch request.url!.lastPathComponent {
            case "issueLinkType":
                j.linkTypeReads += 1
                let types = j.linkTypes.map { #"{"id":"\#($0)","name":"\#($0)","inward":"in","outward":"out"}"# }
                return (200, #"{"issueLinkTypes":[\#(types.joined(separator: ","))]}"#, false)
            case "jql" where jql.hasPrefix("parent in"):
                j.childPages.append(start)
                let size = value("maxResults").flatMap(Int.init) ?? 50
                j.childSizes.append(size)
                j.childrenNamed.append(query.filter { $0.name == "reconcileIssues" }.compactMap(\.value))
                let all = keys.flatMap { key in
                    (0..<(j.children[key] ?? 0)).map {
                        issueJSON(
                            "C\(key.suffix(1))-\($0)", id: "\(key)|\($0)",
                            more: #","parent":{"id":"0","key":"\#(key)","fields":{"summary":"p"}}"#)
                    }
                }
                return (200, page(all, size: size), false)
            case "jql" where jql.hasPrefix("issuekey in"):
                j.details += keys.sorted()
                j.batches.append(jql.split(separator: ",").count)
                return (200, #"{"issues":[\#(keys.map(epic).joined(separator: ","))],"isLast":true}"#, false)
            case "jql" where j.projects > 0:
                let all = (1...j.projects).map {
                    issueJSON("P\($0)-1", id: "\($0)", more: #","project":{"id":"\#($0)","key":"P\#($0)","name":"P"}"#)
                }
                return (200, page(all, size: 50), false)
            case "transitions":
                j.transitionReads += 1
                return (200, #"{"transitions":[]}"#, j.holds && j.transitionReads == 11)
            case "editmeta": return (200, #"{"fields":{}}"#, false)
            case "jql":
                return (200, page((1...4).map { epic("E-\($0)") }, size: 1), j.holds && start == 3)
            case let key where key.hasPrefix("E-"): return (200, epic(key), false)
            default: return (404, "{}", false)
            }
        }
        guard holds else { return answer(body, status: status) }
        let me = Unchecked(value: self)
        Self.jira.withLock { $0.reply = Unchecked { me.value.answer(body, status: status) } }
    }
}

/// What the pass behind a launch keeps for the issue pages, and what the pages ask for themselves.
final class WarmPassTests: XCTestCase {
    private let account = Account(site: URL(string: "https://epics.atlassian.net")!, email: "e", token: "t")
    private let trash = FileManager.default.temporaryDirectory.appending(path: "clear-\(UUID())")

    override func setUp() async throws {
        URLProtocol.registerClass(EpicStub.self)
        EpicStub.jira.withLock { $0 = .init() }
        await DiskCache.drained()
        try? FileManager.default.removeItem(at: DiskCache.folder(account))
    }
    override func tearDown() async throws {
        URLProtocol.unregisterClass(EpicStub.self)
        await DiskCache.drained()
        try? FileManager.default.removeItem(at: DiskCache.folder(account))
        UserDefaults.conductor.removeObject(forKey: Spotlight.wholeKey(account.id.uuidString))
    }

    @MainActor private func children(_ key: String) async -> [String]? {
        await DiskCache.drained()
        return DiskCache.load([Issue].self, account: account, name: "children-\(key)")?.map(\.key)
    }

    /// CON-485: an epic of 80 children showed the first 50. A page of them is a request; one page stays one request.
    @MainActor func testAnEpicShowsItsChildrenToTheLast() async {
        let state = AccountState(account: account)
        let store = IssueDetailStore()
        await store.load(state, key: "E-1")
        XCTAssertEqual(store.children.map(\.key), (0..<230).map { "C1-\($0)" })
        XCTAssertEqual(EpicStub.jira.withLock { $0.childPages }, [0, 100, 200])
        let saved = await children("E-1")
        XCTAssertEqual(saved?.count, 230)
        // Details for what one search answers, as before; the next load asks for the next ones.
        await waitFor { EpicStub.jira.withLock { !$0.batches.isEmpty } }
        XCTAssertEqual(EpicStub.jira.withLock { $0.batches }, [50])

        // The app comes back: the children alone are asked for.
        EpicStub.jira.withLock { ($0.children["E-1"], $0.childPages) = (80, []) }
        await store.check(state, key: "E-1", children: true)
        XCTAssertEqual(store.children.count, 80)
        XCTAssertEqual(EpicStub.jira.withLock { $0.childPages }, [0])
    }

    /// CON-503: Cloud's index has a child created seconds ago only once the search names it: the page's load, its
    /// check when the app comes back and the pass behind a launch.
    @MainActor func testAChildJustCreatedIsNamedInEverySearchForChildren() async {
        EpicStub.jira.withLock { $0.children = ["E-1": 120] }
        let state = AccountState(account: account)
        state.writes.committed("C1-119", id: "119")
        func named() -> [[String]] {
            EpicStub.jira.withLock { j in
                defer { j.childrenNamed = [] }
                return j.childrenNamed
            }
        }
        let store = IssueDetailStore()
        await store.load(state, key: "E-1")
        XCTAssertEqual(store.children.count, 120)
        XCTAssertEqual(named(), [["119"], ["119"]], "both pages")
        await store.check(state, key: "E-1", children: true)
        XCTAssertEqual(named(), [["119"], ["119"]])
        await state.warm()
        XCTAssertEqual(named(), [["119"]])
    }

    /// CON-485: the pass reads one page of every epic's children, and saved no children for those not on it. It still
    /// costs one request of 50 rows; only a page that holds them all is saved.
    @MainActor func testTheWarmPassKeepsEveryEpicsChildren() async throws {
        let state = AccountState(account: account)
        let seed = try state.client.decoder.decode(Issue.self, from: Data(issueJSON("OLD-1").utf8))
        for n in 1...4 { DiskCache.saveAsync([seed], account: account, name: "children-E-\(n)") }
        // 51 children, one more than the page holds.
        EpicStub.jira.withLock { $0.children = ["E-1": 47, "E-2": 3, "E-4": 1] }
        await state.warm()
        XCTAssertEqual(EpicStub.jira.withLock { $0.childPages }, [0])
        XCTAssertEqual(EpicStub.jira.withLock { $0.childSizes }, [50])
        for n in 1...4 {
            let saved = await children("E-\(n)")
            XCTAssertEqual(saved, ["OLD-1"], "E-\(n)")
        }

        // 50, and the page is the whole answer: an epic without any has none.
        EpicStub.jira.withLock { ($0.children["E-1"], $0.childPages, $0.childSizes) = (46, [], []) }
        UserDefaults.conductor.removeObject(forKey: Spotlight.wholeKey(account.id.uuidString))  // the whole scope again
        await state.warm()
        XCTAssertEqual(EpicStub.jira.withLock { $0.childPages }, [0])
        XCTAssertEqual(EpicStub.jira.withLock { $0.childSizes }, [50])
        for (key, count) in [("E-1", 46), ("E-2", 3), ("E-3", 0), ("E-4", 1)] {
            let saved = await children(key)
            XCTAssertEqual(saved, (0..<count).map { "C\(key.suffix(1))-\($0)" }, key)
        }
    }

    /// CON-502: a quit during the pass lost every workflow read so far. They are saved ten at a time.
    @MainActor func testTheWarmPassSavesWorkflowsTenAtATime() async {
        EpicStub.jira.withLock { ($0.projects, $0.holds) = (12, true) }
        let state = AccountState(account: account)
        func saved() async -> [Int?] {
            await DiskCache.drained()
            let transitions = DiskCache.load(
                [String: [Conductor.Transition]].self, account: account, name: "workflows-transitions")
            let screens = DiskCache.load([String: EditMeta].self, account: account, name: "workflows-editmeta")
            return [transitions?.count, screens?.count]
        }
        let pass = Task { await state.warm() }
        await waitFor { EpicStub.jira.withLock { $0.reply != nil } }
        let midway = await saved()
        XCTAssertEqual(midway, [10, 10])
        EpicStub.jira.withLock { $0.reply }?.value()
        await pass.value
        let whole = await saved()
        XCTAssertEqual(whole, [12, 12])
    }

    /// CON-492: the disk's link types were never read from Jira again. One request a session brings them up to date.
    @MainActor func testLinkTypesAreReadAgainOnceASession() async {
        for (session, names) in [["Blocks"], ["Blocks", "Causes"]].enumerated() {
            EpicStub.jira.withLock { $0.linkTypes = names }
            let state = AccountState(account: account)
            let first = await state.linkTypes().map(\.name)
            XCTAssertEqual(first, ["Blocks"], "the disk's copy at once, when there is one")
            var last = first
            for _ in 0..<400 where last != names {
                try? await Task.sleep(for: .milliseconds(5))
                last = await state.linkTypes().map(\.name)
            }
            XCTAssertEqual(last, names)
            XCTAssertEqual(EpicStub.jira.withLock { $0.linkTypeReads }, session + 1)
            await DiskCache.drained()
            XCTAssertEqual(
                DiskCache.load([LinkType].self, account: account, name: "linkTypes")?.map(\.name), names)
        }
    }

    /// CON-492: Clear Cache deleted the details and still counted them as downloaded, so no later pass fetched them.
    @MainActor func testClearCacheHasTheNextPassDownloadDetailsAgain() async throws {
        let session = Session(accounts: [])
        let state = AccountState(account: account)
        session.attach(state)
        func fetched() -> [String] {
            EpicStub.jira.withLock { j in
                defer { j.details = [] }
                return j.details.sorted()
            }
        }
        let all = (1...4).map { "E-\($0)" }
        await state.warm()
        XCTAssertEqual(fetched(), all)
        await state.warm()
        XCTAssertEqual(fetched(), [])

        try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: true)
        await session.clearCache([trash])
        XCTAssertFalse(FileManager.default.fileExists(atPath: trash.path))
        await state.fetchDetails(["E-2"])
        await DiskCache.drained()
        let marks = DiskCache.load([String: Date].self, account: account, name: AccountState.prefetchedFile)
        XCTAssertEqual(marks?.keys.sorted(), ["E-2"], "only what was downloaded since")
        XCTAssertEqual(fetched(), ["E-2"])
        await state.warm()
        XCTAssertEqual(fetched(), ["E-1", "E-3", "E-4"])

        // Cleared as the last page of a whole pass is on its way: the pages before it are fetched again too.
        await session.clearCache([trash])
        EpicStub.jira.withLock { $0.holds = true }
        let pass = Task { await state.warm() }
        await waitFor { EpicStub.jira.withLock { $0.reply != nil } }
        await session.clearCache([trash])
        let reply = EpicStub.jira.withLock { j in
            defer { (j.reply, j.holds) = (nil, false) }
            return j.reply
        }
        reply?.value()
        await pass.value
        XCTAssertEqual(fetched(), all)
        await state.warm()
        XCTAssertEqual(fetched(), ["E-1", "E-2", "E-3"])
    }
}

final class PagingTests: XCTestCase {
    private let client = JiraClient(
        account: Account(site: URL(string: "https://paging.atlassian.net")!, email: "e", token: "t"))

    override func setUp() {
        URLProtocol.registerClass(PagingStub.self)
        PagingStub.asked.withLock { $0 = [] }
        PagingStub.fieldsAsked.withLock { $0 = [:] }
    }
    override func tearDown() { URLProtocol.unregisterClass(PagingStub.self) }

    @MainActor func testRefreshingACompleteListDoesNotInvalidateItsCountOrScrollRange() async throws {
        let state = AccountState(account: client.account)
        let store = IssueListStore()
        var filters = ListFilters()
        filters.text = "key in (QA-1,QA-2)"
        await store.load(filters, accounts: [state])
        XCTAssertFalse(store.rows.isEmpty)
        XCTAssertTrue(store.complete)
        let n = store.rows.count
        store.total = n
        let changed = Mutex(false)
        withObservationTracking {
            XCTAssertEqual(store.count, n)
            XCTAssertEqual(store.toCome, 0)
        } onChange: {
            changed.withLock { $0 = true }
        }
        store.isLoading = true
        XCTAssertFalse(changed.withLock { $0 })
        // A larger estimate still appears during the refresh, until the last page confirms the count.
        store.total = n + 3
        XCTAssertTrue(changed.withLock { $0 })
        XCTAssertEqual(store.count, n + 3)
        store.isLoading = false
        XCTAssertEqual(store.count, n)
    }

    /// The last 76 rows used to be unreachable. Exercise both a live token and a refresh, which
    /// leaves a key sweep in place of a token. The next refresh must keep all 5,076 rows.
    @MainActor func testScrollingPastThePrefetchLimit() async {
        let state = AccountState(account: client.account)
        for refreshed in [false, true] {
            let store = IssueListStore()
            var filters = ListFilters()
            filters.text = "project = LONGLIST"
            await store.load(filters, accounts: [state])
            if refreshed { await store.load(filters, accounts: [state]) }
            XCTAssertEqual(store.rows.count, 5000)
            XCTAssertTrue(store.hasMore)
            let task = store.loadMore()
            XCTAssertNotNil(task)
            XCTAssertNil(store.loadMore())
            await task?.value
            XCTAssertEqual(store.rows.count, 5076)
            XCTAssertEqual(store.rows.last?.issue.key, "LONGLIST-5076")
            XCTAssertEqual(Set(store.rows.map(\.id)).count, 5076)
            XCTAssertFalse(store.hasMore)
            XCTAssertNil(store.loadMore())
            await store.load(filters, accounts: [state])
            XCTAssertEqual(store.rows.count, 5076)
            XCTAssertFalse(store.hasMore)
        }
    }

    /// CON-494: offline past the prefetch limit, each scroll near the end raised an alert. Any other failure still says so.
    @MainActor func testLoadingMoreOfflineSaysNothing() async {
        defer { PagingStub.failure.withLock { $0 = nil } }
        let state = AccountState(account: client.account)
        let store = IssueListStore()
        var filters = ListFilters()
        filters.text = "project = LONGLIST"
        await store.load(filters, accounts: [state])
        XCTAssertEqual(store.rows.count, 5000)
        for code in [URLError.Code.notConnectedToInternet, .cancelled] {
            PagingStub.failure.withLock { $0 = code }
            await store.loadMore()?.value
            XCTAssertNil(store.error)
            XCTAssertEqual(store.rows.count, 5000)
            XCTAssertFalse(store.isLoading)
        }
        PagingStub.failure.withLock { $0 = .badServerResponse }
        await store.loadMore()?.value
        XCTAssertNotNil(store.error)
        PagingStub.failure.withLock { $0 = nil }
        await store.loadMore()?.value
        XCTAssertEqual(store.rows.count, 5076)
    }

    /// The first comment page goes out beside the issue; the pages after it are asked for once each, and the thread
    /// is whole and oldest first.
    func testAnIssueComesWithEveryCommentEachPageAskedOnce() async throws {
        let issue = try await client.issue("P-1")
        XCTAssertEqual(issue.fields.comment?.comments.map(\.id), (1...250).map(String.init))
        XCTAssertEqual(issue.fields.comment?.total, 250)
        XCTAssertEqual(
            PagingStub.asked.withLock { $0.filter { $0.hasPrefix("comment") }.sorted() },
            ["comment 0", "comment 100", "comment 200"])
    }

    @MainActor private func boardSeven() async -> BoardStore {
        let store = BoardStore()
        store.board = Board(id: 7, name: "7", type: "kanban")
        await store.loadIssues(client)
        XCTAssertEqual(store.issues.count, 250)
        return store
    }

    @MainActor func testRefreshBoardOnlyLoadsTheCurrentBoardsCards() async throws {
        let session = Session(accounts: [])
        let state = AccountState(account: client.account)
        defer { DiskCache.remove(state.account) }
        let store = BoardStore()
        store.restore(state, project: "QA")
        store.isLoading = false
        store.board = Board(id: 7, name: "7", type: "kanban")
        store.config = BoardConfiguration(type: "kanban", columnConfig: .init(columns: []))
        let command = RefreshCommand.board(store)
        XCTAssertEqual(command.title, "Refresh Board")
        XCTAssertNotEqual(command, .board(BoardStore()))
        command.run(in: session)
        command.run(in: session)
        await waitFor { store.issues.count == 250 }
        XCTAssertEqual(store.manualRefreshes, 1)
        XCTAssertEqual(PagingStub.asked.withLock { $0 }, ["issue 0", "issue 0"])
        XCTAssertEqual(session.reloadTick, 0)
        XCTAssertEqual(session.listTick, 0)
    }

    /// CON-330: a board picked whose configuration fails no longer shows the last board's cards under its name.
    @MainActor func testABoardWhoseConfigurationFailsDropsTheLastBoardsCards() async {
        let store = await boardSeven()
        store.board = Board(id: 8, name: "8", type: "kanban")
        await store.loadBoard(client)
        XCTAssertTrue(store.issues.isEmpty)
        XCTAssertNotNil(store.error)
        XCTAssertFalse(store.isLoading)
    }

    /// CON-330: nor one whose cards fail after its configuration came.
    @MainActor func testABoardWhoseCardsFailDropsTheLastBoardsCards() async {
        let store = await boardSeven()
        store.board = Board(id: 9, name: "9", type: "kanban")
        await store.loadBoard(client)
        XCTAssertTrue(store.issues.isEmpty)
        XCTAssertEqual(store.columns.map(\.name), ["To Do"])
        XCTAssertNotNil(store.error)
    }

    /// CON-330: nor a sprint whose cards fail, the last sprint's; the same sprint failing to refresh keeps them.
    @MainActor func testASprintWhoseCardsFailDropsTheLastSprintsCards() async throws {
        func sprint(_ id: Int) throws -> Sprint {
            try JSONDecoder().decode(Sprint.self, from: Data(#"{"id":\#(id),"name":"S","state":"active"}"#.utf8))
        }
        let store = BoardStore()
        store.board = Board(id: 7, name: "7", type: "scrum")
        store.sprint = try sprint(4)
        await store.loadIssues(client)
        XCTAssertEqual(store.issues.count, 250)
        store.sprint = try sprint(5)
        await store.loadIssues(client)
        XCTAssertTrue(store.issues.isEmpty)
        XCTAssertNotNil(store.error)
    }

    /// CON-330: a menu's write over more than one search page refreshes every card it touched, 50 a request.
    @MainActor func testARefreshTakesEveryCardOfALargeSelection() async {
        let store = await boardSeven()
        await store.refresh((1...120).map { "P-\($0)" }, client: client)
        XCTAssertEqual(store.issues.prefix(120).map(\.fields.summary), Array(repeating: "fresh", count: 120))
        XCTAssertEqual(store.issues[120].fields.summary, "s")
        XCTAssertEqual(store.issues.count, 250)
        XCTAssertEqual(PagingStub.asked.withLock { $0.filter { $0.hasPrefix("jql") }.count }, 3)
        XCTAssertNil(store.error)
    }

    /// CON-330: a refresh that lands after a reload went out leaves the reload's cards alone.
    @MainActor func testARefreshLandingAfterAReloadIsDropped() async throws {
        let store = await boardSeven()
        let client = client
        let refresh = Task { await store.refresh(["P-1"], client: client) }
        await waitFor { PagingStub.asked.withLock { $0.contains("jql 0") } }
        await store.loadIssues(client)  // done well before the refresh's answer, 300 ms after it was asked
        await refresh.value
        XCTAssertEqual(store.issues.first?.fields.summary, "s")
        XCTAssertEqual(store.issues.count, 250)
    }

    private func card(_ key: String, status: String = "1", parent: String? = nil, subtask: Bool = false) throws
        -> Issue
    {
        let up = parent.map { #","parent":{"id":"0","key":"\#($0)","fields":{"summary":"p"}}"# } ?? ""
        let json = #"""
            {"id":"\#(key)","key":"\#(key)","fields":{"summary":"s",\#
            "status":{"id":"\#(status)","name":"S","statusCategory":{"key":"new","name":"To Do"}},\#
            "issuetype":{"id":"1","name":"T","subtask":\#(subtask)}\#(up)}}
            """#
        return try client.decoder.decode(Issue.self, from: Data(json.utf8))
    }

    /// CON-314: the board laid out once a pass gives each lane and column the cards the column filter gives them.
    @MainActor func testLanesHoldEachColumnsCardsAsTheColumnFilterDoes() throws {
        let store = BoardStore()
        let columns = [
            BoardConfiguration.Column(name: "To Do", statuses: [.init(id: "1")], min: nil, max: nil),
            BoardConfiguration.Column(name: "Done", statuses: [.init(id: "3")], min: nil, max: nil),
        ]
        store.config = BoardConfiguration(type: "kanban", columnConfig: .init(columns: columns))
        XCTAssertEqual(store.lanes(.none).first?.columns.count, 2, "an empty board still draws its columns")
        XCTAssertTrue(store.lanes(.parent).isEmpty)
        store.issues = try [
            card("E-1"), card("A-1", parent: "E-1"), card("A-2", status: "3", parent: "E-1"),
            card("A-3", parent: "A-1", subtask: true), card("B-1", status: "9"),
        ]
        let onBoard = Set(store.issues.map(\.key))
        func cards(_ list: [Issue], fold: Bool) -> [[String]] {
            columns.map { column in
                list.filter { i in
                    column.statuses.contains { $0.id == i.fields.status.id }
                        && !(fold && i.fields.issuetype.isSubtask && onBoard.contains(i.fields.parent?.key ?? ""))
                }.map(\.key)
            }
        }
        for s in Swimlanes.allCases {
            let laid = store.lanes(s)
            let fold = s != .parent
            let keys = laid.map { $0.columns.map { $0.map(\.key) } }
            let filtered =
                s == .none
                ? [cards(store.issues, fold: true)] : s.lanes(store.issues).map { cards($0.issues, fold: fold) }
            XCTAssertEqual(keys, filtered, "\(s)")
        }
        let parent = store.lanes(.parent)
        XCTAssertEqual(parent.map(\.id), ["E-1", "A-1", "none"])
        XCTAssertEqual(parent.prefix(2).map(\.title), ["E-1  p", "A-1  p"])
        XCTAssertEqual(
            parent.map { $0.columns.map { $0.map(\.key) } }, [[["A-1"], ["A-2"]], [["A-3"], []], [["E-1"], []]])
        XCTAssertEqual(BoardView.grid(parent, columns: 2), [["A-1", "A-3", "E-1"], ["A-2"]])
        XCTAssertEqual(BoardView.grid(store.lanes(.none), columns: 2), [["E-1", "A-1"], ["A-2"]], "A-3 folds")
    }

    @MainActor func testSwimlaneLayoutPlacesAMovingCardInEveryMatchingColumnOnce() async throws {
        let store = BoardStore()
        let start = BoardConfiguration.Column(name: "To Do", statuses: [.init(id: "1")], min: nil, max: nil)
        let done = BoardConfiguration.Column(
            name: "Done", statuses: [.init(id: "3"), .init(id: "3")], min: nil, max: nil)
        let alsoDone = BoardConfiguration.Column(name: "Also Done", statuses: [.init(id: "3")], min: nil, max: nil)
        store.config = BoardConfiguration(type: "kanban", columnConfig: .init(columns: [start, done, alsoDone]))
        let issue = try card("A-1", parent: "P-1")
        let finished = try card("A-1", status: "3", parent: "P-1").fields.status
        store.issues = [issue]
        let state = AccountState(account: client.account)
        let move = try XCTUnwrap(
            store.move(issue, to: done, state: state) { status in
                store.issues[0].fields.status = status
            } finish: {
            } transfer: { _ in
                finished
            })
        let pending = try XCTUnwrap(store.lanes(.parent).first)
        XCTAssertEqual(pending.issues.map(\.key), ["A-1"])
        XCTAssertEqual(pending.columns.map { $0.map(\.key) }, [[], ["A-1"], ["A-1"]])
        await move.value
        XCTAssertEqual(store.lanes(.parent).first?.columns.map { $0.map(\.key) }, [[], ["A-1"], ["A-1"]])
    }

    /// CON-330: a clone asks for the issue once, with only the fields it copies; no comment or work-log pages.
    func testACloneAsksForJustTheFieldsItCopies() async throws {
        let issue = try await client.cloneSource("C-1")
        XCTAssertEqual(issue.key, "C-1")
        XCTAssertEqual(PagingStub.asked.withLock { $0 }, ["C-1 0"])
        let fields = Set((PagingStub.fieldsAsked.withLock { $0["C-1"] } ?? "").split(separator: ","))
        XCTAssertEqual(
            fields,
            ["summary", "description", "status", "issuetype", "assignee", "priority", "labels", "parent", "attachment"])
        let server = JiraClient(
            account: Account(site: URL(string: "https://jira.example.com")!, email: "", token: "t"),
            epics: EpicFields(link: "customfield_10008", name: nil, type: "10000"))
        let serverFields = server.cloneFields.split(separator: ",")
        XCTAssertTrue(serverFields.contains("customfield_10008"), "a Server epic link is the clone's parent")
        XCTAssertFalse(serverFields.contains("comment") || serverFields.contains("worklog"))
    }

    /// CON-330: Jira clamps the 100 asked to 40; the history is still whole, newest first, each page asked once.
    func testAChangelogClampedByJiraComesWholeEachPageOnce() async throws {
        let groups = try await client.changelog("CL-1")
        XCTAssertEqual(groups.map(\.id), (0..<250).reversed().map(String.init))
        let starts = PagingStub.asked.withLock { $0.filter { $0.hasPrefix("changelog ") } }
            .compactMap { Int($0.dropFirst("changelog ".count)) }.sorted()
        XCTAssertEqual(starts, Array(stride(from: 0, to: 250, by: 40)))
    }

    func testWorkLogsPastTheFirstPageComeWholeEachPageOnce() async throws {
        let page = try await client.issue("W-1").fields.worklog
        XCTAssertEqual(page?.worklogs.map(\.id), (0..<100).map(String.init))
        XCTAssertEqual(page?.total, 100)
        XCTAssertEqual(
            PagingStub.asked.withLock { $0.filter { $0.hasPrefix("worklog") } }, ["worklog 0", "worklog 60"])
    }

    private final class Tally: Sendable {
        /// Requests in flight, the most at once, every `startAt` asked.
        let state = Mutex<(now: Int, peak: Int, starts: [Int])>((0, 0, []))
    }

    /// 250 changes in memory, served from `start` `size(start)` at a time with the `total` given.
    private func pagedFixture(total: Int?, tally: Tally, size: @escaping @Sendable (Int) -> Int) async throws
        -> [ChangeGroup]
    {
        let all = (0..<250).map {
            ChangeGroup(id: "\($0)", author: nil, created: Date(timeIntervalSince1970: Double($0)), items: [])
        }
        return try await JiraClient.pagedChangelog(width: 4) { start in
            tally.state.withLock {
                $0.now += 1
                $0.peak = max($0.peak, $0.now)
                $0.starts.append(start)
            }
            try await Task.sleep(for: .milliseconds(5))
            tally.state.withLock { $0.now -= 1 }
            let end = min(start + size(start), all.count)
            return ChangelogPage(
                values: start < end ? Array(all[start..<end]) : [], isLast: end >= all.count, total: total)
        }
    }

    /// Pages clamped unevenly leave gaps that are asked for; nothing dropped or doubled, at most four at once.
    func testParallelChangelogPagesStitchInOrderWhateverTheClamp() async throws {
        let tally = Tally()
        let groups = try await pagedFixture(total: 250, tally: tally) { $0 == 0 ? 40 : 25 + $0 % 16 }
        XCTAssertEqual(groups.map(\.id), (0..<250).map(String.init))
        let (peak, starts) = tally.state.withLock { ($0.peak, $0.starts) }
        XCTAssertLessThanOrEqual(peak, 4)
        XCTAssertGreaterThan(peak, 1, "the pages after the first go out together")
        XCTAssertEqual(Set(starts).count, starts.count, "no page asked twice")
    }

    /// No total, or one short of the truth: one page after another until Jira says it is the last.
    func testAChangelogWithoutAUsableTotalPagesSerially() async throws {
        let tally = Tally()
        let groups = try await pagedFixture(total: nil, tally: tally) { _ in 40 }
        XCTAssertEqual(groups.map(\.id), (0..<250).map(String.init))
        XCTAssertEqual(tally.state.withLock { $0.starts }, Array(stride(from: 0, to: 250, by: 40)))
        XCTAssertEqual(tally.state.withLock { $0.peak }, 1)
        let short = Tally()
        let more = try await pagedFixture(total: 100, tally: short) { _ in 40 }
        XCTAssertEqual(more.map(\.id), (0..<250).map(String.init))
        let long = Tally()
        let fewer = try await pagedFixture(total: 400, tally: long) { _ in 40 }
        XCTAssertEqual(fewer.map(\.id), (0..<250).map(String.init), "a total past the end adds nothing")
    }

    /// The idle pass measures the rows under the window first, in order, then those above it, nearest first.
    func testTheThreadMeasuresUnderTheWindowFirst() {
        var pending = Array(0..<10)
        var order: [Int] = []
        while !pending.isEmpty { order.append(pending.remove(at: CommentThreadView.nextToMeasure(pending, anchor: 4))) }
        XCTAssertEqual(order, [4, 5, 6, 7, 8, 9, 3, 2, 1, 0])
        XCTAssertEqual(CommentThreadView.nextToMeasure([1, 3], anchor: 9), 1)
        XCTAssertEqual(CommentThreadView.nextToMeasure([5, 7], anchor: 0), 0)
    }

    /// The comment pages that land after the issue's newest 100 are measured off the scroll, as the first ones are,
    /// not as each comes into view (CON-262).
    @MainActor func testCommentsLandingLaterAreMeasuredBeforeTheyScrollIn() async throws {
        func comments(_ n: Int) -> [Comment] {
            (1...n).map { i in
                let text = ADFNode(type: "text", text: String(repeating: "word ", count: i % 40 + 1))
                return Comment(
                    id: "\(i)", author: nil,
                    body: ADFNode(type: "doc", version: 1, content: [ADFNode(type: "paragraph", content: [text])]),
                    created: Date(timeIntervalSince1970: 0), updated: Date(timeIntervalSince1970: 0), parentId: nil)
            }
        }
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 600, height: 400), styleMask: [.titled], backing: .buffered,
            defer: true)
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        let thread = CommentThreadView(frame: NSRect(x: 0, y: 0, width: 600, height: 4000))
        scroll.documentView = thread
        window.contentView = scroll
        func show(_ c: [Comment]) {
            thread.update(
                comments: c, newestFirst: false, attachments: [], meID: nil, editingID: nil, replyingTo: nil,
                editor: { _, _ in AnyView(EmptyView()) }, replier: { _, _ in AnyView(EmptyView()) })
            thread.layoutSubtreeIfNeeded()
        }
        func settled() async throws -> Int {
            for _ in 0..<250 where thread.unmeasured > 0 { try await Task.sleep(for: .milliseconds(20)) }
            return thread.unmeasured
        }
        show(Array(comments(250).suffix(100)))
        let first = try await settled()
        XCTAssertEqual(first, 0)
        show(comments(250))
        XCTAssertGreaterThan(thread.unmeasured, 0)
        let all = try await settled()
        XCTAssertEqual(all, 0)
        // A reversal with offscreen work queued must draw the new viewport immediately.
        thread.setFrameSize(NSSize(width: 600, height: thread.height))
        for y in [thread.height / 2, 0, thread.height * 0.8, 0] {
            let before = thread.subviews.count { $0 is CommentRowView }
            scroll.contentView.scroll(to: NSPoint(x: 0, y: y))
            scroll.reflectScrolledClipView(scroll.contentView)
            thread.layoutSubtreeIfNeeded()
            let made = thread.subviews.compactMap { $0 as? CommentRowView }
            let used = made.filter { !$0.isHidden }
            XCTAssertLessThanOrEqual(made.count, max(before, used.count), "A jump should reuse the rows it left")
            let rows = used.filter { $0.frame.intersects(scroll.contentView.bounds) }
            XCTAssertFalse(rows.isEmpty)
            if y == 0 { XCTAssertTrue(rows.contains { $0.key?.id == "1" }) }
        }
        // A retained row can change without moving, even before Jira assigns a new modification date.
        let firstRow = try XCTUnwrap(thread.subviews.compactMap { $0 as? CommentRowView }.first { $0.key?.id == "1" })
        var edited = comments(250)
        edited[0].body = .document(markdown: "Replacement text")
        show(edited)
        XCTAssertEqual(firstRow.subviews.compactMap { $0 as? NSTextView }.first?.string, "Replacement text")
        show([])
        await Task.yield()
        XCTAssertTrue(thread.subviews.compactMap { $0 as? CommentRowView }.allSatisfy(\.isHidden))
        withExtendedLifetime(window) {}
    }
}
