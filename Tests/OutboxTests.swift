import Synchronization
import XCTest

@testable import Conductor

final class OutboxTests: XCTestCase {
    let target = IssueTarget(accountID: UUID(), key: "QA-14")
    let message = IssueDraft.Message(text: "First @Sam", mentions: ["Sam": "42"])

    func testOnlyDefiniteFailuresOfferOrdinaryRetry() {
        typealias Status = OutboxItem.Delivery
        let offline = URLError(.notConnectedToInternet)
        XCTAssertEqual(Status.failure(offline), .notSent(offline.localizedDescription))
        let invalid = JiraError(status: 400, data: Data(#"{"errors":{"assignee":"Choose another person"}}"#.utf8))
        XCTAssertEqual(Status.failure(invalid), .rejected("Choose another person"))
        XCTAssertEqual(Status.failure(URLError(.networkConnectionLost)), .checking)
        XCTAssertEqual(Status.failure(URLError(.timedOut)), .checking)
        XCTAssertEqual(Status.failure(CancellationError()), .checking)
        for status in [408, 500, 502, 503, 504] {
            XCTAssertEqual(Status.failure(JiraError(status: status, data: Data())), .checking)
        }
    }

    func testSameThreadAndContentEvenForAnOlderComment() throws {
        let user = try JSONDecoder().decode(JiraUser.self, from: Data(#"{"accountId":"A","displayName":"Annie"}"#.utf8))
        let doc = ADFNode.document(markdown: "@Sam [open](https://a.example)\n\n- [x] Done", mentions: ["Sam": "42"])
        func matches(
            _ text: String = "@Sam [open](https://a.example)\n\n- [x] Done", mention: String = "42",
            root: String? = "12", id: String = "20", author: String = "A"
        ) -> Bool {
            let post = Comment(
                id: id, author: user, body: .document(markdown: text, mentions: ["Sam": mention]),
                created: .distantPast, updated: .distantPast, parentId: root)
            return post.matches(author: author, root: "12", body: doc, server: false)
        }
        XCTAssertTrue(matches())
        XCTAssertFalse(matches(mention: "24"))
        XCTAssertFalse(matches(root: nil))
        XCTAssertFalse(matches(root: "13"))
        XCTAssertFalse(matches(id: PendingID.new()))
        XCTAssertFalse(matches(author: "B"))
        XCTAssertFalse(matches("@Sam [open](https://b.example)\n\n- [x] Done"))
        XCTAssertFalse(matches("@Sam [open](https://a.example)\n\n- [ ] Done"))
        let wiki = ADFNode.document(markdown: "Hello **world**")
        XCTAssertTrue(ADFNode.document(wiki: wiki.wiki).sameSubmission(as: wiki, server: true))
    }

    func testTaskTitleAloneCannotConfirmCreation() throws {
        let request = CreateRequest(accountID: target.accountID, projectKey: "QA")
        let type = IssueType(id: "2", name: "Task", iconUrl: nil, subtask: false)
        let draft = CreateDraft(
            request: request, accountID: target.accountID, projectKey: "QA", type: type,
            summary: "Test", text: "The details", labels: ["blue"], parentKey: "QA-1")
        let fields: [String: JSONValue] = [
            "summary": .string(draft.summary), "labels": .array([.string("blue")]),
            "description": try JSONValue(ADFNode.document(markdown: draft.text)),
        ]
        var item = OutboxItem(
            id: request.id, accountID: target.accountID, content: .create(draft, fields: fields),
            date: Date(timeIntervalSinceReferenceDate: 500))
        let json =
            #"{"id":"100","key":"QA-10","fields":{"project":{"id":"1","name":"QA Scratch","key":"QA"},"summary":"Test","created":501,"issuetype":{"name":"Task","id":"2"},"status":{"name":"Done","id":"1","statusCategory":{"name":"Done","key":"done"}},"parent":{"id":"11","key":"QA-1","fields":{"summary":"Parent"}},"labels":["blue"]}}"#
        var issue = try JSONDecoder().decode(Issue.self, from: Data(json.utf8))
        XCTAssertFalse(try item.matches(issue, server: false))
        issue.fields.description = .document(markdown: draft.text)
        XCTAssertTrue(try item.matches(issue, server: false))
        issue.fields.labels = ["red"]
        XCTAssertFalse(try item.matches(issue, server: false))
        issue.fields.labels = ["blue"]
        item.date = .distantPast
        XCTAssertFalse(try item.matches(issue, server: false))
        item.retriedAt = Date(timeIntervalSinceReferenceDate: 500)
        XCTAssertTrue(try item.matches(issue, server: false))
        issue.fields.parent = nil
        XCTAssertFalse(try item.matches(issue, server: false))
    }

    @MainActor func testRefusalLeavesNewTypingAloneUntilEdit() throws {
        let drafts = Drafts.shared
        let box = Outbox.shared
        defer { drafts.forget(account: target.accountID) }
        let session = Session(accounts: [])
        drafts.send(target, text: message.text, mentions: message.mentions)
        drafts.update(target) {
            $0.comment = "Next @Lee"
            $0.commentMentions = ["Lee": "9"]
        }
        drafts.failedMessage(target, root: nil, issue: nil, error: URLError(.notConnectedToInternet), session: session)
        drafts.sent(target, ok: false)
        XCTAssertEqual(drafts[target].comment, "Next @Lee")
        XCTAssertNil(drafts[target].pendingComment)
        let item = try XCTUnwrap(box.message(target, root: nil, body: message.document))
        XCTAssertNil(box.message(target, root: "7", body: message.document))
        XCTAssertNil(box.message(IssueTarget(accountID: UUID(), key: target.key), root: nil, body: message.document))
        XCTAssertEqual(box.edit(item), .message(target, root: nil))
        XCTAssertNil(box.edit(item))
        XCTAssertEqual(drafts[target].comment, "First @Sam\n\nNext @Lee")
        XCTAssertEqual(drafts[target].commentMentions, ["Sam": "42", "Lee": "9"])
        XCTAssertNil(box.message(target, root: nil, body: message.document))
    }

    @MainActor func testReplyGoesBackToItsOwnThreadWithMentions() throws {
        let drafts = Drafts.shared
        defer { drafts.forget(account: target.accountID) }
        drafts.sendReply(target, root: "142", message: message)
        drafts.failedMessage(
            target, root: "142", issue: nil, error: URLError(.networkConnectionLost), session: Session(accounts: []))
        drafts.sentReply(target, ok: false)
        XCTAssertNil(drafts[target].mark)
        let item = try XCTUnwrap(Outbox.shared.message(target, root: "142", body: message.document))
        XCTAssertEqual(item.delivery, .waiting)
        XCTAssertEqual(Outbox.shared.edit(item), .message(target, root: "142"))
        XCTAssertEqual(drafts[target].replies?["142"], message)
        XCTAssertEqual(drafts[target].comment, "")
    }

    @MainActor func testReceiptsBelongOnlyToTheSelectedRowAndNeverCount() {
        let box = Outbox.shared
        defer { box.forget(account: target.accountID) }
        let selection = OutboxSelection()
        let before = box.items.count
        var item = OutboxItem(
            accountID: target.accountID, content: .message(key: target.key, root: nil, message: message))
        box.add(item)
        let other = OutboxItem(
            accountID: target.accountID, content: .message(key: target.key, root: "2", message: message))
        box.add(other)
        selection.id = item.id
        selection.keep(other)
        XCTAssertNil(selection.receipt)
        item.retriedAt = .now
        item.delivery = .posted(key: target.key, date: .now, existing: true)
        selection.keep(item)
        box.remove(item.id)
        XCTAssertEqual(box.items.count, before + 1)
        XCTAssertEqual(selection.rows.prefix(2).map(\.id), [other.id, item.id])
        XCTAssertEqual(selection.selected, item)
        selection.id = other.id
        XCTAssertNil(selection.receipt)
        XCTAssertEqual(selection.rows, box.items)
        selection.keep(other)
        box.remove(other.id)
        XCTAssertEqual(box.items.count, before)
        selection.id = nil
        XCTAssertNil(selection.selected)
    }

    @MainActor func testRestartAndAccountRemovalPreserveOnlyTheRightForms() throws {
        let name = "test." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer {
            UserDefaults.standard.removePersistentDomain(forName: name)
            Drafts.shared.forget(account: target.accountID)
        }
        let box = Outbox(defaults: defaults)
        let request = CreateRequest(accountID: target.accountID, projectKey: "QA")
        let draft = CreateDraft(
            request: request, accountID: target.accountID, projectKey: "QA", summary: "Task",
            text: message.text, mentions: message.mentions, labels: ["blue"], parentKey: "QA-2")
        let form = OutboxItem(
            id: request.id, accountID: target.accountID, content: .create(draft, fields: ["summary": .string("Task")]),
            delivery: .rejected("Invalid"))
        let other = OutboxItem(accountID: UUID(), content: .message(key: target.key, root: nil, message: message))
        box.add(form)
        box.add(other)
        let restored = Outbox(defaults: defaults)
        XCTAssertEqual(restored.items, [other, form])
        restored.forget(account: other.accountID)
        XCTAssertEqual(Outbox(defaults: defaults).items, [form])
        XCTAssertEqual(restored.edit(form), .create(request.id))
        var saved = try XCTUnwrap(Drafts.shared.creates.first { $0.id == request.id })
        saved.updated = nil
        XCTAssertEqual(saved, draft)
        XCTAssertTrue(Outbox(defaults: defaults).items.isEmpty)
    }

    @MainActor func testVerificationAndManualResendFindAnOlderPageWithoutWriting() async throws {
        URLProtocol.registerClass(OutboxStub.self)
        defer { URLProtocol.unregisterClass(OutboxStub.self) }
        let account = Account(site: URL(string: "https://outbox.invalid")!, email: "e", token: "t")
        let session = Session(accounts: [account])
        let state = AccountState(account: account)
        state.me = try JSONDecoder().decode(JiraUser.self, from: Data(#"{"accountId":"A","displayName":"Test"}"#.utf8))
        session.attach(state)
        let box = Outbox.shared
        defer { box.forget(account: account.id) }
        let content = OutboxItem.Content.message(
            key: "QA-14", root: nil, message: .init(text: "Same text", mentions: [:]))
        for delivery in [OutboxItem.Delivery.checking, .unconfirmed] {
            OutboxStub.methods.withLock { $0 = [] }
            let item = OutboxItem(accountID: account.id, content: content, delivery: delivery)
            let selection = OutboxSelection()
            selection.id = item.id
            let receipt = box.posted.sink { selection.keep($0) }
            defer { receipt.cancel() }
            if delivery == .checking {
                box.failed(item, error: URLError(.timedOut), session: session)
            } else {
                box.add(item)
                box.retry(item, session: session)
                box.retry(item, session: session)
            }
            for _ in 0..<200 where selection.receipt == nil { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertEqual(OutboxStub.methods.withLock { $0 }, ["GET", "GET"])
            XCTAssertFalse(box.items.contains(where: { $0.id == item.id }))
            guard case .posted("QA-14", _, true) = selection.receipt?.delivery else {
                return XCTFail("Missing receipt")
            }
        }
    }

    @MainActor func testCannotReopenARecoveredTaskUnderAnotherAccount() {
        let other = AccountState(account: Account(site: URL(string: "https://other.invalid")!, email: "e", token: "t"))
        other.projects = [Project(id: "1", key: "QA", name: "QA Scratch", projectTypeKey: nil, avatarUrls: nil)]
        let session = Session(accounts: [other.account])
        session.attach(other)
        let request = CreateRequest(accountID: target.accountID, projectKey: "QA")
        Drafts.shared.set(
            CreateDraft(request: request, accountID: target.accountID, projectKey: "QA", summary: "Private"))
        defer { Drafts.shared.forget(account: target.accountID) }
        let model = CreateIssueModel(request: request, session: session)
        XCTAssertNil(model.state)
        XCTAssertFalse(model.canSubmit)
        XCTAssertEqual(model.summary, "Private")
    }
}

private final class OutboxStub: URLProtocol {
    static let methods = Mutex<[String]>([])
    override class func canInit(with request: URLRequest) -> Bool { request.url?.host() == "outbox.invalid" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        let url = request.url!
        Self.methods.withLock { $0.append(request.httpMethod ?? "") }
        let author = url.query()?.contains("startAt=1") == true ? "A" : "someone-else"
        let data =
            #"{"total":2,"comments":[{"id":"20","author":{"name":"\#(author)","displayName":"Test"},"body":"Same text","created":"2025-01-01T10:20:30.000+0000","updated":"2025-01-01T10:20:30.000+0000"}]}"#
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(data.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}
