import AppKit
import SwiftUI
import Synchronization
import XCTest

@testable import Conductor

final class RefreshRegressionTests: XCTestCase {
    @MainActor func testGeneratedSortKeepsJirasKeyOrderWhenThePreviousSortDisagrees() async throws {
        URLProtocol.registerClass(RefreshStub.self)
        defer { URLProtocol.unregisterClass(RefreshStub.self) }

        for host in RefreshStub.hosts {
            let state = AccountState(account: Account(site: URL(string: "https://\(host)")!, email: "e", token: "t"))
            func row(_ number: Int, id: Int) throws -> ListRow {
                let issue = try state.client.decoder.decode(
                    Issue.self,
                    from: Data(
                        #"{"id":"\#(id)","key":"QA-\#(number)","fields":{"summary":"s","status":{"id":"1","name":"To Do","statusCategory":{"key":"new","name":"To Do"}},"issuetype":{"id":"1","name":"Task"},"priority":{"id":"3","name":"Medium"}}}"#
                            .utf8))
                return ListRow(issue: issue, state: state)
            }
            // The previous sort had QA-9 first, and QA-11 joined on this refresh.
            let old = [try row(9, id: 700), try row(10, id: 900)]
            let new = try row(11, id: 400)
            for field in [ListFilters.Sort.Field.status, .type, .priority] {
                for descending in [false, true] {
                    let sort = ListFilters.Sort(field: field, descending: descending)
                    let filters = ListFilters(project: "QA", sort: sort)
                    let sweep = try await state.client.keys(jql: filters.jql, limit: 50)
                    XCTAssertEqual(sweep.keys, ["QA-11", "QA-10", "QA-9"])
                    XCTAssertFalse(sweep.more)
                    let local = (old + [new]).sorted { sort.areInOrder($0.issue, $1.issue) }.map(\.issue.key)
                    XCTAssertEqual(local, sweep.keys)
                    let refreshed = IssueListStore.synced(sweep.keys, rows: old, changed: [new], sort: sort)
                    XCTAssertEqual(refreshed.map(\.issue.key), sweep.keys, "\(host) \(sort.clause)")
                    let raw = IssueListStore.synced(sweep.keys, rows: old, changed: [new], sort: sort, rawJQL: true)
                    XCTAssertEqual(raw.map(\.issue.key), ["QA-9", "QA-10", "QA-11"])
                }
            }
        }
    }

    func testOnlyTheIssueEndpointCanSayTheIssueIsMissing() async throws {
        URLProtocol.registerClass(RefreshStub.self)
        defer { URLProtocol.unregisterClass(RefreshStub.self) }

        for host in RefreshStub.hosts {
            let client = JiraClient(account: Account(site: URL(string: "https://\(host)")!, email: "e", token: "t"))
            do {
                _ = try await client.issue("QA-10")
                XCTFail("The issue endpoint returned 404")
            } catch let error as JiraClient.IssueNotFound {
                XCTAssertEqual(error.error.status, 404)
            }
            for (key, resource) in [("QA-11", "comment"), ("QA-12", "worklog")] {
                do {
                    _ = try await client.issue(key)
                    XCTFail("The \(resource) page returned 404")
                } catch let error as JiraError {
                    XCTAssertEqual(error.status, 404)
                    XCTAssertEqual(error.messages, ["Missing \(resource)"])
                }
            }
        }
    }

    @MainActor func testRefreshUpdatesTheExistingCommentRowsAge() async throws {
        let store = IssueDetailStore()
        let created = Date(timeIntervalSince1970: 0)
        let comment = Comment(
            id: "1", author: nil, body: ADFNode(type: "doc", version: 1, content: []), created: created,
            updated: created, parentId: nil)
        let thread = CommentThread(
            comments: [comment], newestFirst: true, attachments: [], meID: nil, editingID: nil, replyingTo: nil,
            editor: { _, _ in AnyView(EmptyView()) }, replier: { _, _ in AnyView(EmptyView()) }, onEdit: { _ in },
            onDelete: { _ in }, onReply: { _ in }, onPreview: { _ in }, loadImage: { _, _ in nil }, client: nil,
            store: store)
        let window = NSWindow(
            contentRect: NSRect(x: -30_000, y: -30_000, width: 400, height: 300), styleMask: [.titled],
            backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let hosted = NSHostingView(rootView: thread.frame(width: 350))
        window.contentView = hosted
        window.orderFrontRegardless()
        defer { window.close() }

        func first<T: NSView>(_ type: T.Type, in view: NSView) -> T? {
            (view as? T) ?? view.subviews.lazy.compactMap { first(type, in: $0) }.first
        }
        var row: CommentRowView?
        for _ in 0..<40 where row == nil {
            hosted.layoutSubtreeIfNeeded()
            row = first(CommentRowView.self, in: hosted)
            if row == nil { try await Task.sleep(for: .milliseconds(25)) }
        }
        let existing = try XCTUnwrap(row)
        let label = try XCTUnwrap(
            existing.subviews.compactMap { $0 as? NSTextField }.first { $0.toolTip == created.formatted() })
        let age = relativeTime(created)
        XCTAssertEqual(label.stringValue, age)
        // Put a stale age into the live label instead of waiting for the clock to reach its next displayed unit.
        label.stringValue = "stale age"
        store.shown += 1
        for _ in 0..<40 where label.stringValue != age { try await Task.sleep(for: .milliseconds(25)) }
        XCTAssertTrue(existing === first(CommentRowView.self, in: hosted))
        XCTAssertEqual(label.stringValue, age)
    }

    /// An issue changed outside the app went unseen until Refresh (CON-452). The page asks Jira for the issue's stamp,
    /// one small request, and loads again only when it moved.
    @MainActor func testAPageLoadsAgainOnlyWhenTheIssueChangedOutsideTheApp() async throws {
        URLProtocol.registerClass(OutsideStub.self)
        defer { URLProtocol.unregisterClass(OutsideStub.self) }
        OutsideStub.jira.withLock { $0 = .init() }
        func asked() -> [Int] { OutsideStub.jira.withLock { [$0.loads, $0.stamps, $0.childSearches] } }
        let state = AccountState(
            account: Account(site: URL(string: "https://outside.atlassian.net")!, email: "e", token: "t"))
        let store = IssueDetailStore()
        await store.load(state, key: "QA-1")
        XCTAssertEqual(store.issue?.fields.summary, "first")
        XCTAssertEqual(asked(), [1, 0, 1])

        // Nothing changed: the stamp alone, and the page keeps the very issue it shows.
        let shown = store.shown
        await store.check(state, key: "QA-1", children: false)
        XCTAssertEqual(asked(), [1, 1, 1])
        XCTAssertEqual(store.shown, shown)

        // An edit, a comment or a watcher moves `updated`.
        OutsideStub.jira.withLock { ($0.updated, $0.summary) = ("2026-12-30T11:00:00.000+0000", "second") }
        await store.check(state, key: "QA-1", children: false)
        XCTAssertEqual(asked(), [2, 2, 2])
        XCTAssertEqual(store.issue?.fields.summary, "second")

        // A subtask renamed moves only its ref.
        OutsideStub.jira.withLock { $0.subtask = "renamed" }
        await store.check(state, key: "QA-1", children: false)
        XCTAssertEqual(asked(), [3, 3, 3])
        XCTAssertEqual(store.issue?.fields.subtasks?.first?.fields.summary, "renamed")

        // An epic's children move nothing of the epic: they are asked for as the app comes back, without a load.
        OutsideStub.jira.withLock { $0.children = ["QA-3"] }
        await store.check(state, key: "QA-1", children: false)
        XCTAssertEqual(asked(), [3, 4, 3])
        XCTAssertEqual(store.children.map(\.key), [])
        await store.check(state, key: "QA-1", children: true)
        XCTAssertEqual(asked(), [3, 5, 4])
        XCTAssertEqual(store.children.map(\.key), ["QA-3"])

        // Deleted in Jira: the page says so, as a load does.
        OutsideStub.jira.withLock { $0.gone = true }
        await store.check(state, key: "QA-1", children: false)
        XCTAssertTrue(store.gone)
    }

    /// A comment written elsewhere lands above the one being read, newest first. The page takes it as the app comes
    /// back, and the row being read stays where it is (CON-452).
    @MainActor func testACommentFromOutsideLeavesTheRowBeingReadInPlace() async throws {
        URLProtocol.registerClass(OutsideStub.self)
        defer { URLProtocol.unregisterClass(OutsideStub.self) }
        OutsideStub.jira.withLock {
            $0 = .init()
            $0.comments = 40
        }
        let order = UserDefaults.standard.object(forKey: "commentsNewestFirst")
        UserDefaults.standard.set(true, forKey: "commentsNewestFirst")
        defer { UserDefaults.standard.set(order, forKey: "commentsNewestFirst") }
        let state = AccountState(
            account: Account(site: URL(string: "https://outside.atlassian.net")!, email: "e", token: "t"))
        let store = IssueDetailStore()
        let page = IssueDetailView(
            target: IssueTarget(accountID: state.id, key: "QA-1"), writes: state.writes, open: { _ in },
            embedded: true, store: store)
        let window = NSWindow(
            contentRect: NSRect(x: -30_000, y: -30_000, width: 610, height: 770), styleMask: [.titled],
            backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: page.environment(Session(accounts: [])).environment(\.jira, state))
        window.contentView = host
        window.orderFrontRegardless()
        defer { window.close() }
        func views<V: NSView>(_ v: NSView, _: V.Type) -> [V] {
            ((v as? V).map { [$0] } ?? []) + v.subviews.flatMap { views($0, V.self) }
        }
        func settle(_ done: () -> Bool) async throws {
            for _ in 0..<200 where !done() {
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(25))
            }
            XCTAssertTrue(done())
            // The thread's height reaches the page a turn after its rows are measured.
            for _ in 0..<8 {
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(25))
            }
        }
        func count() -> Int { store.issue?.fields.comment?.comments.count ?? 0 }
        try await settle { count() == 40 && views(host, CommentThreadView.self).first?.unmeasured == 0 }
        let thread = try XCTUnwrap(views(host, CommentThreadView.self).first)
        let scroll = try XCTUnwrap(thread.enclosingScrollView)
        let clip = scroll.contentView
        func top() -> CGFloat { thread.convert(clip.bounds, from: clip).minY }

        // Into the middle of the thread, and the first whole row there.
        clip.setBoundsOrigin(NSPoint(x: clip.bounds.minX, y: clip.bounds.minY + thread.bounds.midY - top()))
        scroll.reflectScrolledClipView(clip)
        try await settle { thread.unmeasured == 0 }
        XCTAssertEqual(top(), thread.bounds.midY, accuracy: 1)
        func rows() -> [CommentRowView] { views(thread, CommentRowView.self).filter { !$0.isHidden } }
        let read = try XCTUnwrap(rows().filter { $0.frame.minY >= top() }.min { $0.frame.minY < $1.frame.minY })
        let id = try XCTUnwrap(read.key?.id)
        let place = read.frame.minY - top()

        // Where the row is at the end of every pass of the run loop, after AppKit's layout and drawing: it must not
        // be seen anywhere else on the way, not only end up in place.
        var seen: [CGFloat] = []
        let watch = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue, true, .max) {
            _, _ in
            MainActor.assumeIsolated {
                if let row = rows().first(where: { $0.key?.id == id }) { seen.append(row.frame.minY - top()) }
            }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), watch, .commonModes)
        defer { CFRunLoopRemoveObserver(CFRunLoopGetMain(), watch, .commonModes) }
        OutsideStub.jira.withLock { ($0.comments, $0.updated) = (41, "2026-12-30T11:00:00.000+0000") }
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
        for _ in 0..<200 where count() != 41 || thread.unmeasured != 0 { try await Task.sleep(for: .milliseconds(25)) }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(thread.comments.first?.id, "41", "the new comment is above the one being read")
        XCTAssertEqual(thread.frame.height, thread.height, "the page has the thread's new height")
        XCTAssertGreaterThan(seen.count, 5)
        XCTAssertEqual(seen.min() ?? 0, place, accuracy: 0.5)
        XCTAssertEqual(seen.max() ?? 0, place, accuracy: 0.5)
    }
}

/// A Cloud site whose one epic, QA-1, changes between requests.
private final class OutsideStub: URLProtocol, @unchecked Sendable {
    struct Jira {
        var (updated, summary, subtask) = ("2026-12-30T10:00:00.000+0000", "first", "sub")
        var children: [String] = []
        var comments = 0
        var gone = false
        /// Requests for the full record, for the stamp and for the children.
        var (loads, stamps, childSearches) = (0, 0, 0)
    }
    static let jira = Mutex(Jira())
    override class func canInit(with request: URLRequest) -> Bool { request.url?.host() == "outside.atlassian.net" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let url = request.url!
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let fields = query.first { $0.name == "fields" }?.value ?? ""
        let (status, body): (Int, String) = Self.jira.withLock { j in
            let type =
                #""status":{"id":"1","name":"To Do","statusCategory":{"key":"new","name":"To Do"}},"issuetype":{"id":"2","name":"Epic","hierarchyLevel":1}"#
            let stamp = fields == "updated,watches,subtasks,issuelinks"
            if url.path().hasSuffix("/issue/QA-1"), stamp || fields.hasPrefix("summary,") {
                if stamp { j.stamps += 1 } else { j.loads += 1 }
                guard !j.gone else { return (404, "{}") }
                let moved =
                    #""updated":"\#(j.updated)","subtasks":[{"id":"2","key":"QA-2","fields":{"summary":"\#(j.subtask)"}}]"#
                let rest =
                    stamp
                    ? "" : #","summary":"\#(j.summary)",\#(type),"comment":{"comments":[],"total":\#(j.comments)}"#
                return (200, #"{"id":"1","key":"QA-1","fields":{\#(moved)\#(rest)}}"#)
            }
            if url.path().hasSuffix("/issue/QA-1/comment") {
                let rows = (1...max(1, j.comments)).prefix(j.comments).map { n in
                    let at = "2026-12-01T10:\(n < 10 ? "0" : "")\(n):00.000+0000"
                    let text = String(repeating: "Comment \(n) says a few words. ", count: 1 + n % 5)
                    return
                        #"{"id":"\#(n)","created":"\#(at)","updated":"\#(at)","body":{"type":"doc","version":1,"content":[{"type":"paragraph","content":[{"type":"text","text":"\#(text)"}]}]}}"#
                }
                return (200, #"{"comments":[\#(rows.joined(separator: ","))],"total":\#(j.comments)}"#)
            }
            if url.path().hasSuffix("/search/jql") {
                let jql = query.first { $0.name == "jql" }?.value ?? ""
                guard jql.hasPrefix("parent in") else { return (200, #"{"issues":[],"isLast":true}"#) }
                j.childSearches += 1
                let rows = j.children.map { #"{"id":"\#($0)","key":"\#($0)","fields":{"summary":"child",\#(type)}}"# }
                return (200, #"{"issues":[\#(rows.joined(separator: ","))],"isLast":true}"#)
            }
            return (404, "{}")
        }
        client?.urlProtocol(
            self, didReceive: HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!,
            cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

private final class RefreshStub: URLProtocol {
    static let hosts = ["refresh.atlassian.net", "refresh.invalid"]
    override class func canInit(with request: URLRequest) -> Bool { hosts.contains(request.url?.host() ?? "") }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let url = request.url!
        let cloud = url.host() == Self.hosts.first
        let path = url.path()
        if path.contains("/issue/") {
            let key = url.lastPathComponent
            let pagination =
                key == "QA-11" ? #""comment":{"comments":[],"total":1}"# : #""worklog":{"worklogs":[],"total":1}"#
            switch key {
            case "QA-11", "QA-12":
                return answer(
                    200,
                    #"{"id":"1","key":"\#(key)","fields":{"summary":"s","status":{"id":"1","name":"To Do","statusCategory":{"key":"new","name":"To Do"}},"issuetype":{"id":"1","name":"Task"},\#(pagination)}}"#
                )
            default:
                return answer(404, #"{"errorMessages":["Missing \#(key)"]}"#)
            }
        }
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let jql = query.first { $0.name == "jql" }?.value ?? ""
        let fields = query.first { $0.name == "fields" }?.value
        let clause = jql.components(separatedBy: " ORDER BY ").last ?? ""
        let statuses =
            cloud
            ? ["statusCategory ASC, status ASC", "statusCategory DESC, status DESC"] : ["status ASC", "status DESC"]
        let sorts = statuses + ["issuetype ASC", "issuetype DESC", "priority ASC", "priority DESC"]
        let matches = sorts.contains { clause == "\($0), key DESC" }
        let expectedPath = cloud ? "/rest/api/3/search/jql" : "/rest/api/2/search"
        let valid = path == expectedPath && fields == "key" && matches
        answer(
            valid ? 200 : 400, #"{"issues":[{"key":"QA-11"},{"key":"QA-10"},{"key":"QA-9"}],"isLast":true,"total":3}"#)
    }

    private func answer(_ status: Int, _ body: String) {
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}
