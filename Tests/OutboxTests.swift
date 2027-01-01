import SwiftUI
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
        for failure in [OAuth.Failure.signIn, .save] {
            XCTAssertEqual(Status.failure(failure), .notSent(failure.localizedDescription))
        }
        for status in [408, 500, 502, 503, 504] {
            XCTAssertEqual(Status.failure(JiraError(status: status, data: Data())), .checking)
        }
    }

    func testSameThreadAndContent() throws {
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

    /// CON-503: Cloud leaves `content` out of an empty block, which goes out with an empty one. Comments on QA-910 as
    /// Jira returned them.
    func testAnEmptyBlockIsTheSameWithoutItsContent() throws {
        for (markdown, returned) in [
            (
                "[QA] code\n\n```swift\n```",
                #"{"type":"doc","version":1,"content":[{"type":"paragraph","content":[{"type":"text","text":"[QA] code"}]},{"type":"codeBlock","attrs":{"language":"swift"}}]}"#
            ),
            (
                "| [QA] a | b |\n| --- | --- |\n| 1 |  |",
                #"{"type":"doc","version":1,"content":[{"type":"table","attrs":{"isNumberColumnEnabled":false,"layout":"default"},"content":[{"type":"tableRow","content":[{"type":"tableHeader","attrs":{},"content":[{"type":"paragraph","content":[{"type":"text","text":"[QA] a"}]}]},{"type":"tableHeader","attrs":{},"content":[{"type":"paragraph","content":[{"type":"text","text":"b"}]}]}]},{"type":"tableRow","content":[{"type":"tableCell","attrs":{},"content":[{"type":"paragraph","content":[{"type":"text","text":"1"}]}]},{"type":"tableCell","attrs":{},"content":[{"type":"paragraph"}]}]}]}]}"#
            ),
            (
                "[QA] quote\n\n>",
                #"{"type":"doc","version":1,"content":[{"type":"paragraph","content":[{"type":"text","text":"[QA] quote"}]},{"type":"blockquote","content":[{"type":"paragraph"}]}]}"#
            ),
        ] {
            let post = try JSONDecoder().decode(ADFNode.self, from: Data(returned.utf8))
            XCTAssertTrue(post.sameSubmission(as: .document(markdown: markdown), server: false), markdown)
            XCTAssertFalse(post.sameSubmission(as: .document(markdown: markdown + "\n\nMore"), server: false))
        }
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

    /// Edit, then a send that fails too: Outbox looks for the first attempt as well. A new text has only its own.
    @MainActor func testATextTakenBackFromOutboxKeepsItsFirstAttempt() throws {
        let drafts = Drafts.shared
        let box = Outbox.shared
        defer { drafts.forget(account: target.accountID) }
        let session = Session(accounts: [])
        for root in [nil, "9"] {
            func failAgain() throws -> OutboxItem {
                if let root {
                    drafts.sendReply(target, root: root, message: message)
                } else {
                    drafts.send(target, text: message.text, mentions: message.mentions)
                }
                drafts.failedMessage(
                    target, root: root, issue: nil, error: URLError(.networkConnectionLost), session: session)
                if root == nil { drafts.sent(target, ok: false) } else { drafts.sentReply(target, ok: false) }
                return try XCTUnwrap(box.message(target, root: root, body: message.document))
            }
            let first = OutboxItem(
                accountID: target.accountID, content: .message(key: target.key, root: root, message: message),
                date: .now.addingTimeInterval(-3600), delivery: .unconfirmed)
            box.add(first)
            box.edit(first)
            let again = try failAgain()
            XCTAssertEqual(again.date, first.date)
            box.edit(again)
            drafts.discardMessage(target, root: root)
            XCTAssertEqual(try failAgain().date.timeIntervalSinceNow, 0, accuracy: 60)
        }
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

    // MARK: Against Jira

    private let account = Account(site: URL(string: "https://outbox.invalid")!, email: "e", token: "t")
    private var asked: [String] { OutboxStub.jira.withLock { $0.asked } }

    override func setUp() {
        OutboxStub.jira.withLock { $0 = .init() }
        URLProtocol.registerClass(OutboxStub.self)
    }
    override func tearDown() { URLProtocol.unregisterClass(OutboxStub.self) }

    @MainActor private func signedIn() throws -> (Session, AccountState) {
        let session = Session(accounts: [account])
        let state = AccountState(account: account)
        state.me = try JSONDecoder().decode(JiraUser.self, from: Data(#"{"accountId":"A","displayName":"Test"}"#.utf8))
        state.projects = [Project(id: "1", key: "QA", name: "QA Scratch", projectTypeKey: nil, avatarUrls: nil)]
        session.attach(state)
        return (session, state)
    }

    private var newIssue: CreateDraft {
        CreateDraft(
            request: CreateRequest(accountID: account.id, projectKey: "QA"), accountID: account.id, projectKey: "QA",
            type: IssueType(id: "2", name: "Task", iconUrl: nil, subtask: false), summary: "Task", text: "Details")
    }

    /// The window's own Create button, refused by Jira.
    @MainActor func testARefusedNewIssueMovesFromItsWindowToOutbox() async throws {
        OutboxStub.jira.withLock { $0.refuses = true }
        let (session, _) = try signedIn()
        defer { session.remove(account) }
        let draft = newIssue
        Drafts.shared.set(draft)
        // The main window, as `showMain` finds it, or it would open one.
        let main = showReportWindow()
        main.identifier = .init("main-test")
        let window = NSWindow(
            contentViewController: NSHostingController(
                rootView: CreateIssueView(request: draft.request, session: session).environment(session)))
        window.isReleasedWhenClosed = false
        defer {
            window.close()
            main.close()
        }
        window.layoutIfNeeded()  // not on screen: AppKit's first spinner there logs a priority inversion of its own
        // Create takes no press while the form still loads its types, nor a second one while it sends.
        await waitFor("nothing was sent") {
            _ = press("\r", 36, .command, in: window)
            return !asked.isEmpty
        }
        await waitFor { session.outboxRequested != nil }
        XCTAssertEqual(session.outboxRequested, draft.id)
        let item = try XCTUnwrap(Outbox.shared.items.first { $0.accountID == account.id })
        XCTAssertEqual(item.id, draft.id)
        XCTAssertEqual(item.delivery, .rejected("Choose another person"))
        guard case .create(let form, let fields) = item.content else { return XCTFail("Not a new issue") }
        XCTAssertEqual([form.summary, form.text, form.projectKey, form.type?.id], ["Task", "Details", "QA", "2"])
        XCTAssertNil(form.pendingFields)
        XCTAssertEqual(fields["summary"], .string("Task"))
        XCTAssertFalse(Drafts.shared.creates.contains { $0.id == draft.id })
        XCTAssertEqual(asked, ["POST issue"])
    }

    /// Send Again, pressed twice, with no copy in Jira: it looks once, then posts once.
    @MainActor func testSendAgainPostsOnceWhenJiraHasNoCopy() async throws {
        OutboxStub.jira.withLock { $0.has = false }
        let (session, _) = try signedIn()
        defer { session.remove(account) }
        let box = Outbox.shared
        let fields: [String: JSONValue] = ["summary": .string("Task")]
        for (content, key, requests) in [
            (
                OutboxItem.Content.message(key: "QA-14", root: nil, message: .init(text: "Same text", mentions: [:])),
                "QA-14", ["GET comment", "POST comment"]
            ),
            (.create(newIssue, fields: fields), "QA-10", ["GET search", "POST issue"]),
        ] {
            OutboxStub.jira.withLock { ($0.asked, $0.posted) = ([], "") }
            var receipts: [OutboxItem] = []
            let receipt = box.posted.sink { receipts.append($0) }
            defer { receipt.cancel() }
            let item = OutboxItem(accountID: account.id, content: content, delivery: .unconfirmed)
            box.add(item)
            box.retry(item, session: session)
            box.retry(item, session: session)
            await waitFor { !receipts.isEmpty }
            XCTAssertEqual(asked, requests)
            XCTAssertTrue(OutboxStub.jira.withLock { $0.posted }.contains(key == "QA-14" ? "Same text" : "Task"))
            XCTAssertEqual(receipts.map(\.id), [item.id])
            guard case .posted(key, _, false) = receipts.first?.delivery else {
                return XCTFail("\(String(describing: receipts.first?.delivery))")
            }
            XCTAssertFalse(box.items.contains { $0.id == item.id })
        }
    }

    /// A new issue Jira took although its answer was lost: the check and Send Again both find it and post nothing.
    @MainActor func testANewIssueAlreadyInJiraIsFoundWithoutAnotherPost() async throws {
        let (session, _) = try signedIn()
        defer { session.remove(account) }
        let box = Outbox.shared
        let fields: [String: JSONValue] = [
            "summary": .string("Task"), "description": try JSONValue(ADFNode.document(markdown: "Details")),
        ]
        for delivery in [OutboxItem.Delivery.checking, .unconfirmed] {
            OutboxStub.jira.withLock { $0.asked = [] }
            var receipts: [OutboxItem] = []
            let receipt = box.posted.sink { receipts.append($0) }
            defer { receipt.cancel() }
            let item = OutboxItem(
                accountID: account.id, content: .create(newIssue, fields: fields), delivery: delivery)
            box.add(item)
            if delivery == .checking {
                box.check(item, session: session)
            } else {
                box.retry(item, session: session)
            }
            await waitFor { !receipts.isEmpty }
            XCTAssertEqual(asked, ["GET search"])
            XCTAssertEqual(receipts.map(\.id), [item.id])
            guard case .posted("QA-10", _, _) = receipts.first?.delivery else { return XCTFail("Missing receipt") }
            XCTAssertFalse(box.items.contains { $0.id == item.id })
        }
    }

    // MARK: Saved items

    /// An item in every state Outbox saves, of a comment that Jira has.
    private static let saved: [OutboxItem.Delivery] = [
        .notSent("No"), .rejected("No"), .unconfirmed, .checkFailed("No"), .sending, .waiting, .checking,
    ]
    @MainActor private func save() {
        for (n, delivery) in Self.saved.enumerated() {
            Outbox.shared.add(
                OutboxItem(
                    accountID: account.id,
                    content: .message(key: "QA-14", root: nil, message: .init(text: "Same text", mentions: [:])),
                    date: .now.addingTimeInterval(-Double(n)), delivery: delivery))
        }
    }
    /// The states of those still in Outbox once `count` are left.
    @MainActor private func left(_ count: Int, line: UInt = #line) async -> [OutboxItem.Delivery] {
        func left() -> [OutboxItem.Delivery] {
            Outbox.shared.items.filter { $0.accountID == account.id }.map(\.delivery)
        }
        await waitFor("Outbox kept what Jira has", line: line) { left().count <= count }
        return left()
    }

    /// A launch cannot know how far the last one got: it checks everything but what certainly never went out.
    @MainActor func testRelaunchChecksAllButWhatWasNeverPosted() async {
        let session = Session(accounts: [account])
        defer { session.remove(account) }
        save()
        await session.restore()
        let left = await left(2)
        XCTAssertEqual(left, Array(Self.saved.prefix(2)))
        XCTAssertFalse(asked.contains { $0.hasPrefix("POST") })
    }

    /// The site answers again, or Retry finds it back: what waited is checked, and nothing else.
    @MainActor func testReconnectingChecksWhatWaited() async throws {
        let session = Session(accounts: [account])
        defer { session.remove(account) }
        await session.restore()  // from here on it listens for the site
        let state = try XCTUnwrap(session.state(account.id))
        save()
        Connectivity.shared.report(URLError(.notConnectedToInternet), host: state.host)
        Connectivity.shared.reportSuccess(host: state.host)
        var left = await left(5)
        XCTAssertEqual(left, Array(Self.saved.prefix(5)))

        Outbox.shared.forget(account: account.id)
        save()
        // Sites that other tests left offline would hold this one's recovery.
        for host in Connectivity.shared.offlineHosts { Connectivity.shared.reportSuccess(host: host) }
        state.error = URLError(.badServerResponse)
        await session.reconnect()
        left = await self.left(5)
        XCTAssertEqual(left, Array(Self.saved.prefix(5)))
        XCTAssertFalse(asked.contains { $0.hasPrefix("POST") })
    }

    @MainActor func testSigningInAgainChecksWhatWaited() async throws {
        let session = Session(accounts: [account])
        save()
        var fresh = account
        fresh.token = "fresh"
        _ = try await session.add(fresh)
        defer { session.remove(fresh) }
        let left = await left(5)
        XCTAssertEqual(left, Array(Self.saved.prefix(5)))
        XCTAssertFalse(asked.contains { $0.hasPrefix("POST") })
    }

    /// The check that was running can no longer take an answer: the new sign-in looks from the start.
    @MainActor func testSigningInAgainDuringACheckChecksWithTheNewSignIn() async throws {
        OutboxStub.jira.withLock { $0.has = false }
        let (session, _) = try signedIn()
        let box = Outbox.shared
        var receipts: [OutboxItem] = []
        let receipt = box.posted.sink { receipts.append($0) }
        defer { receipt.cancel() }
        let item = OutboxItem(
            accountID: account.id,
            content: .message(key: "QA-14", root: nil, message: .init(text: "Same text", mentions: [:])))
        box.failed(item, error: URLError(.timedOut), session: session)
        await waitFor { asked == ["GET comment"] }
        OutboxStub.jira.withLock { $0.has = true }
        var fresh = account
        fresh.token = "fresh"
        _ = try await session.add(fresh)
        defer { session.remove(fresh) }
        await waitFor("still checking") { !receipts.isEmpty }
        XCTAssertEqual(receipts.map(\.id), [item.id])
        XCTAssertFalse(box.items.contains { $0.id == item.id })
        XCTAssertFalse(asked.contains { $0.hasPrefix("POST") })
    }

    /// CON-503: the lookup before a Retry belongs to the old sign-in too, and nothing looked again with the new one.
    @MainActor func testSigningInAgainDuringARetrysLookupChecksWithTheNewSignIn() async throws {
        let (session, _) = try signedIn()
        let box = Outbox.shared
        var receipts: [OutboxItem] = []
        let receipt = box.posted.sink { receipts.append($0) }
        defer { receipt.cancel() }
        let item = OutboxItem(
            accountID: account.id,
            content: .message(key: "QA-14", root: nil, message: .init(text: "Same text", mentions: [:])),
            delivery: .unconfirmed)
        box.add(item)
        OutboxStub.jira.withLock { $0.holds = true }
        box.retry(item, session: session)
        await waitFor { OutboxStub.jira.withLock { $0.reply != nil } }
        var fresh = account
        fresh.token = "fresh"
        _ = try await session.add(fresh)
        defer { session.remove(fresh) }
        OutboxStub.jira.withLock { $0.reply }?.value()
        await waitFor("still waiting") { !receipts.isEmpty }
        XCTAssertEqual(receipts.map(\.id), [item.id])
        XCTAssertFalse(box.items.contains { $0.id == item.id })
        XCTAssertFalse(asked.contains { $0.hasPrefix("POST") })
    }

    /// Days offline, and Jira's clock half a minute behind: its own arrival is still found. Send Again says why it
    /// posted nothing.
    @MainActor func testVerificationAndManualResendFindAnOlderPageWithoutWriting() async throws {
        let sentAt = Date.now.addingTimeInterval(-3 * 86400)
        OutboxStub.jira.withLock { $0.created = sentAt.addingTimeInterval(-30) }
        let (session, _) = try signedIn()
        let box = Outbox.shared
        defer { session.remove(account) }
        let content = OutboxItem.Content.message(
            key: "QA-14", root: nil, message: .init(text: "Same text", mentions: [:]))
        for delivery in [OutboxItem.Delivery.checking, .unconfirmed] {
            OutboxStub.jira.withLock { $0.asked = [] }
            let item = OutboxItem(accountID: account.id, content: content, date: sentAt, delivery: delivery)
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
            await waitFor { selection.receipt != nil }
            XCTAssertEqual(asked, ["GET comment", "GET comment"])
            XCTAssertFalse(box.items.contains(where: { $0.id == item.id }))
            guard case .posted("QA-14", _, let existing) = selection.receipt?.delivery else {
                return XCTFail("Missing receipt")
            }
            XCTAssertEqual(existing, delivery == .unconfirmed)
            XCTAssertEqual(
                selection.receipt?.delivery.explanation,
                existing ? "Jira already received this, so we didn’t send it again." : nil)
        }
    }

    /// "Any update?" a month after the same words: the old comment is not this send (CON-481).
    @MainActor func testAnIdenticalCommentFromBeforeTheFirstAttemptIsNotThisSend() async throws {
        OutboxStub.jira.withLock { $0.created = .now.addingTimeInterval(-30 * 86400) }
        let (session, _) = try signedIn()
        let box = Outbox.shared
        defer { session.remove(account) }
        var receipts: [OutboxItem] = []
        let receipt = box.posted.sink { receipts.append($0) }
        defer { receipt.cancel() }
        let content = OutboxItem.Content.message(
            key: "QA-14", root: nil, message: .init(text: "Same text", mentions: [:]))
        for delivery in [OutboxItem.Delivery.notSent("No"), .unconfirmed] {
            OutboxStub.jira.withLock { $0.asked = [] }
            receipts = []
            let item = OutboxItem(accountID: account.id, content: content, delivery: delivery)
            box.add(item)
            box.retry(item, session: session)
            await waitFor { !receipts.isEmpty }
            XCTAssertEqual(asked, ["GET comment", "POST comment"])
            guard case .posted("QA-14", _, false) = receipts.first?.delivery else { return XCTFail("Not posted") }
        }
        OutboxStub.jira.withLock { $0.asked = [] }
        receipts = []
        let item = OutboxItem(accountID: account.id, content: content)
        box.failed(item, error: URLError(.timedOut), session: session)
        await waitFor { asked.count > 1 }  // the first look and the next
        XCTAssertTrue(receipts.isEmpty)
        XCTAssertEqual(box.items.first { $0.id == item.id }?.delivery, .checking)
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

/// Jira Server at outbox.invalid. `has`: it has the comment (on its second page) and the new issue already.
private final class OutboxStub: StubProtocol {
    struct Jira {
        var has = true
        /// When it got that comment.
        var created = Date.now
        /// It turns down a new issue.
        var refuses = false
        /// What Outbox asked of it, and the last body posted.
        var asked: [String] = []
        var posted = ""
        /// The next request for comments waits in `reply` for the test.
        var holds = false
        var reply: Unchecked<() -> Void>?
    }
    static let jira = Mutex(Jira())
    override class func canInit(with request: URLRequest) -> Bool { request.url?.host() == "outbox.invalid" }

    override func startLoading() {
        let url = request.url!
        let method = request.httpMethod ?? ""
        // The account's own lists search too.
        let route = "\(method) \(url.lastPathComponent)"
        let own = route != "GET search" || url.query()?.contains("creator") == true
        let body = method == "POST" ? String(decoding: sent, as: UTF8.self) : ""
        let jira = Self.jira.withLock {
            if own, ["comment", "issue", "search"].contains(url.lastPathComponent) { $0.asked.append(route) }
            if method == "POST" { $0.posted = body }
            return $0
        }
        let iso = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
        let (now, created) = (Date.now.formatted(iso), jira.created.formatted(iso))
        switch route {
        case "GET comment" where jira.holds:
            let me = Unchecked(value: self)
            Self.jira.withLock {
                ($0.holds, $0.reply) = (false, Unchecked { me.value.answer(#"{"total":0,"comments":[]}"#) })
            }
        case "GET myself": answer(#"{"name":"A","displayName":"Test"}"#)
        case "GET comment":
            let author = url.query()?.contains("startAt=1") == true ? "A" : "someone-else"
            answer(
                jira.has
                    ? #"{"total":2,"comments":[{"id":"20","author":{"name":"\#(author)","displayName":"Test"},"body":"Same text","created":"\#(created)","updated":"\#(created)"}]}"#
                    : #"{"total":0,"comments":[]}"#)
        case "POST comment":
            answer(
                #"{"id":"21","author":{"name":"A","displayName":"Test"},"body":"Same text","created":"\#(now)","updated":"\#(now)"}"#,
                status: 201)
        case "GET search" where own:
            let more =
                #","project":{"id":"1","key":"QA","name":"QA Scratch"},"description":"Details","created":"\#(now)""#
            let found = issueJSON("QA-10", id: "100", summary: "Task", more: more)
                .replacing(#""issuetype":{"id":"1""#, with: #""issuetype":{"id":"2""#)
            answer(jira.has ? #"{"total":1,"issues":[\#(found)]}"# : #"{"total":0,"issues":[]}"#)
        case "POST issue" where jira.refuses:
            answer(#"{"errors":{"assignee":"Choose another person"}}"#, status: 400)
        case "POST issue": answer(#"{"id":"100","key":"QA-10"}"#, status: 201)
        case "GET issuetypes": answer(#"{"values":[{"id":"2","name":"Task","subtask":false}]}"#)
        case "GET 2":  // that type's create screen
            answer(
                #"{"values":[{"fieldId":"summary","name":"Summary","required":true,"schema":{"type":"string"}},{"fieldId":"description","name":"Description","required":false,"schema":{"type":"string"}}]}"#
            )
        default: answer("{}", status: 403)
        }
    }
}
