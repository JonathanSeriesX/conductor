import AppKit
import SwiftUI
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
