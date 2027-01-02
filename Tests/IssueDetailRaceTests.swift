import SwiftUI
import Synchronization
import XCTest

@testable import Conductor

/// A Server whose QA-1 is in an epic. An answer named in `holds` waits for the test, or for its request to be stopped.
private final class HeldIssues: StubProtocol {
    struct Jira {
        var summary = "First"
        var holds: Set<String> = []
        var held: [(name: String, id: ObjectIdentifier, send: @Sendable () -> Void)] = []
        var stopped: [String] = []
    }
    static let jira = Mutex(Jira())
    static func hold(_ names: String...) {
        jira.withLock { ($0.holds, $0.held, $0.stopped) = (Set(names), [], []) }
    }
    static var held: [String] { jira.withLock { $0.held.map(\.name) } }
    static var stopped: [String] { jira.withLock { $0.stopped } }
    static func release() {
        let held = jira.withLock { j in
            defer { (j.holds, j.held) = ([], []) }
            return j.held
        }
        for answer in held { answer.send() }
    }
    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host()?.hasSuffix(".held.invalid") == true
    }

    override func startLoading() {
        let url = request.url!
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func value(_ name: String) -> String { query.first { $0.name == name }?.value ?? "" }
        let summary = Self.jira.withLock { $0.summary }
        let (name, body): (String, String)
        if url.path().hasSuffix("/comment") {
            name = "comments"
            body =
                #"{"comments":[{"id":"1","created":"2026-10-05T09:56:55.551+0300","updated":"2026-10-05T09:56:55.551+0300","body":"Hi"}],"total":1}"#
        } else if url.path().hasSuffix("/search"), value("jql").hasPrefix("key in") {
            (name, body) = ("epic", #"{"issues":[\#(issueJSON("QA-9", id: "9", summary: "Epic"))],"total":1}"#)
        } else if url.path().contains("/issue/QA-"), value("fields").hasPrefix("summary,") {
            let key = url.lastPathComponent
            let epic = key == "QA-1" ? #","customfield_10100":"QA-9""# : ""
            (name, body) = (
                key,
                issueJSON(key, id: key, summary: summary, more: #"\#(epic),"comment":{"comments":[],"total":0}"#)
            )
        } else if value("fields").hasPrefix("updated,") {
            (name, body) = ("stamp", #"{"fields":{"updated":"2026-10-05T09:56:55.551+0300"}}"#)
        } else {
            return answer("{}", status: 404)
        }
        nonisolated(unsafe) let me = self
        let waits = Self.jira.withLock { j in
            guard j.holds.contains(name) else { return false }
            j.held.append((name, ObjectIdentifier(self), { me.answer(body) }))
            return true
        }
        if !waits { answer(body) }
    }

    override func stopLoading() {
        Self.jira.withLock { j in
            guard let i = j.held.firstIndex(where: { $0.id == ObjectIdentifier(self) }) else { return }
            j.stopped.append(j.held.remove(at: i).name)
        }
    }
}

/// The page keeps the previous issue on screen while the next loads, and writes finish late.
final class IssueDetailRaceTests: XCTestCase {
    let target = IssueTarget(accountID: UUID(), key: "QA-1")
    /// The same key on another site.
    let twin = IssueTarget(accountID: UUID(), key: "QA-1")

    @MainActor func testMissingProfileReleasesOnlyItsOwnWindows() {
        IssueDetailStore.prepare([target, twin])
        defer { IssueDetailStore.skipSeed([twin]) }
        IssueDetailStore.skipSeed([target])
        XCTAssertFalse(IssueDetailStore.isSeeding(target))
        XCTAssertNil(IssueDetailStore.takeSeed(target, writes: IssueWrites()))
        XCTAssertTrue(IssueDetailStore.isSeeding(twin))
    }

    @MainActor func testWriteSpinnerWaitsForSlowWritesAndStaysUntilTheLastOne() async throws {
        let s = try store()
        let state = AccountState(account: Account(site: URL(string: "https://writes.invalid")!, email: "e", token: "t"))
        let quick = s.perform(state, key: target.key, refresh: {}, { _ in })
        XCTAssertFalse(s.showsWriteProgress)
        _ = await quick.value
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertFalse(s.showsWriteProgress)

        let (gate, release) = AsyncStream<Void>.makeStream()
        defer { release.finish() }
        let first = s.perform(state, key: target.key, refresh: {}, { _ in for await _ in gate {} })
        XCTAssertFalse(s.showsWriteProgress)
        try await Task.sleep(for: .milliseconds(220))
        XCTAssertFalse(s.showsWriteProgress)
        try await Task.sleep(for: .milliseconds(320))
        XCTAssertTrue(s.showsWriteProgress)
        let other = s.perform(state, key: target.key, ordered: false, refresh: {}, { _ in })
        _ = await other.value
        XCTAssertTrue(s.showsWriteProgress)
        release.finish()
        _ = await first.value
        XCTAssertFalse(s.showsWriteProgress)
    }

    func testFocusedActionsFollowTheAccountEvenWhenTheKeyMatches() {
        func actions(_ issue: IssueTarget) -> IssueActions {
            IssueActions(
                target: issue, watching: false, assignedToMe: false, transitions: [], canEditSummary: true,
                canEditDescription: true, isEpic: false, isSubtask: false, isEditing: false, back: nil,
                embedded: true, perform: { _ in })
        }
        XCTAssertEqual(actions(target), actions(target))
        XCTAssertNotEqual(actions(target), actions(twin))
    }

    @MainActor private func store() throws -> IssueDetailStore {
        let json = issueJSON("QA-1", summary: "Old")
        let issue = try JSONDecoder().decode(Issue.self, from: Data(json.utf8))
        return IssueDetailStore(
            seed: PageSeed(
                target: target, issue: issue, children: [], related: [:], editMeta: nil, transitions: [], sprints: []))
    }

    @MainActor func testLaunchPagesAreIndependentAndCannotReplaceEditsOrRefillAfterOpening() throws {
        let host = "seed-\(UUID().uuidString.lowercased()).test"
        let account = Account(site: try XCTUnwrap(URL(string: "https://\(host)")), email: "e", token: "t")
        let folder = DiskCache.folder(account)
        defer { _ = rmdir(folder.path) }
        let targets = (1...4).map { IssueTarget(accountID: account.id, key: "QA-\($0)") }
        let other = IssueTarget(accountID: UUID(), key: targets[0].key)
        let issues = try targets.map { t in
            try JSONDecoder().decode(
                Issue.self,
                from: Data(
                    issueJSON(t.key, id: t.key, summary: "Original", more: #","comment":{"comments":[],"total":0}"#)
                        .utf8))
        }
        let writes = IssueWrites()
        var cache = CachedAccount(account)
        cache.lists = ["list-test": issues]
        IssueDetailStore.prepare(Set(targets + [other]))
        XCTAssertNil(IssueDetailStore.takeSeed(targets[2], writes: writes))
        IssueDetailStore.seed(targets + [other], account: account, cached: cache)
        let finish = writes.stage(issues[0], \.fields.summary, "Pending")
        writes.committed(targets[3].key, id: nil)
        XCTAssertNil(IssueDetailStore.takeSeed(other, writes: writes))
        XCTAssertEqual(IssueDetailStore.takeSeed(targets[1], writes: writes)?.issue, issues[1])
        XCTAssertNil(IssueDetailStore.takeSeed(targets[2], writes: writes))
        XCTAssertNil(IssueDetailStore.takeSeed(targets[3], writes: writes))
        XCTAssertEqual(IssueDetailStore.takeSeed(targets[0], writes: writes)?.issue.fields.summary, "Pending")
        _ = finish(false)
        IssueDetailStore.seed(targets, account: account, cached: cache)
        XCTAssertNil(IssueDetailStore.takeSeed(targets[0], writes: writes))
    }

    @MainActor func testAChangeForTheSameKeyOnAnotherSiteLeavesThePageAlone() throws {
        let s = try store()
        XCTAssertEqual(s.displayed, target)
        s.apply(Session.IssueChange(targets: [twin], change: { $0.fields.summary = "Twin" }))
        XCTAssertEqual(s.issue?.fields.summary, "Old")
        s.apply(Session.IssueChange(targets: [target], change: { $0.fields.summary = "New" }))
        XCTAssertEqual(s.issue?.fields.summary, "New")
    }

    /// A part of the page is drawn again for the fields it reads and for no other: read as one value, the issue drew the
    /// whole page again for a W (CON-349).
    @MainActor func testAPartOfThePageHearsOnlyOfTheFieldsItReads() throws {
        let s = try store()
        // A set: a listener of an earlier step that heard nothing yet still listens.
        let heard = Mutex<Set<String>>([])
        func listen() {
            withObservationTracking {
                _ = s.page.status
            } onChange: {
                heard.withLock { _ = $0.insert("status") }
            }
            withObservationTracking {
                _ = s.page.watches
            } onChange: {
                heard.withLock { _ = $0.insert("watches") }
            }
            withObservationTracking {
                _ = s.hasIssue
            } onChange: {
                heard.withLock { _ = $0.insert("issue") }
            }
        }
        func changes(_ change: () -> Void) -> Set<String> {
            heard.withLock { $0 = [] }
            listen()
            change()
            return heard.withLock { $0 }
        }
        let watches = Watches(watchCount: 1, isWatching: true)
        XCTAssertEqual(changes { s.issue?.fields.watches = watches }, ["watches"])
        XCTAssertEqual(s.page.watches, watches)
        XCTAssertEqual(changes { s.issue?.fields.watches = watches }, [])  // the same again
        XCTAssertEqual(changes { s.issue?.fields.summary = "New" }, [])
        XCTAssertEqual(s.page.summary, "New")  // first asked for after it changed
        let status = try XCTUnwrap(s.issue?.fields.status)
        // Gone from Jira: the page around the parts goes, and a part asked once more still has its issue.
        XCTAssertEqual(changes { s.issue = nil }, ["issue"])
        XCTAssertEqual(s.page.status, status)
    }

    @MainActor func testAFailedWriteTakesBackOnlyWhatItSetAndStillHolds() throws {
        let s = try store()
        s.issue?.fields.summary = "First"  // provisional
        s.issue?.fields.watches = Watches(watchCount: 1, isWatching: true)  // a later write, which succeeded
        s.undo(\.summary, "First", to: "Old", on: target)
        XCTAssertEqual(s.issue?.fields.summary, "Old")
        XCTAssertEqual(s.issue?.fields.watches?.isWatching, true)

        s.issue?.fields.summary = "Second"  // a newer edit of the same field
        s.undo(\.summary, "First", to: "Old", on: target)
        XCTAssertEqual(s.issue?.fields.summary, "Second")
        s.undo(\.summary, "Second", to: "Old", on: twin)
        XCTAssertEqual(s.issue?.fields.summary, "Second")
    }

    /// W pressed twice: the second write waits for the first, however slow that is (CON-310).
    @MainActor func testWritesRunInTheOrderTheyWereMade() async throws {
        let s = IssueWrites()
        let order = Mutex<[Int]>([])
        let first = s.enqueue(["QA-1"]) {
            try? await Task.sleep(for: .milliseconds(80))
            order.withLock { $0.append(1) }
        }
        let second = s.enqueue(["QA-1"]) { order.withLock { $0.append(2) } }
        let third = s.enqueue(["QA-1"]) { order.withLock { $0.append(3) } }
        // Another issue's write waits for none of them: the preview's store serves one issue after another.
        let other = s.enqueue(["QA-2"]) { order.withLock { $0.append(0) } }
        _ = await (first.value, second.value, third.value, other.value)
        XCTAssertEqual(order.withLock { $0 }, [0, 1, 2, 3])
    }
}

extension IssueDetailRaceTests {
    @MainActor func testEveryOutcomeOfThreeRapidEditsKeepsLastSuccess() throws {
        for mask in 0..<8 {
            let writes = IssueWrites()
            var issue = try XCTUnwrap(store().issue)
            let edits = ["A", "B", "A"]
            let finishes = edits.map { value in
                let finish = writes.stage(issue, \.fields.summary, value)
                issue.fields.summary = value
                return finish
            }
            var expected = "Old"
            for (i, finish) in finishes.enumerated() {
                let success = mask & (1 << i) != 0
                if success { expected = edits[i] }
                finish(success)?(&issue)
                XCTAssertEqual(issue.fields.summary, i == 2 ? expected : "A", "mask \(mask), step \(i)")
            }
            issue.fields.summary = "From Jira"
            writes.overlay(&issue)
            XCTAssertEqual(issue.fields.summary, "From Jira")
        }
    }

    @MainActor func testRefreshDuringAssignUnassignPreservesNilAndRollback() throws {
        let writes = IssueWrites()
        var issue = try XCTUnwrap(store().issue)
        let me = try JSONDecoder().decode(JiraUser.self, from: Data(#"{"accountId":"1","displayName":"Me"}"#.utf8))
        let assign = writes.stage(issue, \.fields.assignee, me)
        issue.fields.assignee = me
        let unassign = writes.stage(issue, \.fields.assignee, nil)
        issue.fields.assignee = nil
        XCTAssertNil(assign(true))
        issue.fields.assignee = me
        issue.fields.summary = "Other field"
        writes.overlay(&issue)
        XCTAssertNil(issue.fields.assignee)
        unassign(false)?(&issue)
        XCTAssertEqual(issue.fields.assignee, me)
        XCTAssertEqual(issue.fields.summary, "Other field")
    }
}

extension IssueDetailRaceTests {
    /// A comment sent is on the thread at once, and there once whichever comes first: the POST's answer or a reload.
    @MainActor func testASentCommentShowsAtOnceAndOnlyOnce() throws {
        let me = try JSONDecoder().decode(
            JiraUser.self, from: Data(#"{"accountId":"me","displayName":"Me"}"#.utf8))
        func jira(_ id: String, _ text: String) -> Comment {
            Comment(
                id: id, author: me, body: .document(markdown: text), created: .now, updated: .now, parentId: nil)
        }
        let old = jira("1", "Same words")
        let writes = IssueWrites()
        var before = try XCTUnwrap(store().issue)
        before.fields.comment = CommentPage(comments: [old], total: 1)
        var after = before
        let real = jira("2", "Same words")
        after.fields.comment = CommentPage(comments: [old, real], total: 2)

        let sent = Sent(.document(markdown: "Same words"), parent: nil, author: me, among: [old])
        let (apply, finish) = writes.stage(before, \.thread, sent.draft.id) { sent.show(in: &$0) }
        func shown(_ issue: Issue) -> [String]? {
            var issue = issue
            writes.overlay(&issue)
            XCTAssertEqual(issue.fields.comment?.total, issue.thread?.count)
            return issue.thread?.map(\.id)
        }
        var page = before
        apply(&page)
        XCTAssertEqual(page.thread?.map(\.id), ["1", sent.draft.id])
        XCTAssertTrue(PendingID.holds(sent.draft.id))
        XCTAssertEqual(shown(page), ["1", sent.draft.id], "shown again over itself")
        XCTAssertEqual(shown(after), ["1", "2"], "a reload had it before the POST's answer")
        sent.receipt = real
        for copy in [before, page, after] { XCTAssertEqual(shown(copy), ["1", "2"]) }
        XCTAssertNil(finish(true))
        apply(&page)
        XCTAssertEqual(page.thread, [old, real])

        let refused = Sent(.document(markdown: "No"), parent: nil, author: me, among: [old, real])
        let second = writes.stage(page, \.thread, refused.draft.id) { refused.show(in: &$0) }
        second.apply(&page)
        XCTAssertEqual(page.thread?.count, 3)
        second.finish(false)?(&page)
        XCTAssertEqual(page.thread, [old, real])
        XCTAssertEqual(page.fields.comment?.total, 2)
    }

    /// Files on their way have their tiles; the one Jira refuses takes its own back, also from a file of the same name.
    @MainActor func testARefusedFileTakesBackItsOwnTile() throws {
        func file(_ id: String, _ name: String) -> Attachment {
            Attachment(
                id: id, filename: name, mimeType: nil, size: 1, content: URL(filePath: name), thumbnail: nil,
                created: .now, author: nil)
        }
        let writes = IssueWrites()
        var page = try XCTUnwrap(store().issue)
        page.fields.attachment = [file("1", "a.txt")]
        let sent = ["a.txt", "b.txt"].map { name in
            Sent(file(PendingID.new(), name), among: page.fields.attachment ?? []) { $0.filename == name }
        }
        let edits = sent.map { s in writes.stage(page, \.fields.attachment, s.draft.id) { s.show(in: &$0) } }
        for e in edits { e.apply(&page) }
        XCTAssertEqual(page.fields.attachment?.map(\.id), ["1"] + sent.map(\.draft.id))
        sent[0].receipt = file("2", "a.txt")
        edits[0].apply(&page)
        XCTAssertNil(edits[0].finish(true))
        XCTAssertEqual(page.fields.attachment?.map(\.id), ["1", "2", sent[1].draft.id], "in its tile's place")
        edits[1].finish(false)?(&page)
        XCTAssertEqual(page.fields.attachment?.map(\.id), ["1", "2"])
        XCTAssertFalse(writes.hasEdits(page.key))
    }

    /// A reload while files go up keeps their tiles in the order they were given (CON-553).
    @MainActor func testAReloadKeepsTheOrderOfFilesOnTheirWay() throws {
        let writes = IssueWrites()
        var fresh = try XCTUnwrap(store().issue)
        fresh.fields.attachment = []
        let names = (0..<12).map { "\($0)" }
        for name in names {
            let file = Attachment(
                id: PendingID.new(), filename: name, mimeType: nil, size: 1, content: URL(filePath: name),
                thumbnail: nil, created: .now, author: nil)
            let sent = Sent(file, among: []) { $0.filename == name }
            _ = writes.stage(fresh, \.fields.attachment, file.id) { sent.show(in: &$0) }
        }
        writes.overlay(&fresh)
        XCTAssertEqual(fresh.fields.attachment?.map(\.filename), names)
    }

    /// Files of a batch settle with its last one or with an edit made meanwhile, which refreshes at once (CON-553).
    @MainActor func testAnEditWhileFilesGoUpTakesTheFilesSoFarWithIt() async throws {
        let s = try store()
        let state = AccountState(account: Account(site: URL(string: "https://writes.invalid")!, email: "e", token: "t"))
        var (refreshes, settled) = (0, [String]())
        func send(_ name: String, more: Bool, fails: Bool = false) async {
            _ = await s.perform(
                state, key: target.key, ordered: false, more: more, saying: nil,
                finish: { settled.append(name + ($0 ? "" : " refused")) }, refresh: { refreshes += 1 }
            ) { _ in if fails { throw URLError(.cancelled) } }.value
        }
        await send("a", more: true)
        await send("b", more: true, fails: true)
        XCTAssertEqual(settled, ["b refused"])
        XCTAssertEqual(refreshes, 0)
        XCTAssertEqual(state.writes.version(target.key), 0, "a load under way is not dropped")
        await send("edit", more: false)
        XCTAssertEqual(settled, ["b refused", "edit", "a"])
        XCTAssertEqual(refreshes, 1)
        XCTAssertGreaterThan(state.writes.version(target.key), 0)
        await send("c", more: true)
        await send("d", more: false, fails: true)
        XCTAssertEqual(settled.suffix(2), ["d refused", "c"])
        XCTAssertEqual(refreshes, 2)
        await send("e", more: false, fails: true)
        XCTAssertEqual(refreshes, 2, "Jira has nothing new")
    }

    /// The box empties as the comment goes, its text on disk meanwhile; refused, it comes back above what was typed.
    @MainActor func testARefusedCommentGoesBackInTheBox() {
        let drafts = Drafts.shared
        defer { drafts.update(target) { $0 = IssueDraft() } }
        for (ok, typed, left) in [
            (true, nil, ""), (false, nil, "Sent"), (true, "More", "More"), (false, "More", "Sent\n\nMore"),
            (true, "Sent", "Sent"), (false, "Sent", "Sent\n\nSent"),
        ] {
            drafts.update(target) { $0.comment = "Sent" }
            drafts.send(target, text: "Sent", mentions: ["Ann": "1"])
            XCTAssertTrue(drafts.sending.contains(target))
            XCTAssertEqual(drafts[target].pendingComment?.text, "Sent")
            XCTAssertEqual(drafts[target].comment, "")
            if let typed { drafts.update(target) { $0.comment = typed } }
            drafts.sent(target, ok: ok)
            XCTAssertFalse(drafts.sending.contains(target))
            XCTAssertEqual(drafts[target].comment, left)
            if !ok { XCTAssertEqual(drafts[target].commentMentions["Ann"], "1") }
        }
    }

    @MainActor func testDraftFolderPutsEachKindBeforeProjectAndAccountBelowTheTitle() throws {
        let session = Session(accounts: [])
        let state = AccountState(
            account: Account(site: URL(string: "https://drafts.invalid")!, email: "qa@example.invalid", token: ""))
        state.colorName = "blue"
        state.projects = [Project(id: "1", key: "QA", name: "QA Scratch", projectTypeKey: nil, avatarUrls: nil)]
        session.attach(state)
        let drafts = Drafts.shared
        let target = IssueTarget(accountID: state.id, key: "QA-14")
        defer { drafts.forget(account: state.id) }
        let task = CreateDraft(
            request: CreateRequest(accountID: state.id, projectKey: "QA"),
            type: IssueType(id: "1", name: "Task", iconUrl: nil, subtask: false), summary: "Check import dates")
        drafts.set(task)
        drafts.update(target) {
            $0.comment = "Top level"
            $0.setReply("142", .init(text: "Under the parent", mentions: [:]))
        }
        let rows = drafts.entries(in: session)
        let expected: [(DraftID, String, String)] = [
            (.create(task.id), task.summary, "Task"),
            (.message(target, root: nil), target.key, String(localized: "Draft comment")),
            (.message(target, root: "142"), target.key, String(localized: "Draft reply")),
        ]
        for (id, title, kind) in expected {
            let row = try XCTUnwrap(rows.first { $0.id == id })
            XCTAssertEqual(row.title, title)
            XCTAssertEqual(row.context, "\(kind)  ·  QA Scratch  ·  \(state.title)")
            XCTAssertTrue(row.matches(kind))
        }
    }

    @MainActor func testDraftFolderUnifiesCreatesAndIndividualMessagesWithoutCountingEmptyForms() throws {
        let session = Session(accounts: [])
        let drafts = Drafts.shared
        let first = IssueTarget(accountID: UUID(), key: "QA-1")
        let second = IssueTarget(accountID: UUID(), key: first.key)
        let before = drafts.count
        defer {
            drafts.forget(account: first.accountID)
            drafts.forget(account: second.accountID)
        }
        var task = CreateDraft(request: CreateRequest(accountID: first.accountID), summary: " \n")
        drafts.set(task)
        drafts.update(first) {
            $0.description = "Unsaved edit"
            $0.comment = "   "
        }
        XCTAssertEqual(drafts.count, before)
        task.text = "Description only"
        drafts.set(task)
        drafts.update(first) {
            $0.comment = "First"
            $0.setReply("a", .init(text: "Answer", mentions: [:]))
            $0.setReply("b", .init(text: "Another", mentions: [:]))
        }
        drafts.update(second) { $0.comment = "Second" }
        let rows = drafts.entries(in: session)
        XCTAssertEqual(drafts.count, before + 5)
        XCTAssertEqual(Set(rows.map(\.id)).count, drafts.count)
        XCTAssertTrue(rows.first(where: { $0.id == .create(task.id) })?.matches("DESCRIPTION") == true)
        XCTAssertEqual(rows.first(where: { $0.id == .message(second, root: nil) })?.text, "Second")
        drafts.discardMessage(first, root: "a")
        XCTAssertFalse(drafts.contains(.message(first, root: "a")))
        XCTAssertTrue(drafts.contains(.message(first, root: "b")))
        drafts.forget(account: first.accountID)
        XCTAssertEqual(drafts.count, before + 1)
        drafts.discardMessage(second, root: nil)
        XCTAssertEqual(drafts.count, before)
    }

    @MainActor func testDraftMarksCountEditorsByAccountAndParent() {
        let drafts = Drafts.shared
        let target = IssueTarget(accountID: UUID(), key: "QA-1")
        let other = IssueTarget(accountID: UUID(), key: target.key)
        defer { drafts.forget(account: target.accountID) }
        drafts.update(target) {
            $0.comment = " \n"
            $0.description = "An edit"
            $0.setReply("1", .init(text: "\t", mentions: [:]))
        }
        XCTAssertNil(drafts.marks[target])
        drafts.update(target) {
            $0.comment = "A comment"
            $0.setReply("1", .init(text: "First", mentions: [:]))
            $0.setReply("2", .init(text: "Second", mentions: [:]))
        }
        XCTAssertEqual(drafts.marks[target]?.count, 3)
        XCTAssertNil(drafts.marks[other])
        drafts.update(target) { $0.setReply("2", nil) }
        drafts.send(target, text: "A comment", mentions: [:])
        drafts.sent(target, ok: true)
        XCTAssertEqual(drafts.marks[target], .init(comment: false, replies: ["1"]))
        drafts.sendReply(target, root: "1", message: .init(text: "First", mentions: [:]))
        drafts.sentReply(target, ok: false)
        XCTAssertEqual(drafts.marks[target]?.count, 1)
        drafts.sendReply(target, root: "1", message: .init(text: "First", mentions: [:]))
        drafts.sentReply(target, ok: true)
        XCTAssertNil(drafts.marks[target])
        XCTAssertEqual(drafts[target].description, "An edit")
    }

    func testOnlyACompleteThreadCanOfferToRecoverAReplyWithoutItsParent() {
        var draft = IssueDraft(comment: "Notes", commentMentions: ["Ann": "1"])
        draft.setReply("9", .init(text: "For @Bob", mentions: ["Bob": "2"]))
        XCTAssertEqual(draft.mark?.missingParents(in: CommentPage(comments: [], total: 1)), [])
        XCTAssertEqual(draft.mark?.missingParents(in: CommentPage(comments: [], total: 0)), ["9"])
        draft.moveToComment("9")
        XCTAssertEqual(draft.comment, "Notes\n\nFor @Bob")
        XCTAssertEqual(draft.commentMentions, ["Ann": "1", "Bob": "2"])
        XCTAssertEqual(draft.mark, .init(comment: true, replies: []))
    }

    func testUnsentReplyKeepsTheParentAndNewerText() throws {
        var draft = IssueDraft()
        draft.pendingReply = .init(root: "9", message: .init(text: "First @Ann", mentions: ["Ann": "1"]))
        draft.setReply("9", .init(text: "Next @Bob", mentions: ["Bob": "2"]))
        draft.setReply("10", .init(text: "Unrelated", mentions: [:]))
        var restored = try JSONDecoder().decode(IssueDraft.self, from: JSONEncoder().encode(draft))
        restored.finishReply(ok: false)
        XCTAssertEqual(restored.replies?["9"]?.text, "First @Ann\n\nNext @Bob")
        XCTAssertEqual(restored.replies?["9"]?.mentions, ["Ann": "1", "Bob": "2"])
        XCTAssertEqual(restored.replies?["10"]?.text, "Unrelated")
        XCTAssertNil(restored.pendingReply)
    }

    func testUnsentCommentKeepsBothDraftsAndTheirMentions() throws {
        var draft = IssueDraft(comment: "Next @Bob", commentMentions: ["Bob": "2"])
        draft.pendingComment = .init(text: "First @Ann", mentions: ["Ann": "1"])
        var restored = try JSONDecoder().decode(IssueDraft.self, from: JSONEncoder().encode(draft))
        restored.finishComment(ok: false)
        XCTAssertEqual(restored.comment, "First @Ann\n\nNext @Bob")
        XCTAssertEqual(restored.commentMentions, ["Ann": "1", "Bob": "2"])
        XCTAssertNil(restored.pendingComment)
    }

    /// A quit before Jira answered: the next launch moves each attempt to Outbox as it was sent, once, and leaves what
    /// was typed after it in its editor.
    @MainActor func testRelaunchMovesInterruptedSendsToOutbox() async throws {
        let name = "test." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        let target = IssueTarget(accountID: UUID(), key: "QA-14")
        defer {
            UserDefaults.standard.removePersistentDomain(forName: name)
            Outbox.shared.forget(account: target.accountID)
        }
        func forms() -> [CreateDraft]? {
            defaults.data(forKey: "createDrafts").flatMap { try? JSONDecoder().decode([CreateDraft].self, from: $0) }
        }
        let comment = IssueDraft.Message(text: "First @Ann", mentions: ["Ann": "1"])
        let reply = IssueDraft.Message(text: "Reply @Bob", mentions: ["Bob": "2"])
        let next = IssueDraft.Message(text: "Next reply", mentions: [:])
        let fields: [String: JSONValue] = ["summary": .string("Task")]
        let task = CreateDraft(
            request: CreateRequest(accountID: target.accountID, projectKey: "QA"), accountID: target.accountID,
            projectKey: "QA", summary: "Task", text: "Details", updated: Date(timeIntervalSinceReferenceDate: 500))

        let quit = Drafts(defaults: defaults)
        quit.send(target, text: comment.text, mentions: comment.mentions)
        quit.sendReply(target, root: "9", message: reply)
        quit.update(target) {
            $0.comment = "Next comment"
            $0.setReply("9", next)
        }
        var submitted = task
        submitted.pendingFields = fields
        quit.set(submitted)
        let sentAt = quit[target].commentSentAt
        await quit.waitForSave()
        await waitFor { forms()?.count == 1 }

        for launch in 1...2 {
            let drafts = Drafts(defaults: defaults)
            let items = Outbox.shared.items.filter { $0.accountID == target.accountID }
            XCTAssertEqual(items.count, 3, "launch \(launch)")
            XCTAssertTrue(items.allSatisfy { $0.delivery == .checking })
            let sent = items.first { $0.content == .message(key: "QA-14", root: nil, message: comment) }
            XCTAssertNotNil(sent)
            XCTAssertEqual(sent?.date, sentAt)
            XCTAssertTrue(items.contains { $0.content == .message(key: "QA-14", root: "9", message: reply) })
            let form = items.first { $0.content == .create(task, fields: fields) }
            XCTAssertEqual(form?.id, task.id)
            XCTAssertEqual(form?.date, task.updated)
            XCTAssertNil(drafts[target].pendingComment)
            XCTAssertNil(drafts[target].pendingReply)
            XCTAssertEqual(drafts[target].comment, "Next comment")
            XCTAssertEqual(drafts[target].replies, ["9": next])
            XCTAssertTrue(drafts.creates.isEmpty)
            await drafts.waitForSave()
            await waitFor { forms()?.isEmpty == true }
        }
    }

    /// Two deletions and an edit at once: each shows at once, and the ones Jira refuses come back alone, in place.
    @MainActor func testRefusedDeletesAndEditsComeBackAloneAndInPlace() throws {
        func comment(_ n: Int) -> Comment {
            let at = Date(timeIntervalSinceReferenceDate: Double(n))
            return Comment(
                id: "\(n)", author: nil, body: .document(markdown: "\(n)"), created: at, updated: at, parentId: nil)
        }
        for refused in [[1, 2], [2, 1], [1], [2], []] {
            let writes = IssueWrites()
            var issue = try XCTUnwrap(store().issue)
            issue.fields.comment = CommentPage(comments: (1...4).map(comment), total: 4)
            let jira = issue
            var finishes: [Int: (Bool) -> IssueWrites.Patch?] = [:]
            for n in [1, 2] {
                let (apply, finish) = writes.stage(issue, \.thread, "\(n)") { $0.removeAll { $0.id == "\(n)" } }
                finishes[n] = finish
                apply(&issue)
            }
            let edit = writes.stage(issue, \.thread, "4") { $0[$0.count - 1].body = .document(markdown: "new") }
            edit.apply(&issue)
            XCTAssertEqual(issue.thread?.map(\.id), ["3", "4"])
            XCTAssertEqual(issue.fields.comment?.total, 2)
            // Jira's copy from before the writes, landing meanwhile, does not undo them.
            var late = jira
            writes.overlay(&late)
            XCTAssertEqual(late, issue)
            for n in refused { finishes[n]?(false)?(&issue) }
            for n in [1, 2] where !refused.contains(n) { XCTAssertNil(finishes[n]?(true)) }
            edit.finish(false)?(&issue)
            XCTAssertEqual(issue.thread?.map(\.id), (refused.sorted() + [3, 4]).map(String.init))
            XCTAssertEqual(issue.fields.comment?.total, refused.count + 2)
            XCTAssertEqual(issue.thread?.last, comment(4))
            XCTAssertFalse(writes.hasEdits(issue.key))
        }
    }

    /// Attachments keep Jira's order. Unlike comments, they aren't sorted again by date after an edit.
    @MainActor func testRefusedRemovalsKeepTheirNeighbours() throws {
        let ids = ["d", "b", "c", "a"]
        let files = ids.map {
            Attachment(
                id: $0, filename: $0, mimeType: nil, size: 1, content: URL(filePath: $0),
                thumbnail: nil, created: .now, author: nil)
        }
        let orders = [["d", "b", "c"], ["c", "b", "d"], ["b", "d", "c"]]
        for remove in orders {
            for settle in orders {
                for accepted in [nil, "d", "b", "c"] {
                    for refresh in [false, true] {
                        var issue = try XCTUnwrap(store().issue)
                        issue.fields.attachment = files
                        let writes = IssueWrites()
                        var finish: [String: (Bool) -> IssueWrites.Patch?] = [:]
                        for id in remove {
                            let edit = writes.stage(issue, \.fields.attachment, id) { $0.removeAll { $0.id == id } }
                            finish[id] = edit.finish
                            edit.apply(&issue)
                        }
                        XCTAssertEqual(issue.fields.attachment?.map(\.id), ["a"])
                        if refresh {
                            issue.fields.attachment = files.reversed()
                            writes.rebase(issue)
                            writes.overlay(&issue)
                        }
                        for id in settle {
                            finish[id]?(id == accepted)?(&issue)
                        }
                        XCTAssertEqual(
                            issue.fields.attachment?.map(\.id),
                            (refresh ? ids.reversed() : ids).filter { $0 != accepted })
                    }
                }
            }
        }
    }

    /// A list row has no thread, links or files: an edit of one reaches it as nothing, not as an empty list.
    @MainActor func testAnEditToAThreadLeavesARowWithoutOneAlone() throws {
        let writes = IssueWrites()
        var row = try XCTUnwrap(store().issue)
        let before = row
        let (apply, finish) = writes.stage(row, \.thread, "1") { $0.removeAll() }
        apply(&row)
        finish(false)?(&row)
        XCTAssertEqual(row, before)
    }
}

extension IssueDetailRaceTests {
    @MainActor private func held() -> AccountState {
        let site = URL(string: "https://\(UUID().uuidString.lowercased()).held.invalid")!
        let state = AccountState(account: Account(site: site, email: "", token: "t"))
        state.client.epics = EpicFields(link: "customfield_10100", name: nil, type: nil)
        HeldIssues.jira.withLock { $0 = .init() }
        URLProtocol.registerClass(HeldIssues.self)
        return state
    }
    /// What is kept of an issue: on disk, and among the pages shown last.
    @MainActor private func copies(_ key: String, _ state: AccountState) async -> [Issue?] {
        await DiskCache.drained()
        return [
            DiskCache.load(Issue.self, account: state.account, name: "issue-\(key)"),
            IssueDetailStore.recentSeed(IssueTarget(accountID: state.id, key: key), writes: state.writes)?.issue,
        ]
    }

    /// Each issue passed on the way down a list went on loading to its end, for an answer that was then dropped. One
    /// stopped can still bring an issue, less what it did not wait for: no copy of that is kept (CON-501).
    @MainActor func testTheNextIssueStopsTheRequestsOfTheOneBefore() async throws {
        let state = held()
        defer {
            URLProtocol.unregisterClass(HeldIssues.self)
            DiskCache.remove(state.account)
        }
        let store = IssueDetailStore()
        /// Leaves `key` for QA-2 while the answer `name` is out.
        func pass(_ key: String, _ name: String) async {
            HeldIssues.hold(name)
            let left = Task { await store.load(state, key: key) }
            await waitFor("\(name) not asked for") { HeldIssues.held == [name] }
            await store.load(state, key: "QA-2")
            await waitFor("\(name) not stopped") { HeldIssues.stopped == [name] }
            HeldIssues.release()
            await left.value
            XCTAssertEqual(store.displayed?.key, "QA-2")
            XCTAssertEqual(store.issue?.key, "QA-2")
            XCTAssertNil(store.error)
        }
        for name in ["QA-1", "epic"] {
            await pass("QA-1", name)
            let kept = await copies("QA-1", state)
            XCTAssertEqual(kept, [nil, nil], name)
        }
        // A list's copy lacks a comment: the page asks for it before it shows.
        let short = issueJSON("QA-3", id: "3", more: #","comment":{"comments":[],"total":1}"#)
        state.rememberRow(try state.client.decoder.decode(Issue.self, from: Data(short.utf8)))
        await pass("QA-3", "comments")

        // There and back before any answer: the page is whole, and so is what is kept of it.
        HeldIssues.hold("QA-1", "QA-4")
        let first = Task { await store.load(state, key: "QA-1") }
        await waitFor { HeldIssues.held == ["QA-1"] }
        let second = Task { await store.load(state, key: "QA-4") }
        await waitFor { HeldIssues.held.last == "QA-4" }
        let third = Task { await store.load(state, key: "QA-1") }
        await waitFor { HeldIssues.held.last == "QA-1" }
        await waitFor("both not stopped") { HeldIssues.stopped == ["QA-1", "QA-4"] }
        HeldIssues.release()
        for load in [first, second, third] { await load.value }
        XCTAssertEqual(store.displayed?.key, "QA-1")
        XCTAssertEqual(store.issue?.fields.parent?.fields.summary, "Epic")
        let kept = await copies("QA-1", state)
        XCTAssertEqual(kept, [store.issue, store.issue])

        // Shown from memory at once, its fresh copy still on the way.
        await store.load(state, key: "QA-2")
        await pass("QA-1", "epic")
        let still = await copies("QA-1", state)
        XCTAssertEqual(still, kept)
    }

    /// Its window closed, or asked for once more, an issue on its way is still the one wanted.
    @MainActor func testOnlyAnotherIssueStopsALoad() async throws {
        let state = held()
        defer {
            URLProtocol.unregisterClass(HeldIssues.self)
            DiskCache.remove(state.account)
        }
        let store = IssueDetailStore()
        HeldIssues.hold("QA-1")
        let load = Task { await store.load(state, key: "QA-1") }
        await waitFor { HeldIssues.held == ["QA-1"] }
        store.paused = true  // as `IssueWindows` closes one: the page's task ends with it
        load.cancel()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(HeldIssues.stopped, [])
        HeldIssues.release()
        await load.value
        XCTAssertEqual(store.issue?.fields.parent?.fields.summary, "Epic")
        let kept = await copies("QA-1", state)
        XCTAssertEqual(kept, [store.issue, store.issue])

        HeldIssues.hold("QA-1")
        let (one, two) = (Task { await store.load(state, key: "QA-1") }, Task { await store.load(state, key: "QA-1") })
        await waitFor { HeldIssues.held == ["QA-1", "QA-1"] }
        XCTAssertEqual(HeldIssues.stopped, [])
        HeldIssues.release()
        _ = await (one.value, two.value)
    }

    /// The issue a check asks for is every page's that checks it: one going on to another leaves it to the rest.
    @MainActor func testTheNextIssueLeavesASharedCheckAlone() async throws {
        let state = held()
        defer {
            URLProtocol.unregisterClass(HeldIssues.self)
            DiskCache.remove(state.account)
        }
        let (preview, window) = (IssueDetailStore(), IssueDetailStore())
        for store in [preview, window] { await store.load(state, key: "QA-1") }
        HeldIssues.hold("QA-1")
        HeldIssues.jira.withLock { $0.summary = "Changed" }
        let checks = [preview, window].map { store in Task { await store.check(state, key: "QA-1", children: false) } }
        await waitFor { HeldIssues.held == ["QA-1"] }
        await preview.load(state, key: "QA-2")
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(HeldIssues.stopped, [])
        HeldIssues.release()
        for check in checks { await check.value }
        XCTAssertEqual(preview.issue?.key, "QA-2")
        XCTAssertEqual(window.issue?.fields.summary, "Changed")
        XCTAssertEqual(window.issue?.fields.parent?.fields.summary, "Epic")
    }
}

extension IssueDetailRaceTests {
    @MainActor func testRollbackUsesLatestConfirmedNetworkFieldOnly() throws {
        let writes = IssueWrites()
        var issue = try XCTUnwrap(store().issue)
        let finish = writes.stage(issue, \.fields.summary, "Pending")
        issue.fields.summary = "Remote edit"
        writes.rebase(issue)
        issue.fields.summary = "Stale disk copy"
        writes.overlay(&issue)
        XCTAssertEqual(issue.fields.summary, "Pending")
        finish(false)?(&issue)
        XCTAssertEqual(issue.fields.summary, "Remote edit")
    }
}

extension IssueDetailRaceTests {
    @MainActor func testPartialBatchRollsBackOnlyTheFailedRow() async throws {
        let writes = IssueWrites()
        let first = try XCTUnwrap(store().issue)
        let second = try JSONDecoder().decode(Issue.self, from: Data(issueJSON("QA-2", id: "2", summary: "Two").utf8))
        var rows = [first, second]
        let job = writes.batch(
            rows, \.fields.summary, to: { _ in "Provisional" },
            publish: { keys, patch in
                for i in rows.indices where keys.contains(rows[i].key) { patch(&rows[i]) }
            },
            send: { key, _ in
                if key == "QA-2" { throw URLError(.timedOut) }
            })
        XCTAssertEqual(rows.map(\.fields.summary), ["Provisional", "Provisional"])
        var fresh = first
        writes.overlay(&fresh)
        XCTAssertEqual(fresh.fields.summary, "Provisional")
        do {
            try await job()
            XCTFail("Expected the second request to fail")
        } catch { XCTAssertEqual((error as? URLError)?.code, .timedOut) }
        XCTAssertEqual(rows.map(\.fields.summary), ["Provisional", "Two"])
        XCTAssertFalse(writes.hasEdits(first.key))
        XCTAssertFalse(writes.hasEdits(second.key))
    }

    @MainActor func testDropBackToTheFirstColumnWhileAMoveIsPending() async throws {
        let board = BoardStore()
        let state = AccountState(
            account: Account(site: URL(string: "https://moves.atlassian.net")!, email: "e", token: "t"))
        let issue = try XCTUnwrap(store().issue)
        let a = issue.fields.status
        let b = Status(id: "2", name: "Open", statusCategory: a.statusCategory)
        func column(_ s: Status) -> BoardConfiguration.Column {
            .init(name: s.name, statuses: [.init(id: s.id)], min: nil, max: nil)
        }
        board.config = BoardConfiguration(type: "kanban", columnConfig: .init(columns: [column(a), column(b)]))
        func cards() -> [Int] { board.lanes(.none)[0].columns.map(\.count) }
        for lastFails in [false, true] {
            board.issues = [issue]
            var starts: [Status] = []
            var finishes = 0
            let gate = WriteGate()
            func publish(_ status: Status) {
                board.apply(
                    .init(targets: [.init(accountID: state.id, key: issue.key)], change: { $0.fields.status = status }),
                    account: state.id)
            }
            let first = board.move(issue, to: column(b), state: state, publish: publish, finish: { finishes += 1 }) {
                old in
                starts.append(old)
                await gate.wait()
                return b
            }
            XCTAssertEqual(cards(), [0, 1])
            let second = board.move(issue, to: column(a), state: state, publish: publish, finish: { finishes += 1 }) {
                old in
                starts.append(old)
                if lastFails { throw URLError(.timedOut) }
                return a
            }
            XCTAssertNotNil(second)
            XCTAssertEqual(cards(), [1, 0])
            await gate.open()
            await first?.value
            await second?.value
            XCTAssertEqual(starts, [a, b])
            XCTAssertEqual(finishes, 1)
            XCTAssertEqual(board.issues.first?.fields.status, lastFails ? b : a)
            XCTAssertEqual(cards(), lastFails ? [0, 1] : [1, 0])
        }
    }
}

extension IssueDetailRaceTests {
    @MainActor func testLateBoardPagesCannotRevertAStagedOrAcceptedChange() throws {
        let writes = IssueWrites()
        let old = try XCTUnwrap(store().issue)
        let start = writes.versions
        let finish = writes.stage(old, \.fields.summary, "Pending")
        let visible = writes.reconcile([old], since: start, current: [old])
        XCTAssertEqual(visible.first?.fields.summary, "Pending")
        writes.committed(old.key, id: nil)
        XCTAssertNil(finish(true))
        var confirmed = old
        confirmed.fields.summary = "Confirmed"
        let late = writes.reconcile([old], since: start, current: [confirmed])
        XCTAssertEqual(late.first?.fields.summary, "Confirmed")
        let newRead = writes.reconcile([old], since: writes.versions, current: [confirmed])
        XCTAssertEqual(newRead.first?.fields.summary, "Old")
    }
}

extension IssueDetailRaceTests {
    private struct Field: View {
        let wanted: Bool
        @State private var text = "x"
        @FocusState private var focused: Bool
        var body: some View { TextEditor(text: $text).focused($focused).focusSoon($focused, if: wanted) }
    }

    /// CON-353: an issue with an editor left open took the keyboard from the list as the arrows came to it.
    @MainActor func testAnEditorBroughtBackByItsDraftLeavesTheKeyboard() throws {
        let window = NSWindow(
            contentRect: NSRect(x: -30_000, y: -30_000, width: 700, height: 700), styleMask: [.titled],
            backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.orderFrontRegardless()
        defer { window.close() }
        func writing(_ view: some View) -> Bool {
            window.contentView = NSHostingView(rootView: AnyView(view))
            window.makeFirstResponder(nil)
            window.layoutIfNeeded()
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.4))
            return window.firstResponder is NSTextView
        }
        // Off screen too, an editor that asks for the keyboard has it: without this the rest would prove nothing.
        XCTAssertTrue(writing(Field(wanted: true)))
        XCTAssertFalse(writing(Field(wanted: false)))

        let session = Session()
        let state = AccountState(account: Account(site: URL(string: "https://drafts.invalid")!, email: "e", token: "t"))
        state.colorName = "blue"  // not dealt one, which is saved
        session.attach(state)
        let target = IssueTarget(accountID: state.id, key: "QA-1")
        defer { Drafts.shared.update(target) { $0 = IssueDraft() } }
        for draft in [IssueDraft(description: "left open"), IssueDraft(summary: "Refused")] {
            Drafts.shared.update(target) { $0 = draft }
            let issue = try XCTUnwrap(store().issue)
            let page = IssueDetailStore(
                seed: PageSeed(
                    target: target, issue: issue, children: [], related: [:], editMeta: nil, transitions: [],
                    sprints: []))
            XCTAssertFalse(
                writing(
                    IssueDetailView(target: target, writes: state.writes, open: { _ in }, store: page)
                        .environment(session).environment(\.jira, state)))
            XCTAssertEqual(Drafts.shared.issues[target], draft, "kept until the reader does something with it")
        }
    }

    /// The window server turns the busy symbol from a write's start to its end, and in full screen too, where the
    /// toolbar moves to a window of its own (CON-349).
    @MainActor func testTheBusySymbolTurnsForAsLongAsItIsOn() throws {
        let windows = (0..<2).map { _ in
            NSWindow(
                contentRect: .init(x: 0, y: 0, width: 80, height: 80), styleMask: .borderless, backing: .buffered,
                defer: false)
        }
        for w in windows { w.isReleasedWhenClosed = false }
        let symbol = BusySymbolView()
        windows[0].contentView?.addSubview(symbol)
        symbol.draw()
        let spokes = try XCTUnwrap(symbol.layer?.sublayers)
        XCTAssertEqual(spokes.count, 8)
        XCTAssertTrue(spokes.allSatisfy { $0.contents != nil })
        func turning() -> Int { spokes.count { $0.animation(forKey: "light") != nil } }
        func pass() {
            CATransaction.flush()
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        }
        XCTAssertTrue(symbol.isHidden)
        symbol.on = true
        pass()
        XCTAssertFalse(symbol.isHidden)
        XCTAssertEqual(turning(), 8)
        windows[1].contentView?.addSubview(symbol)
        pass()
        XCTAssertEqual(turning(), 8, "in the window it moved to")
        symbol.on = false
        XCTAssertTrue(symbol.isHidden)
        XCTAssertEqual(turning(), 0)
    }

    /// The busy symbol in a toolbar has the pixels of the system's own, at 1x and 2x, light and dark, also when the
    /// look changes under it (CON-349).
    @MainActor func testTheBusySymbolLooksAsTheSystemsDoes() throws {
        final class Scaled: NSWindow {
            var scale: CGFloat = 1
            override var backingScaleFactor: CGFloat { scale }
            override func constrainFrameRect(_ frame: NSRect, to screen: NSScreen?) -> NSRect { frame }
        }
        struct Bar: View {
            let ours: Bool
            var body: some View {
                Color.clear.frame(width: 600, height: 80).toolbar {
                    ToolbarItem {
                        Button {
                        } label: {
                            Label {
                                Text("Refresh")
                            } icon: {
                                Image(systemName: "progress.indicator").opacity(ours ? 0 : 1)
                                    .overlay { if ours { BusySymbol(on: true) } }
                            }
                        }
                    }
                }
            }
        }
        func find(_ v: NSView, _ name: String) -> NSView? {
            String(describing: type(of: v)).hasPrefix(name) ? v : v.subviews.lazy.compactMap { find($0, name) }.first
        }
        /// The toolbar button's pixels, every spoke at full light.
        func pixels(_ w: NSWindow) throws -> [UInt8] {
            let item = try XCTUnwrap(w.contentView?.superview.flatMap { find($0, "ToolbarItemHostingView") })
            for spoke in find(item, "BusySymbolView")?.layer?.sublayers ?? [] {
                spoke.removeAllAnimations()
                spoke.opacity = 1
            }
            item.layoutSubtreeIfNeeded()
            item.displayIfNeeded()
            let s = w.backingScaleFactor
            let (width, height) = (Int(item.bounds.width * s), Int(item.bounds.height * s))
            var bytes = [UInt8](repeating: 0, count: width * height * 4)
            try bytes.withUnsafeMutableBytes {
                let ctx = try XCTUnwrap(
                    CGContext(
                        data: $0.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
                ctx.scaleBy(x: s, y: s)
                item.layer?.render(in: ctx)
            }
            return bytes
        }
        for scale in [1, 2] as [CGFloat] {
            let windows = [false, true].map { ours in
                let w = Scaled(contentViewController: NSHostingController(rootView: Bar(ours: ours)))
                w.scale = scale
                w.isReleasedWhenClosed = false
                w.alphaValue = 0  // a toolbar has no items until its window is on screen
                w.setFrameOrigin(NSPoint(x: -9000, y: -9000))
                w.orderBack(nil)
                return w
            }
            defer { for w in windows { w.close() } }
            for look in [
                NSAppearance.Name.aqua, .darkAqua, .accessibilityHighContrastAqua, .accessibilityHighContrastDarkAqua,
            ] {
                for w in windows { w.appearance = NSAppearance(named: look) }
                RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.4))
                let (system, ours) = (try pixels(windows[0]), try pixels(windows[1]))
                XCTAssertGreaterThan(system.max() ?? 0, 40, "nothing drawn to compare with")
                XCTAssertEqual(system.count, ours.count)
                let apart = zip(system, ours).map { abs(Int($0) - Int($1)) }.max() ?? 0
                XCTAssertLessThan(apart, 16, "\(look.rawValue) at \(scale)x")
            }
        }
    }
}
