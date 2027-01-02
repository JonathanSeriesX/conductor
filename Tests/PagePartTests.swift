import Quartz
import SwiftUI
import Synchronization
import XCTest

@testable import Conductor

/// Takes every write to parts.atlassian.net and keeps it; offline for every read.
private final class PartsStub: StubProtocol {
    static let writes = Mutex<[(line: String, body: String)]>([])
    /// Jira says no to every write.
    static let refuses = Mutex(false)
    /// The issue's comments in Jira, once a test gives it some.
    static let thread = Mutex<String?>(nil)
    /// The issue itself, likewise.
    static let issue = Mutex<String?>(nil)
    /// What its comment 9 says there.
    static let comment = Mutex("Hello")
    override class func canInit(with request: URLRequest) -> Bool { request.url?.host() == "parts.atlassian.net" }
    override func startLoading() {
        if request.httpMethod == "GET", request.url?.path().hasSuffix("/issue/QA-1/comment") == true,
            let thread = Self.thread.withLock({ $0 })
        {
            answer(thread)
            return
        }
        if request.httpMethod == "GET", request.url?.path().hasSuffix("/issue/QA-1") == true,
            let issue = Self.issue.withLock({ $0 })
        {
            answer(issue)
            return
        }
        // A save looks at Jira's copy first.
        if request.httpMethod == "GET", request.url?.path().hasSuffix("/issue/QA-1/comment/9") == true {
            let text = Self.comment.withLock { $0 }
            answer(
                #"{"id":"9","created":"2026-10-05T09:56:55.551+0300","updated":"2026-10-05T09:56:55.551+0300","body":{"type":"doc","version":1,"content":[{"type":"paragraph","content":[{"type":"text","text":"\#(text)"}]}]}}"#
            )
            return
        }
        if request.httpMethod == "GET", request.url?.query() == "fields=description" {
            answer(issueJSON())
            return
        }
        guard let method = request.httpMethod, method != "GET", let path = request.url?.path(),
            path.contains("/issue/QA-")
        else {
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
            return
        }
        let line = method + " " + path.replacing(/.*\/issue/, with: "issue")
        Self.writes.withLock { $0.append((line, String(decoding: sent, as: UTF8.self))) }
        answer("", status: Self.refuses.withLock { $0 } ? 400 : 204)
    }
}

/// Files asked for, each on its way until the test lets it land.
private final class HeldFiles: StubProtocol {
    static let held = Mutex<[@Sendable () -> Void]>([])
    override class func canInit(with request: URLRequest) -> Bool { true }
    override func startLoading() {
        nonisolated(unsafe) let me = self
        Self.held.withLock { $0.append { me.answer("text") } }
    }
}

/// The test host is not the active app, so no window of its is key: `window` stands in for one.
@MainActor enum KeyWindow {
    static weak var window: NSWindow?
    static func stand(in w: NSWindow?) {
        if (window == nil) != (w == nil) {
            method_exchangeImplementations(
                class_getInstanceMethod(NSApplication.self, #selector(getter: NSApplication.keyWindow))!,
                class_getInstanceMethod(NSApplication.self, #selector(getter: NSApplication.standInKeyWindow))!)
        }
        window = w
    }
}
extension NSApplication {
    @objc fileprivate dynamic var standInKeyWindow: NSWindow? { KeyWindow.window }
}

/// VoiceOver said to be on, and off again, as the system tells SwiftUI.
@MainActor private enum VoiceOver {
    static func swap() {
        NSWorkspace.shared.willChangeValue(forKey: "voiceOverEnabled")
        method_exchangeImplementations(
            class_getInstanceMethod(NSWorkspace.self, #selector(getter: NSWorkspace.isVoiceOverEnabled))!,
            class_getInstanceMethod(NSWorkspace.self, #selector(getter: NSWorkspace.standInVoiceOver))!)
        NSWorkspace.shared.didChangeValue(forKey: "voiceOverEnabled")
    }
}
extension NSWorkspace {
    @objc fileprivate dynamic var standInVoiceOver: Bool { true }
}

/// The issue page is drawn part by part (`Part`): a part that misses a change it shows stands as it was.
@MainActor final class PagePartTests: XCTestCase {
    private var session: Session!
    private var state: AccountState!
    private var hint: Data?
    private var target: IssueTarget { IssueTarget(accountID: state.id, key: "QA-1") }

    func testDirectSelectionDropsBackBeforeTheFirstPagePass() {
        let linked = IssueTarget(accountID: state.id, key: "QA-2")
        let other = IssueTarget(accountID: UUID(), key: linked.key)
        var trail = IssueWindow.Trail(destination: linked, issues: [target])
        XCTAssertEqual(trail.at(linked, opening: nil).issues, [target])
        XCTAssertTrue(trail.at(target, opening: nil).issues.isEmpty)
        XCTAssertTrue(trail.at(other, opening: nil).issues.isEmpty)
        XCTAssertTrue(trail.at(linked, opening: ObjectIdentifier(state)).issues.isEmpty)
        XCTAssertNil(trail.back(from: target, opening: nil))
        XCTAssertEqual(trail.back(from: linked, opening: nil), target)
        XCTAssertFalse(trail.at(target, opening: nil).forward)
        XCTAssertNil(trail.back(from: target, opening: nil))
        XCTAssertTrue(trail.at(linked, opening: nil).forward)
    }

    override func setUp() async throws {
        session = Session(accounts: [])
        hint = UserDefaults.conductor.data(forKey: "lastIssueWindows")
        state = AccountState(
            account: Account(site: URL(string: "https://parts.atlassian.net")!, email: "e", token: "t"))
        state.colorName = "blue"  // not dealt one, which is saved
        state.me = try JSONDecoder().decode(
            JiraUser.self, from: Data(#"{"accountId":"me","displayName":"Me"}"#.utf8))
        session.attach(state)
        Drafts.shared.update(target) { $0 = IssueDraft() }
        URLProtocol.registerClass(PartsStub.self)
        PartsStub.writes.withLock { $0 = [] }
        PartsStub.refuses.withLock { $0 = false }
        PartsStub.thread.withLock { $0 = nil }
        PartsStub.issue.withLock { $0 = nil }
        PartsStub.comment.withLock { $0 = "Hello" }
    }

    override func tearDown() async throws {
        for w in NSApp.windows where w.delegate is IssueWindowController && w.isVisible { w.close() }
        try await Task.sleep(for: .milliseconds(100))  // their bookkeeping
        Drafts.shared.update(target) { $0 = IssueDraft() }
        Outbox.shared.forget(account: state.id)
        UserDefaults.conductor.set(hint, forKey: "lastIssueWindows")
        URLProtocol.unregisterClass(PartsStub.self)
    }

    /// Reusing a preview must preserve pending edits and the outgoing page, even offline.
    func testRevisitingACachedPreviewKeepsBothIssuesAndPendingWrites() async throws {
        let other = IssueTarget(accountID: state.id, key: "QA-2")
        func page(_ t: IssueTarget) throws -> IssueDetailStore {
            let json = issueJSON(t.key, id: t.key, summary: t.key, more: #","comment":{"comments":[],"total":0}"#)
            let issue = try state.client.decoder.decode(Issue.self, from: Data(json.utf8))
            return IssueDetailStore(
                seed: PageSeed(
                    target: t, issue: issue, children: [], related: [:], editMeta: nil, transitions: [], sprints: []))
        }

        let first = try page(target)
        let second = try page(other)
        let original = try XCTUnwrap(first.issue)
        await first.load(state, key: "QA-0")
        let settle = state.writes.stage(original, \.fields.summary, "Pending")
        second.paused = true  // only the selection can supply this page, never a later load
        func preview(_ t: IssueTarget) -> some View {
            IssueDetailView(target: t, writes: state.writes, open: { _ in }, embedded: true, store: second)
                .environment(session).environment(\.jira, state).frame(width: 610, height: 770)
        }
        let w = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 610, height: 770), styleMask: [.titled],
            backing: .buffered, defer: false)
        w.isReleasedWhenClosed = false
        defer { w.close() }
        let host = NSHostingView(rootView: preview(other))
        w.contentView = host
        w.layoutIfNeeded()
        func select(_ t: IssueTarget) {
            host.rootView = preview(t)
            host.layoutSubtreeIfNeeded()
        }

        select(target)
        await waitFor { second.displayed == target && second.page.summary == "Pending" }
        XCTAssertTrue(second.holds(state, target.key))
        select(other)
        await waitFor { second.page.summary == other.key }
        XCTAssertNotNil(settle(false))
        select(target)
        await waitFor {
            second.page.summary == original.fields.summary
                && !views(w.contentView, CommentThreadView.self).isEmpty
        }
        select(IssueTarget(accountID: UUID(), key: other.key))
        await waitFor { views(w.contentView, CommentThreadView.self).isEmpty }
        XCTAssertEqual(second.displayed, target)
    }

    // MARK: ⌘↩

    private func views<V: NSView>(_ v: NSView?, _: V.Type) -> [V] {
        guard let v else { return [] }
        return ((v as? V).map { [$0] } ?? []) + v.subviews.flatMap { views($0, V.self) }
    }
    /// Text being written, from the top of the page down.
    private func editors(_ w: NSWindow) -> [NSTextView] {
        views(w.contentView, NSTextView.self).filter { $0.isEditable && !$0.isHiddenOrHasHiddenAncestor }
            .sorted { $0.convert($0.bounds, to: nil).maxY > $1.convert($1.bounds, to: nil).maxY }
    }

    /// The composer for a new comment can be above or below the thread, depending on the saved sort.
    private func inlineEditor(_ w: NSWindow) -> NSTextView? {
        guard let thread = views(w.contentView, CommentThreadView.self).first else { return nil }
        return editors(w).first { $0.isDescendant(of: thread) }
    }

    /// The issue's window once its thread and all its editors are there.
    private func open(editors count: Int = 1, twoThreads: Bool = false) async throws -> NSWindow {
        let json = issueJSON(
            more: """
                ,"comment":{"comments":[{"id":"9","author":{"accountId":"me","displayName":"Me"},
                "created":"2026-10-05T09:56:55.551+0300","updated":"2026-10-05T09:56:55.551+0300",
                "body":{"type":"doc","version":1,"content":[{"type":"paragraph","content":[{"type":"text","text":"Hello"}]}]}}],"total":1}
                """)
        var issue = try state.client.decoder.decode(Issue.self, from: Data(json.utf8))
        if twoThreads {
            issue.thread?.append(
                Comment(
                    id: "10", author: nil, body: .document(markdown: "Other"), created: .now, updated: .now,
                    parentId: nil))
        }
        let store = IssueDetailStore(
            seed: PageSeed(
                target: target, issue: issue, children: [],
                related: [:], editMeta: nil, transitions: [], sprints: []))
        let away = Task { await store.load(state, key: "QA-0") }  // leaving it keeps it among the recent pages
        await away.value
        IssueWindows.open(target)
        let window = try XCTUnwrap(IssueWindows.window(for: target))
        await IssueWindows.opening?.value
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
        await waitFor("no page") {
            !views(window.contentView, CommentThreadView.self).isEmpty && editors(window).count == count
        }
        return window
    }

    /// Gives `editor` the keyboard. Its buttons get their shortcuts, and the last editor's lose them, in SwiftUI's next
    /// updates: ten short waits, an idle pass of the run loop each, as one long wait on a busy Mac could see none.
    private func focus(_ editor: NSTextView?, in w: NSWindow) async throws {
        w.makeFirstResponder(try XCTUnwrap(editor, "no editor"))
        for _ in 0..<10 { try await Task.sleep(for: .milliseconds(10)) }
    }

    /// The reply or edit box in the thread, once it is there, holds `text` and has taken the keyboard.
    private func focusedInlineEditor(_ w: NSWindow, _ text: String, line: UInt = #line) async throws -> NSTextView {
        await waitFor("no box in the thread", line: line) {
            inlineEditor(w)?.string == text && w.firstResponder === inlineEditor(w)
        }
        let editor = try XCTUnwrap(inlineEditor(w), line: line)
        try await focus(editor, in: w)
        return editor
    }

    /// What the alert over `w` says, title and all.
    private func said(in w: NSWindow) -> [String] {
        views(w.attachedSheet?.contentView, NSTextField.self).map(\.stringValue)
    }

    private func escape(in w: NSWindow) -> Bool { press("\u{1b}", 53, [], in: w) }
    /// ⌘↩, as soon as a button takes it: one is enabled in the update after the text it sends.
    private func send(in w: NSWindow, line: UInt = #line) async {
        await waitFor("nothing on the page takes ⌘↩", line: line) { press("\r", 36, .command, in: w) }
    }

    /// Types `text` into `editor` and presses ⌘↩ in it: what reached Jira.
    private func commandReturn(_ text: String, in editor: NSTextView?, of w: NSWindow) async throws -> [String] {
        let editor = try XCTUnwrap(editor, "no editor")
        try await focus(editor, in: w)
        // As fast as it comes, and ⌘↩ straight after the last letter: the page has not heard of them all (CON-315).
        for letter in text {
            editor.insertText(String(letter), replacementRange: editor.selectedRange())
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(press("\r", 36, .command, in: w), "nothing on the page takes ⌘↩")
        await waitFor("nothing was sent") { PartsStub.writes.withLock { !$0.isEmpty } }
        return PartsStub.writes.withLock { $0.filter { $0.body.contains(text) }.map(\.line) }
    }

    /// The button has the shortcut only while its editor has the keyboard; the box around it was not drawn again for
    /// that, and ⌘↩ posted nothing (CON-349).
    func testCommandReturnPostsTheComment() async throws {
        let w = try await open()
        let sent = try await commandReturn("A new comment", in: editors(w).first, of: w)
        XCTAssertEqual(sent, ["POST issue/QA-1/comment"])
        await waitFor { !Drafts.shared.sending.contains(target) }
        XCTAssertFalse(Outbox.shared.items.contains { $0.draftID.target == target })
    }

    /// What Jira's comment endpoint answers: one comment of this account's.
    private func thread(_ text: String, id: String, parent: String? = nil, created: Date) -> String {
        let date = created.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true))
        let parent = parent.map { #","parentId":"\#($0)""# } ?? ""
        return
            #"{"total":1,"comments":[{"id":"\#(id)","author":{"accountId":"me","displayName":"Me"},"created":"\#(date)","updated":"\#(date)","body":{"type":"doc","version":1,"content":[{"type":"paragraph","content":[{"type":"text","text":"\#(text)"}]}]}\#(parent)}]}"#
    }

    /// The thread has the same words from months ago: they are another comment, not this one's receipt (CON-481).
    func testTheSameWordsAsAnOlderCommentArePosted() async throws {
        PartsStub.thread.withLock { $0 = thread("Hello", id: "9", created: .now.addingTimeInterval(-90 * 86400)) }
        let w = try await open()
        let sent = try await commandReturn("Hello", in: editors(w).first, of: w)
        XCTAssertEqual(sent, ["POST issue/QA-1/comment"])
        await waitFor { !Drafts.shared.sending.contains(target) }
        XCTAssertNil(w.attachedSheet)
    }

    /// A send without an answer, taken back with Edit and sent again as it was, while Jira has it: the page shows
    /// Jira's copy, posts nothing and says why (CON-481).
    func testATextTakenBackFromOutboxIsNotPostedTwice() async throws {
        let w = try await open()
        for root in [nil, "9"] {
            let item = OutboxItem(
                accountID: state.id,
                content: .message(key: "QA-1", root: root, message: .init(text: "Again", mentions: [:])),
                date: .now.addingTimeInterval(-3600), delivery: .unconfirmed)
            PartsStub.thread.withLock {
                $0 = thread("Again", id: root == nil ? "20" : "21", parent: root, created: item.date)
            }
            Outbox.shared.add(item)
            let draft = try XCTUnwrap(Outbox.shared.edit(item))
            XCTAssertTrue(IssueWindows.resumeIfOpen(draft))
            await waitFor("the text is not back in its editor") {
                (w.firstResponder as? NSTextView)?.string == "Again"
            }
            try await focus(w.firstResponder as? NSTextView, in: w)
            await send(in: w)
            await waitFor("nothing says why") { w.attachedSheet != nil }
            let sheet = try XCTUnwrap(w.attachedSheet)
            let said = views(sheet.contentView, NSTextField.self).map(\.stringValue)
            XCTAssertTrue(said.contains("Already posted"), "\(said)")
            XCTAssertTrue(
                said.contains("\u{2068}QA-1\u{2069} — Jira already received this, so we didn’t send it again."),
                "\(said)")
            w.endSheet(sheet)
            await waitFor {
                !Drafts.shared.sending.contains(target) && !Drafts.shared.sendingReplies.contains(target)
            }
            XCTAssertTrue(PartsStub.writes.withLock { $0.isEmpty })
            XCTAssertFalse(Outbox.shared.items.contains { $0.draftID.target == target })
            XCTAssertFalse(Drafts.shared.contains(draft))
            let shown = views(w.contentView, CommentThreadView.self).first?.comments.filter {
                $0.body.plainText == "Again"
            }
            XCTAssertEqual(Set(shown?.map(\.id) ?? []), root == nil ? ["20"] : ["20", "21"])
        }
    }

    /// The key's Latin letters came first, so an Arabic alert ran left to right, its words out of order (CON-511).
    func testARefusalNamedByItsIssueRunsTheWayItsReasonDoes() throws {
        struct Refusal: LocalizedError { let errorDescription: String? }
        let store = IssueDetailStore()
        func line(_ text: String) -> CTLine {
            CTLineCreateWithAttributedString(
                NSAttributedString(string: text, attributes: [.font: NSFont.systemFont(ofSize: 13)]))
        }
        for (reason, rightToLeft) in [("تعذر الاتصال بـ Jira الآن.", true), ("Jira can't be reached now.", false)] {
            store.refused(target, Refusal(errorDescription: reason), owner: state.account.writeOwner)
            let said = try XCTUnwrap(store.error)
            let laid = line(said)
            let key = CTLineGetOffsetForStringIndex(laid, (said as NSString).range(of: "QA-1").location, nil)
            let word = CTLineGetOffsetForStringIndex(laid, (said as NSString).range(of: "Jira").location, nil)
            let stop = CTLineGetOffsetForStringIndex(laid, said.utf16.count - 1, nil)
            XCTAssertEqual(key > word, rightToLeft, said)
            XCTAssertEqual(word > stop, rightToLeft, said)
            // The marks around the key take no room.
            XCTAssertEqual(
                CTLineGetTypographicBounds(laid, nil, nil, nil),
                CTLineGetTypographicBounds(line("QA-1 — \(reason)"), nil, nil, nil), accuracy: 0.01)
        }
    }

    /// A save that finds the same part changed in Jira is no failure: its alert has a title of its own (CON-532).
    func testAnEditConflictHasATitleOfItsOwn() throws {
        let store = IssueDetailStore()
        store.refused(target, EditConflict(current: .empty), owner: state.account.writeOwner)
        XCTAssertNotNil(store.error)
        XCTAssertEqual(store.errorTitle, String(localized: "Changed in Jira"))
        store.error = nil
        // The next error, whatever it is, does not take it over.
        store.refused(target, URLError(.badServerResponse), owner: state.account.writeOwner)
        XCTAssertNotNil(store.error)
        XCTAssertNil(store.errorTitle)
        store.refused(target, EditConflict(current: .empty), owner: state.account.writeOwner)
        store.error = "Couldn't load"
        XCTAssertNil(store.errorTitle)
    }

    /// Edit in Outbox with the issue's window open and the editor in use, empty or with the next text in it. The editor
    /// went on without the text taken back, and the next key saved the draft without it (CON-519).
    func testATextTakenBackFromOutboxIsInTheEditorAlreadyOpen() async throws {
        for (root, next) in [(nil, ""), (nil, "Next"), ("9", ""), ("9", "Next")] as [(String?, String)] {
            let w = try await open()
            var box = try XCTUnwrap(editors(w).first)
            if root != nil {
                try XCTUnwrap(views(w.contentView, CommentThreadView.self).first).onReply("9")
                box = try await focusedInlineEditor(w, "")
            }
            try await focus(box, in: w)
            if !next.isEmpty { try type(next, into: box) }
            let item = OutboxItem(
                accountID: state.id,
                content: .message(key: "QA-1", root: root, message: .init(text: "@Sam Held", mentions: ["Sam": "42"])),
                delivery: .notSent("Offline"))
            Outbox.shared.add(item)
            let draft = try XCTUnwrap(Outbox.shared.edit(item))
            XCTAssertTrue(IssueWindows.resumeIfOpen(draft))
            let all = Drafts.joined("@Sam Held", next)
            await waitFor("\(root ?? "comment"): not in the editor") {
                (w.firstResponder as? NSTextView)?.string == all
            }
            func saved() -> IssueDraft.Message? {
                let draft = Drafts.shared[target]
                return root == nil
                    ? .init(text: draft.comment, mentions: draft.commentMentions) : draft.replies?["9"]
            }
            let editor = try XCTUnwrap(w.firstResponder as? NSTextView)
            editor.setSelectedRange(NSRange(location: editor.string.utf16.count, length: 0))
            try type("!", into: editor)
            XCTAssertEqual(saved(), .init(text: all + "!", mentions: ["Sam": "42"]))
            let undo = try XCTUnwrap(editor.undoManager)
            undo.undo()
            await waitFor("\(root ?? "comment"): Undo took more than the key") { saved()?.text == all }
            XCTAssertFalse(undo.canUndo)
            w.close()
            try await Task.sleep(for: .milliseconds(200))
            Drafts.shared.update(target) { $0 = IssueDraft() }
        }
    }

    /// Move to Comment, in Drafts or on the page in another window, with the comment box in use: as after Edit in Outbox,
    /// the box went on without the reply, and the next key saved the draft without it (CON-521).
    func testAReplyMovedToTheCommentIsInTheBoxAlreadyOpen() async throws {
        PartsStub.issue.withLock { $0 = issueJSON(more: #","comment":{"comments":[],"total":0}"#) }
        for (folder, next) in [(true, ""), (true, "Next"), (false, ""), (false, "Next")] {
            let w = try await open()
            let box = try XCTUnwrap(editors(w).first)
            try await focus(box, in: w)
            if !next.isEmpty { try type(next, into: box) }
            Drafts.shared.update(target) { $0.setReply("99", .init(text: "@Sam Held", mentions: ["Sam": "42"])) }
            let other =
                folder
                ? SpokenWindow(
                    DraftDetail(selection: .constant(.message(target, root: "99"))).environment(session)
                        .frame(width: 610, height: 900))
                : SpokenWindow(
                    IssueDetailView(
                        target: target, writes: state.writes, open: { _ in }, embedded: true,
                        store: IssueDetailStore()
                    )
                    .environment(session).environment(\.jira, state).frame(width: 610, height: 900))
            let button = folder ? "Move to Comment" : "Draft reply, Move to Comment, @Sam Held"
            await waitFor("no Move to Comment, folder: \(folder)") {
                other.element(button)?.accessibilityPerformPress?() == true
            }
            let all = Drafts.joined(next, "@Sam Held")
            await waitFor("folder: \(folder), \(next): not in the box") { box.string == all }
            func saved() -> IssueDraft.Message {
                let draft = Drafts.shared[target]
                return .init(text: draft.comment, mentions: draft.commentMentions)
            }
            box.setSelectedRange(NSRange(location: box.string.utf16.count, length: 0))
            try type("!", into: box)
            XCTAssertEqual(saved(), .init(text: all + "!", mentions: ["Sam": "42"]))
            let undo = try XCTUnwrap(box.undoManager)
            undo.undo()
            await waitFor("folder: \(folder), \(next): Undo took more than the key") { saved().text == all }
            XCTAssertFalse(undo.canUndo)
            // The page it was pressed on shows the comment as a preview, as before.
            if !folder { XCTAssertNotNil(other.element("Draft comment, Resume, \(all)")) }
            other.close()
            w.close()
            try await Task.sleep(for: .milliseconds(200))
            Drafts.shared.update(target) { $0 = IssueDraft() }
        }
    }

    /// Beside the list the account's ticket went, and only VoiceOver says the name; a window of its own shows it (CON-589).
    func testOnlyAWindowOfItsOwnShowsTheAccountsTicket() async throws {
        let other = Account(site: URL(string: "https://other.atlassian.net")!, email: "e", token: "t")
        session = Session(accounts: [state.account, other])
        session.attach(state)
        let issue = try state.client.decoder.decode(Issue.self, from: Data(issueJSON().utf8))
        for embedded in [true, false] {
            let store = IssueDetailStore(
                seed: PageSeed(
                    target: target, issue: issue, children: [], related: [:], editMeta: nil, transitions: [],
                    sprints: []))
            let page = SpokenWindow(
                IssueDetailView(
                    target: target, writes: state.writes, open: { _ in }, embedded: embedded, store: store
                )
                .environment(session).environment(\.jira, state).frame(width: 610, height: 770))
            defer { page.close() }
            let copy = String(localized: "Copy \("QA-1")")
            await waitFor("no key, embedded: \(embedded)") { page.element(copy) != nil }
            XCTAssertEqual(page.element(copy).flatMap(page.value) ?? "", embedded ? state.title : "")
            XCTAssertEqual(page.texts.contains(state.title), !embedded, "\(page.texts)")
        }
    }

    /// The main window's columns, with the issue in the preview.
    private struct Columns: View {
        let target: IssueTarget
        let state: AccountState
        let page: IssueDetailStore
        let list = IssueListStore()
        @State private var filters = ListFilters()
        @State private var selection: Set<IssueTarget> = []
        @FocusState private var sidebar: Bool

        var body: some View {
            NavigationSplitView {
                SidebarView(filters: $filters, focused: $sidebar)
            } content: {
                IssueListView(
                    filters: $filters, selection: $selection, titleWidth: .constant(0), store: list,
                    sidebarFocused: $sidebar)
            } detail: {
                IssueDetailView(target: target, writes: state.writes, open: { _ in }, embedded: true, store: page)
                    .environment(list).environment(\.jira, state)
            }
        }
    }

    /// Beside the list too, Return and the keypad's Enter fold a card whose chevron has the keyboard (CON-550).
    func testTheChevronTakesTheKeyboardInTheMainWindowsPreview() async throws {
        let issue: Issue = try decode(issueJSON(more: #","comment":{"comments":[],"total":0}"#))
        let store = IssueDetailStore(
            seed: PageSeed(
                target: target, issue: issue, children: [], related: [:], editMeta: nil, transitions: [], sprints: []))
        store.paused = true
        defer { UserDefaults.conductor.removeObject(forKey: Folds.key(state.id)) }
        let off = try keyboardNavigation()
        defer { off() }
        let main = SpokenWindow(
            Columns(target: target, state: state, page: store).environment(session).frame(width: 1400, height: 800))
        defer { main.close() }
        main.window.makeKeyAndOrderFront(nil)
        KeyWindow.stand(in: main.window)
        defer { KeyWindow.stand(in: nil) }
        let (open, closed) = (String(localized: "Collapse"), String(localized: "Expand"))
        await waitFor("the chevron does not take the keyboard") {
            guard let page = views(main.window.contentView, PageKeyView.self).first?.enclosingScrollView else {
                return false
            }
            return views(page, NSView.self).contains {
                "\(Swift.type(of: $0))" == "KeyViewProxy" && main.window.makeFirstResponder($0) && main.focused == open
            }
        }
        for (name, character, code, state) in [
            ("Space", " ", 49, closed), ("Return", "\r", 36, open), ("Enter", "\u{3}", 76, closed),
        ] as [(String, String, UInt16, String)] {
            try await Task.sleep(for: .milliseconds(200))  // the button hears of its focus in the next updates
            keyStroke(character, code, in: main.window)
            await waitFor("no chevron to \(state) with the keyboard after \(name)") { main.focused == state }
        }
    }

    /// The issue in the preview column of another window, once its comment box is there.
    private func openPreview() async throws -> NSWindow {
        let seed = try XCTUnwrap(IssueDetailStore.recentSeed(target, writes: state.writes))
        let w = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 610, height: 770), styleMask: [.titled], backing: .buffered,
            defer: false)
        w.isReleasedWhenClosed = false
        w.contentView = NSHostingView(
            rootView: IssueDetailView(
                target: target, writes: state.writes, open: { _ in }, embedded: true,
                store: IssueDetailStore(seed: seed)
            )
            .environment(session).environment(\.jira, state).frame(width: 610, height: 770))
        w.orderBack(nil)
        await waitFor("no page in the other window") {
            !views(w.contentView, CommentThreadView.self).isEmpty && editors(w).count == 1
        }
        return w
    }

    /// The comment box of the issue's window and of a preview beside it, both in use.
    private func twoBoxes() async throws -> (windows: [NSWindow], boxes: [NSTextView]) {
        let windows = [try await open(), try await openPreview()]
        for w in windows { try await focus(editors(w).first, in: w) }
        return (windows, try windows.map { try XCTUnwrap(editors($0).first) })
    }

    private func close(_ windows: [NSWindow]) async throws {
        for w in windows { w.close() }
        try await Task.sleep(for: .milliseconds(200))
        Drafts.shared.update(target) { $0 = IssueDraft() }
    }

    /// CON-521: each box had a copy of the draft, and the last one typed in wrote over the other's.
    func testACommentIsOneTextInTheBoxesOfTwoWindows() async throws {
        let (windows, boxes) = try await twoBoxes()
        defer { KeyWindow.stand(in: nil) }
        let (a, b) = (boxes[0], boxes[1])
        try type("Hello world", into: a)
        XCTAssertEqual(b.string, "Hello world")
        b.setSelectedRange(NSRange(location: 5, length: 0))
        a.setSelectedRange(NSRange(location: 0, length: 0))
        try type("Oh 🙂 ", into: a)
        XCTAssertEqual(b.string, "Oh 🙂 Hello world")
        XCTAssertEqual(b.selectedRange(), NSRange(location: 11, length: 0), "after an edit before it")
        a.setSelectedRange(NSRange(location: a.string.utf16.count, length: 0))
        try type("!", into: a)
        XCTAssertEqual(b.selectedRange(), NSRange(location: 11, length: 0), "after an edit behind it")
        try type(",", into: b)
        XCTAssertEqual(a.string, "Oh 🙂 Hello, world!")
        XCTAssertEqual(a.selectedRange(), NSRange(location: 19, length: 0))
        XCTAssertEqual(Drafts.shared[target].comment, "Oh 🙂 Hello, world!")
        // One history, newest first, from either box, whose caret goes to what it took back.
        let undo = try XCTUnwrap(b.undoManager)
        XCTAssertTrue(a.undoManager === undo)
        for (w, text, caret) in [
            (0, "Oh 🙂 Hello world!", 11), (1, "Oh 🙂 Hello world", 17), (1, "Hello world", 0), (0, "", 0),
        ] {
            KeyWindow.stand(in: windows[w])
            XCTAssertTrue(windows[w].tryToPerform(Selector(("undo:")), with: nil))
            XCTAssertEqual(boxes.map(\.string), [text, text])
            XCTAssertEqual(boxes[w].selectedRange(), NSRange(location: caret, length: 0), text)
            XCTAssertEqual(Drafts.shared[target].comment, text)
        }
        XCTAssertFalse(undo.canUndo)
        while undo.canRedo { undo.redo() }
        XCTAssertEqual(boxes.map(\.string), ["Oh 🙂 Hello, world!", "Oh 🙂 Hello, world!"])
        XCTAssertEqual(Drafts.shared[target].comment, "Oh 🙂 Hello, world!")
        // The pages render for reasons of their own, and the boxes grow with the text.
        let heights = boxes.map { $0.enclosingScrollView?.frame.height ?? 0 }
        a.setSelectedRange(NSRange(location: a.string.utf16.count, length: 0))
        try type(String(repeating: "\nline", count: 5), into: a)
        await waitFor("a box keeps its height") {
            zip(boxes, heights).allSatisfy { ($0.enclosingScrollView?.frame.height ?? 0) > $1 + 40 }
        }
        Composer.handOverTyping()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(a.string, b.string)
        XCTAssertTrue(a.string.hasSuffix("line\nline"))
        try await close(windows)
    }

    /// Typing, a person named and the send can each be in another window.
    func testACommentSentFromOneWindowHasTheOthersMentionsAndEmptiesBoth() async throws {
        let (windows, boxes) = try await twoBoxes()
        Drafts.shared.live(target).mentions["Sam Held"] = "42"  // as the list of people does
        try type("@Sam Held hi", into: boxes[0])
        XCTAssertEqual(Drafts.shared[target].commentMentions, ["Sam Held": "42"])
        try await focus(boxes[1], in: windows[1])
        await send(in: windows[1])
        XCTAssertEqual(boxes.map(\.string), ["", ""])
        XCTAssertFalse(try XCTUnwrap(boxes[0].undoManager).canUndo)
        await waitFor { PartsStub.writes.withLock { !$0.isEmpty } && !Drafts.shared.sending.contains(target) }
        let sent = PartsStub.writes.withLock { $0 }
        XCTAssertEqual(sent.map(\.line), ["POST issue/QA-1/comment"])
        XCTAssertTrue(sent[0].body.contains(#""id":"42""#), sent[0].body)
        XCTAssertEqual(boxes.map(\.string), ["", ""])
        try type("Next", into: boxes[0])
        XCTAssertEqual(boxes[1].string, "Next")
        try await close(windows)
    }

    /// Whatever else changes the draft is in both boxes, and stays through the next key in either.
    func testWhatChangesADraftReachesTheBoxesOfTwoWindows() async throws {
        let (windows, boxes) = try await twoBoxes()
        func both(_ text: String, _ what: String) throws {
            XCTAssertEqual(boxes.map(\.string), [text, text], what)
            XCTAssertFalse(try XCTUnwrap(boxes[0].undoManager).canUndo, what)
            XCTAssertEqual(Drafts.shared[target].comment, text, what)
        }
        try type("Typed", into: boxes[0])
        boxes[1].setSelectedRange(NSRange(location: 2, length: 0))
        Drafts.shared.update(target) { $0.setReply("99", .init(text: "Moved", mentions: ["Sam": "42"])) }
        Drafts.shared.moveToComment(target, root: "99")
        try both("Typed\n\nMoved", "Move to Comment")
        XCTAssertEqual(boxes[1].selectedRange(), NSRange(location: 2, length: 0))
        let item = OutboxItem(
            accountID: state.id, content: .message(key: "QA-1", root: nil, message: .init(text: "Back", mentions: [:])),
            delivery: .notSent("Offline"))
        Outbox.shared.add(item)
        XCTAssertNotNil(Outbox.shared.edit(item))
        try both("Back\n\nTyped\n\nMoved", "Edit in Outbox")
        XCTAssertEqual(boxes[1].selectedRange(), NSRange(location: 8, length: 0))
        try type("!", into: boxes[1])
        XCTAssertEqual(Drafts.shared[target].comment, "Back\n\nTy!ped\n\nMoved")
        XCTAssertEqual(Drafts.shared[target].commentMentions, ["Sam": "42"])
        Drafts.shared.discardMessage(target, root: nil)
        try both("", "Delete Draft")
        // Refused: above what was typed since.
        try type("Sent", into: boxes[0])
        Drafts.shared.send(target, text: "Sent", mentions: [:])
        try both("", "a send")
        try type("Since", into: boxes[1])
        Drafts.shared.sent(target, ok: false)
        try both("Sent\n\nSince", "a failed send")
        try await close(windows)
    }

    /// As the comment: one reply under one thread, and another under the next.
    func testAReplyIsOneTextInTheBoxesOfTwoWindows() async throws {
        let windows = [try await open(twoThreads: true), try await openPreview()]
        func reply(_ root: String, in w: NSWindow, _ text: String) async throws -> NSTextView {
            try XCTUnwrap(views(w.contentView, CommentThreadView.self).first).onReply(root)
            return try await focusedInlineEditor(w, text)
        }
        let a = try await reply("9", in: windows[0], "")
        try type("One", into: a)
        // Opened with the text in it, and followed from there.
        let b = try await reply("9", in: windows[1], "One")
        try type(" two", into: b)
        XCTAssertEqual(a.string, "One two")
        try XCTUnwrap(a.undoManager).undo()
        XCTAssertEqual([a.string, b.string], ["One", "One"])
        XCTAssertEqual(Drafts.shared[target].replies?["9"]?.text, "One")
        // The box of one window goes to another thread: neither reply takes the other's text.
        let c = try await reply("10", in: windows[1], "")
        try type("Other", into: c)
        XCTAssertEqual(a.string, "One")
        try type("!", into: a)
        XCTAssertEqual(c.string, "Other")
        XCTAssertEqual(Drafts.shared[target].replies?.mapValues(\.text), ["9": "One!", "10": "Other"])
        // The one left there shows as a preview, which follows the typing in the other window.
        let thread = try XCTUnwrap(views(windows[1].contentView, CommentThreadView.self).first)
        await waitFor("the preview is behind") { thread.previews.values.map(\.rootView.text) == ["One!"] }
        Drafts.shared.discardMessage(target, root: "9")
        XCTAssertEqual(a.string, "")
        try await close(windows)
    }

    /// A window closed in the middle leaves its steps to Undo in the other, and the text is there after a relaunch.
    func testADraftOutlivesOneOfItsWindowsAndARelaunch() async throws {
        let (windows, boxes) = try await twoBoxes()
        Drafts.shared.live(target).mentions["Sam"] = "42"
        try type("One", into: boxes[1])
        boxes[0].setSelectedRange(NSRange(location: 3, length: 0))
        try type(" @Sam", into: boxes[0])
        windows[1].contentView = nil
        windows[1].close()
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(boxes[0].string, "One @Sam")
        let undo = try XCTUnwrap(boxes[0].undoManager)
        undo.undo()
        XCTAssertEqual(boxes[0].string, "One")
        undo.undo()
        XCTAssertEqual(Drafts.shared[target].comment, "")
        undo.redo()
        undo.redo()
        await Drafts.shared.waitForSave()
        let saved = Drafts()[target]
        XCTAssertEqual(saved.comment, "One @Sam")
        XCTAssertEqual(saved.commentMentions, ["Sam": "42"])
        try await close([windows[0]])
    }

    /// insertText bypasses the key event, so give each simulated edit its own undo group.
    private func type(_ text: String, into editor: NSTextView) throws {
        let undo = try XCTUnwrap(editor.undoManager)
        let automatic = undo.groupsByEvent
        undo.groupsByEvent = false
        undo.beginUndoGrouping()
        editor.insertText(text, replacementRange: editor.selectedRange())
        undo.endUndoGrouping()
        undo.groupsByEvent = automatic
        XCTAssertTrue(undo.canUndo)
    }

    private func postComment(in w: NSWindow) async throws {
        let comment = try XCTUnwrap(editors(w).last)
        try await focus(comment, in: w)
        try type("Sent", into: comment)
        await send(in: w)
        await waitFor { PartsStub.writes.withLock { !$0.isEmpty } && editors(w).last?.string == "" }
        XCTAssertEqual(PartsStub.writes.withLock { $0.map(\.line) }, ["POST issue/QA-1/comment"])
    }

    func testPostedCommentLeavesUndoForTheNextDraft() async throws {
        let w = try await open()
        try await postComment(in: w)
        let editor = try XCTUnwrap(editors(w).last)
        w.makeFirstResponder(editor)
        let undo = try XCTUnwrap(editor.undoManager)
        await waitFor("The empty box still has the sent text's undo history") { !undo.canUndo }
        XCTAssertFalse(undo.canRedo)
        try type("Next", into: editor)
        await waitFor { Drafts.shared[target].comment == "Next" }
        undo.undo()
        await waitFor { Drafts.shared[target].comment == "" }
        XCTAssertFalse(undo.canUndo)
        XCTAssertEqual(editor.string, "")
        XCTAssertTrue(undo.canRedo)
        undo.redo()
        await waitFor { Drafts.shared[target].comment == "Next" }
        XCTAssertEqual(editor.string, "Next")
        // The steps are the draft's, for its other boxes: the window, which opens on another issue next, has none.
        XCTAssertFalse(try XCTUnwrap(w.undoManager).canUndo)
        w.close()
        XCTAssertEqual(Drafts.shared[target].comment, "Next")
    }

    func testPostingKeepsAnUnfinishedDescriptionsUndo() async throws {
        Drafts.shared.update(target) { $0.description = "" }
        let w = try await open(editors: 2)
        let description = try XCTUnwrap(editors(w).first)
        try await focus(description, in: w)
        try type("Unsent", into: description)
        await waitFor { Drafts.shared[target].description == "Unsent" }
        try await postComment(in: w)
        w.makeFirstResponder(description)
        XCTAssertEqual(description.string, "Unsent")
        let undo = try XCTUnwrap(description.undoManager)
        XCTAssertTrue(undo.canUndo)
        undo.undo()
        await waitFor { Drafts.shared[target].description == "" }
        XCTAssertEqual(description.string, "")
        XCTAssertEqual(editors(w).last?.string, "")
    }

    /// CON-524: a press on the grey rim around a box's text gives it the keyboard, on the page and in the thread.
    func testAPressOnABoxesRimGivesItTheKeyboard() async throws {
        Drafts.shared.update(target) { $0.description = "Draft" }
        let w = try await open(editors: 2)
        try XCTUnwrap(views(w.contentView, CommentThreadView.self).first).onReply("9")
        _ = try await focusedInlineEditor(w, "")
        let (boxes, page) = (editors(w), try XCTUnwrap(w.contentView?.superview))
        XCTAssertEqual(boxes.count, 3)
        for box in boxes {
            let text = try XCTUnwrap(box.enclosingScrollView)
            _ = text.scrollToVisible(text.bounds.insetBy(dx: 0, dy: -20))
            let r = text.convert(text.bounds, to: nil)
            for d in [1.0, 5] {
                let rim = [
                    NSPoint(x: r.midX, y: r.maxY + d), NSPoint(x: r.midX, y: r.minY - d),
                    NSPoint(x: r.minX - d, y: r.midY), NSPoint(x: r.maxX + d, y: r.midY),
                ]
                for p in rim {
                    w.makeFirstResponder(nil)
                    NSApp.postEvent(try mouse(.leftMouseUp, at: p, in: w), atStart: false)
                    // Not through the window: it is not key in a test, and drops the press.
                    page.hitTest(p)?.mouseDown(with: try mouse(.leftMouseDown, at: p, in: w))
                    XCTAssertTrue(w.firstResponder === box, "\(p) beside \(r)")
                }
            }
        }
    }

    func testCommandReturnPostsTheReply() async throws {
        let w = try await open()
        try XCTUnwrap(views(w.contentView, CommentThreadView.self).first).onReply("9")
        let sent = try await commandReturn("A new reply", in: focusedInlineEditor(w, ""), of: w)
        XCTAssertEqual(sent, ["POST issue/QA-1/comment"])
        await waitFor { !Drafts.shared.sendingReplies.contains(target) }
        XCTAssertFalse(Outbox.shared.items.contains { $0.draftID.target == target })
        XCTAssertTrue(PartsStub.writes.withLock { $0.contains { $0.body.contains(#""parentId":"9""#) } })
    }

    func testRefusedReplyAfterCloseKeepsItsParentOnDisk() async throws {
        let w = try await open()
        try XCTUnwrap(views(w.contentView, CommentThreadView.self).first).onReply("9")
        let editor = try await focusedInlineEditor(w, "")
        editor.insertText("Reply", replacementRange: editor.selectedRange())
        try await refuseAfterClose(w, text: "Reply") {
            await send(in: w)
        } saved: {
            guard let item = Outbox().message(target, root: "9", body: .document(markdown: "Reply")),
                case .message(_, _, let message) = item.content
            else { return nil }
            return message.text
        }
        XCTAssertFalse(Drafts.shared.contains(.message(target, root: "9")))
    }

    func testRefusedTitleAfterCloseGoesToDisk() async throws {
        let w = try await open()
        let controller = try XCTUnwrap(w.delegate as? IssueWindowController)
        await waitFor { controller.page.actions != nil }
        try XCTUnwrap(controller.page.actions).perform(.editSummary)
        await waitFor("the title has no editor") {
            guard let editor = w.firstResponder as? NSTextView else { return false }
            return editor.isFieldEditor && editor.string == "s"
        }
        let editor = try XCTUnwrap(w.firstResponder as? NSTextView)
        editor.selectAll(nil)
        editor.insertText("New title", replacementRange: editor.selectedRange())
        try await refuseAfterClose(w, text: "New title") {
            editor.insertNewline(nil)
        } saved: {
            guard let data = UserDefaults.conductor.data(forKey: "issueDrafts"),
                let drafts = try? JSONDecoder().decode([IssueTarget: IssueDraft].self, from: data)
            else { return nil }
            return drafts[target]?.summary
        }
    }

    private func refuseAfterClose(
        _ w: NSWindow, text: String, send: () async throws -> Void,
        saved: () -> String?
    ) async throws {
        PartsStub.refuses.withLock { $0 = true }
        let (gate, release) = AsyncStream<Void>.makeStream()
        defer { release.finish() }
        _ = state.writes.enqueue([target.key]) { for await _ in gate {} }
        try await send()
        await waitFor { state.writes.hasEdits(target.key) }
        w.close()
        XCTAssertTrue(PartsStub.writes.withLock { $0.isEmpty })
        let front = showReportWindow()
        defer { front.close() }
        release.finish()
        await waitFor { front.attachedSheet != nil }
        front.endSheet(try XCTUnwrap(front.attachedSheet))
        XCTAssertFalse(w.isVisible)
        XCTAssertTrue(PartsStub.writes.withLock { $0.contains { $0.body.contains(text) } })
        await waitFor { saved() == text }
    }

    func testRefusedReplyStaysWithItsParentWhileWritingAnother() async throws {
        PartsStub.refuses.withLock { $0 = true }
        let w = try await open(twoThreads: true)
        let thread = try XCTUnwrap(views(w.contentView, CommentThreadView.self).first)
        thread.onReply("9")
        let first = try await focusedInlineEditor(w, "")
        first.insertText("First", replacementRange: first.selectedRange())
        let (gate, release) = AsyncStream<Void>.makeStream()
        defer { release.finish() }
        _ = state.writes.enqueue([target.key]) { for await _ in gate {} }
        await send(in: w)
        await waitFor { inlineEditor(w) == nil }
        thread.onReply("10")
        let second = try await focusedInlineEditor(w, "")
        second.insertText("Second", replacementRange: second.selectedRange())
        release.finish()
        await waitFor { w.attachedSheet != nil }
        let sheet = try XCTUnwrap(w.attachedSheet)
        w.endSheet(sheet)
        try await Task.sleep(for: .milliseconds(200))  // time for the refused reply to come back over it
        XCTAssertEqual(inlineEditor(w)?.string, "Second")
        XCTAssertNil(Drafts.shared[target].replies?["9"])
        let item = try XCTUnwrap(Outbox.shared.message(target, root: "9", body: .document(markdown: "First")))
        XCTAssertEqual(Outbox.shared.edit(item), .message(target, root: "9"))
        XCTAssertEqual(Drafts.shared[target].replies?["9"]?.text, "First")
        thread.onReply("9")
        await waitFor { inlineEditor(w)?.string == "First" }
        XCTAssertEqual(Drafts.shared[target].replies?["10"]?.text, "Second")
    }

    func testCommandReturnSavesTheComment() async throws {
        let w = try await open()
        let thread = try XCTUnwrap(views(w.contentView, CommentThreadView.self).first)
        thread.onEdit(try XCTUnwrap(thread.comments.first))
        let sent = try await commandReturn("Edited", in: focusedInlineEditor(w, "Hello"), of: w)
        XCTAssertEqual(sent, ["PUT issue/QA-1/comment/9"])
    }

    /// Someone changed the same words in Jira meanwhile: the edit is back in its editor over their version, and only a
    /// second save, once the reader knows, replaces that (CON-527).
    func testAnEditOfWhatChangedInJiraIsHeldBackOnce() async throws {
        PartsStub.comment.withLock { $0 = "Hello there" }
        let w = try await open()
        let thread = try XCTUnwrap(views(w.contentView, CommentThreadView.self).first)
        thread.onEdit(try XCTUnwrap(thread.comments.first))
        let editor = try await focusedInlineEditor(w, "Hello")
        editor.insertText(" edited", replacementRange: editor.selectedRange())
        await send(in: w)
        await waitFor("nothing said of it") { w.attachedSheet != nil }
        XCTAssertTrue(said(in: w).contains(String(localized: "Changed in Jira")), "\(said(in: w))")
        XCTAssertEqual(PartsStub.writes.withLock { $0.map(\.line) }, [])
        w.attachedSheet.map { w.endSheet($0) }
        await waitFor("the edit is gone") { inlineEditor(w)?.string == "Hello edited" }
        XCTAssertEqual(thread.comments.first?.body.plainText, "Hello there")
        try await focus(inlineEditor(w), in: w)
        await send(in: w)
        await waitFor("held back again") { PartsStub.writes.withLock { !$0.isEmpty } }
        XCTAssertEqual(PartsStub.writes.withLock { $0.map(\.line) }, ["PUT issue/QA-1/comment/9"])
        XCTAssertTrue(PartsStub.writes.withLock { $0[0].body.contains("Hello edited") })
    }

    /// So is a description's, under the same title (CON-532).
    func testADescriptionThatChangedInJiraIsHeldBackOnce() async throws {
        Drafts.shared.update(target) {  // its editor left open
            ($0.description, $0.descriptionBase) = ("Ours", .document(markdown: "Ours"))
        }
        let w = try await open(editors: 2)
        let editor = try XCTUnwrap(editors(w).first)
        try await focus(editor, in: w)
        editor.insertText(" edited", replacementRange: NSRange(location: 4, length: 0))
        PartsStub.issue.withLock {
            $0 = issueJSON(
                more:
                    #","description":{"type":"doc","version":1,"content":[{"type":"paragraph","content":[{"type":"text","text":"Theirs"}]}]}"#
            )
        }
        await send(in: w)
        await waitFor("nothing said of it") { w.attachedSheet != nil }
        XCTAssertTrue(said(in: w).contains(String(localized: "Changed in Jira")), "\(said(in: w))")
        XCTAssertEqual(PartsStub.writes.withLock { $0.map(\.line) }, [])
        w.attachedSheet.map { w.endSheet($0) }
        await waitFor("the edit is gone") { editors(w).first?.string == "Ours edited" }
    }

    func testCommandReturnSavesTheDescription() async throws {
        Drafts.shared.update(target) { $0.description = "" }  // its editor left open
        let w = try await open(editors: 2)
        let sent = try await commandReturn("A new description", in: editors(w).first, of: w)
        XCTAssertEqual(sent, ["PUT issue/QA-1"])
    }

    /// An editor a draft brought back takes Escape as its Cancel only once the reader is in it (CON-353): the card is
    /// drawn again for that.
    func testEscapeCancelsAnEditorBroughtBackOnceItHasTheKeyboard() async throws {
        Drafts.shared.update(target) { $0.description = "left open" }
        let w = try await open(editors: 2)
        try await Task.sleep(for: .milliseconds(300))  // time for the editor to take the keyboard by itself
        _ = escape(in: w)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(Drafts.shared[target].description, "left open", "not touched yet")
        XCTAssertEqual(editors(w).count, 2)
        try await focus(editors(w).first, in: w)
        XCTAssertTrue(escape(in: w), "nothing on the page takes Escape")
        await waitFor { Drafts.shared[target].description == nil && editors(w).count == 1 }
    }

    func testEscapeInReplyLeavesTheDescriptionAlone() async throws {
        Drafts.shared.update(target) { $0.description = "Unsaved" }
        let w = try await open(editors: 2)
        try await focus(editors(w).first, in: w)
        let thread = try XCTUnwrap(views(w.contentView, CommentThreadView.self).first)
        thread.onReply("9")
        _ = try await focusedInlineEditor(w, "")
        XCTAssertEqual(editors(w).count, 3)
        XCTAssertTrue(escape(in: w))
        try await Task.sleep(for: .milliseconds(200))  // time for the description to close too
        XCTAssertEqual(Drafts.shared[target].description, "Unsaved")
        XCTAssertEqual(editors(w).map(\.string), ["Unsaved", ""])
    }

    func testReplyPreviewsResumeTheRightParentAndEscapeKeepsTheDraft() async throws {
        Drafts.shared.update(target) {
            $0.setReply("9", .init(text: "@Ann One", mentions: ["Ann": "1"]))
            $0.setReply("10", .init(text: "Two", mentions: [:]))
        }
        let w = try await open(twoThreads: true)
        let thread = try XCTUnwrap(views(w.contentView, CommentThreadView.self).first)
        await waitFor { thread.previews.count == 2 && thread.previews.values.allSatisfy { $0.view.frame.height > 0 } }
        let previews = thread.previews.values.sorted { $0.view.frame.minY < $1.view.frame.minY }
        let first = try XCTUnwrap(previews.first)
        XCTAssertLessThan(first.view.frame.maxY, try XCTUnwrap(previews.last).view.frame.minY)
        try XCTUnwrap(previews.first { $0.rootView.text == "@Ann One" }).rootView.resume()
        let editor = try await focusedInlineEditor(w, "@Ann One")
        XCTAssertEqual(thread.previews.values.map(\.rootView.text), ["Two"])
        editor.insertText("!", replacementRange: NSRange(location: editor.string.utf16.count, length: 0))
        XCTAssertTrue(escape(in: w))
        await waitFor { inlineEditor(w) == nil && thread.previews.count == 2 }
        XCTAssertEqual(Drafts.shared[target].replies?["9"], .init(text: "@Ann One!", mentions: ["Ann": "1"]))
    }

    /// An unsent comment opens as a preview. None of the restored edits takes the keyboard until requested.
    func testTextTheLastQuitLeftIsInItsEditors() async throws {
        Drafts.shared.update(target) {
            ($0.summary, $0.description, $0.comment) = ("A title left", "A description left", "A comment left")
            ($0.editingComment, $0.edit) = ("9", "An edit left")
        }
        let w = try await open(editors: 2)
        try await Task.sleep(for: .milliseconds(300))  // time for one of them to take the keyboard by itself
        let texts = editors(w).map(\.string)
        for left in ["A description left", "An edit left"] {
            XCTAssertTrue(texts.contains(left), "\(left) is not on the page: \(texts)")
        }
        XCTAssertEqual(views(w.contentView, NSTextField.self).filter(\.isEditable).map(\.stringValue), ["A title left"])
        XCTAssertFalse(w.firstResponder is NSTextView)
        XCTAssertFalse(texts.contains("A comment left"))
        try XCTUnwrap((w.delegate as? IssueWindowController)?.page.actions).perform(.comment)
        await waitFor { (w.firstResponder as? NSTextView)?.string == "A comment left" }
    }

    /// New posts move to Outbox. In-place edits stay on the page.
    func testRejectedPostsGoOnlyToOutboxAndEditsStayInTheirEditors() async throws {
        PartsStub.refuses.withLock { $0 = true }
        for (what, typed, back) in [
            ("description", "A description", "A description"), ("comment", "A comment", "A comment"),
            ("reply", "A reply", "A reply"), ("edit", " edited", "Hello edited"),
        ] {
            Drafts.shared.update(target) {
                $0 = IssueDraft()
                if what == "description" { $0.description = "" }
            }
            let w = try await open(editors: what == "description" ? 2 : 1)
            let thread = try XCTUnwrap(views(w.contentView, CommentThreadView.self).first)
            if what == "reply" { thread.onReply("9") }
            if what == "edit" { thread.onEdit(try XCTUnwrap(thread.comments.first)) }
            let inline = what == "reply" || what == "edit"
            let editor = inline ? try await focusedInlineEditor(w, what == "edit" ? "Hello" : "") : editors(w).first
            _ = try await commandReturn(typed, in: editor, of: w)
            await waitFor("\(what): Jira's no is not said") { w.attachedSheet != nil }
            XCTAssertTrue(said(in: w).contains(String(localized: "Something went wrong")), "\(said(in: w))")
            try await Task.sleep(for: .milliseconds(200))  // time for the text to turn up where it should not
            if what == "comment" || what == "reply" {
                let root = what == "reply" ? "9" : nil
                let body = ADFNode.document(markdown: back)
                await waitFor { Outbox().message(target, root: root, body: body) != nil }
                let item = try XCTUnwrap(Outbox().message(target, root: root, body: body))
                guard case .rejected = item.delivery else { return XCTFail("Expected a correction") }
                XCTAssertFalse(Drafts.shared.contains(item.draftID))
                XCTAssertFalse(editors(w).contains { $0.string == back })
            } else {
                XCTAssertTrue(editors(w).contains { $0.string == back }, "\(what): \(editors(w).map(\.string))")
                XCTAssertFalse(Outbox.shared.items.contains { $0.entry(in: session).text == back })
            }
            w.attachedSheet.map { w.endSheet($0) }
            w.close()
            try await Task.sleep(for: .milliseconds(200))
        }
    }

    /// A list beside the page, as the main window has.
    private struct List: NSViewRepresentable {
        final class Rows: NSObject, NSOutlineViewDataSource {
            func outlineView(_ v: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int { item == nil ? 3 : 0 }
            func outlineView(_ v: NSOutlineView, child i: Int, ofItem item: Any?) -> Any { "\(i)" as NSString }
            func outlineView(_ v: NSOutlineView, isItemExpandable item: Any) -> Bool { false }
        }
        func makeCoordinator() -> Rows { Rows() }
        func makeNSView(context: Context) -> NSScrollView {
            let (scroll, list) = (NSScrollView(), IssueOutline())
            list.addTableColumn(NSTableColumn(identifier: .init("a")))
            list.dataSource = context.coordinator
            list.reloadData()  // without rows it refuses the keyboard
            scroll.documentView = list
            return scroll
        }
        func updateNSView(_ v: NSScrollView, context: Context) {}
    }

    /// The arrows did nothing after ⌘↩: the list had the keyboard for one turn, then the window itself (CON-508).
    func testPostingFromThePreviewGivesTheListTheKeyboard() async throws {
        let store = IssueDetailStore(
            seed: PageSeed(
                target: target, issue: try longIssue("QA-1"), children: [], related: [:], editMeta: nil,
                transitions: [], sprints: []))
        let w = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 900, height: 800), styleMask: [.titled], backing: .buffered,
            defer: false)
        w.isReleasedWhenClosed = false
        defer { w.close() }
        w.contentView = NSHostingView(
            rootView: HStack {
                List().frame(width: 200)
                IssueDetailView(target: target, writes: state.writes, open: { _ in }, embedded: true, store: store)
                    .frame(width: 610)
            }.environment(session).environment(\.jira, state).frame(width: 900, height: 800))
        w.makeKeyAndOrderFront(nil)
        KeyWindow.stand(in: w)
        defer { KeyWindow.stand(in: nil) }
        await waitFor("no page") { !editors(w).isEmpty }
        let sent = try await commandReturn("A new comment", in: editors(w).first, of: w)
        XCTAssertEqual(sent, ["POST issue/QA-1/comment"])
        try await Task.sleep(for: .milliseconds(200))  // time for SwiftUI to take it away
        XCTAssertTrue(w.firstResponder is IssueOutline, "\(w.firstResponder?.className ?? "-")")
    }

    private func longIssue(_ key: String) throws -> Issue {
        var issue = try state.client.decoder.decode(Issue.self, from: Data(issueJSON(key, id: key).utf8))
        issue.fields.description = .document(markdown: (1...90).map { "Line \($0)" }.joined(separator: "\n\n"))
        issue.fields.comment = CommentPage(comments: [], total: 0)
        return issue
    }

    /// An issue window on a page too long for its comment box to be in sight.
    private func openLong(_ key: String) async throws -> (NSWindow, IssueActions) {
        let t = IssueTarget(accountID: state.id, key: key)
        if IssueDetailStore.recentSeed(t, writes: state.writes) == nil {
            let store = IssueDetailStore(
                seed: PageSeed(
                    target: t, issue: try longIssue(key), children: [], related: [:], editMeta: nil, transitions: [],
                    sprints: []))
            let away = Task { await store.load(state, key: "QA-0") }  // leaving it keeps it among the recent pages
            await away.value
        }
        IssueWindows.open(t)
        let w = try XCTUnwrap(IssueWindows.window(for: t))
        await IssueWindows.opening?.value
        let page = try XCTUnwrap(w.delegate as? IssueWindowController).page
        await waitFor("no page") { !editors(w).isEmpty && page.actions?.target == t }
        try await Task.sleep(for: .milliseconds(300))  // time for the box to take the keyboard by itself
        return (w, try XCTUnwrap(page.actions))
    }

    /// The window kept the last issue's M: the next one's comment box took the keyboard, and W and I went into a draft
    /// (CON-508). The same issue opened again still takes an M of its own.
    func testAReusedWindowLeavesTheKeyboardOnThePageUntilAskedForAComment() async throws {
        for key in ["QA-31", "QA-32", "QA-32"] {
            let (w, actions) = try await openLong(key)
            XCTAssertFalse(w.firstResponder is NSTextView, "\(key) opened in its comment box")
            actions.perform(.comment)
            await waitFor("M did nothing on \(key)") { w.firstResponder is NSTextView }
            w.close()
            try await Task.sleep(for: .milliseconds(100))  // its bookkeeping
        }
    }

    /// The box took the keyboard only where the page's glide to it ended, half a second after M: what was typed
    /// meanwhile was lost, or ran as the page's single keys (CON-515).
    func testTheCommentBoxHasTheKeyboardBeforeThePageGetsThere() async throws {
        let (w, actions) = try await openLong("QA-33")
        let clip = try XCTUnwrap(views(w.contentView, PageKeyView.self).first?.enclosingScrollView).contentView
        let top = clip.bounds.minY
        actions.perform(.comment)
        await waitFor("no keyboard") { w.firstResponder is NSTextView }
        let then = clip.bounds.minY
        try await Task.sleep(for: .seconds(1))
        XCTAssertGreaterThan(clip.bounds.minY, top + 100, "the box was in sight already")
        XCTAssertLessThan(then, clip.bounds.minY - 1, "the keyboard came with the end of the glide")
    }

    // MARK: Every field

    private func page(_ store: IssueDetailStore, embedded: Bool = false, list: IssueListStore? = nil) -> NSWindow {
        let size = embedded ? CGSize(width: 610, height: 900) : CGSize(width: 980, height: 1500)
        let w = NSWindow(
            contentRect: CGRect(origin: .zero, size: size), styleMask: [.titled], backing: .buffered,
            defer: false)
        w.isReleasedWhenClosed = false
        w.contentView = NSHostingView(
            rootView: IssueDetailView(
                target: target, writes: state.writes, open: { _ in }, embedded: embedded, store: store
            )
            .environment(session).environment(list).environment(\.jira, state).frame(
                width: size.width, height: size.height))
        return w
    }

    func testDraftFolderTargetsOneEditorAtATimeOnTheSameIssue() async throws {
        var issue = try issueWithSubtasks()
        let comments = (1...24).map { number in
            Comment(
                id: "\(number)", author: nil, body: .document(markdown: "Parent \(number)"),
                created: Date(timeIntervalSince1970: Double(number)), updated: .now, parentId: nil)
        }
        issue.fields.comment = CommentPage(comments: comments, total: comments.count)
        let store = IssueDetailStore(
            seed: PageSeed(
                target: target, issue: issue, children: [], related: [:], editMeta: nil, transitions: [], sprints: []))
        Drafts.shared.update(target) {
            $0.comment = "Top level"
            $0.setReply("1", .init(text: "First thread", mentions: [:]))
            $0.setReply("23", .init(text: "Another thread", mentions: [:]))
        }
        let w = page(store, embedded: true)
        defer { w.close() }
        w.makeKeyAndOrderFront(nil)
        await waitFor { !views(w.contentView, CommentThreadView.self).isEmpty }
        for (root, text) in [("1" as String?, "First thread"), ("23", "Another thread"), (nil, "Top level")] {
            store.draftJump = .message(target, root: root)
            await waitFor("\(text) is not the one being written") {
                guard let editor = w.firstResponder as? NSTextView else { return false }
                return editor.string == text && !editor.visibleRect.isEmpty && store.draftJump == nil
                    && (inlineEditor(w) != nil) == (root != nil)
            }
        }
        XCTAssertEqual(Drafts.shared.marks[target]?.count, 3)
        XCTAssertTrue(PartsStub.writes.withLock { $0.isEmpty })
    }

    func testDraftRecoveryWaitsForFreshCommentsAndRespectsArchives() throws {
        var issue = try issueWithSubtasks()
        let store = IssueDetailStore(fromDrafts: true)
        store.issue = issue
        func problem() -> DraftProblem? { DraftProblem.check(store, root: "99", signedIn: true) }
        XCTAssertNil(problem())
        store.shown += 1
        XCTAssertEqual(problem(), .missingParent)
        issue.fields.comment = CommentPage(comments: [], total: 1)
        store.issue = issue
        XCTAssertEqual(problem(), .unavailable)
        issue.fields.softArchived = .init(isArchived: true)
        store.issue = issue
        XCTAssertEqual(problem(), .archived)
        XCTAssertEqual(DraftProblem.check(store, root: nil, signedIn: false), .unavailable)
        store.gone = true
        XCTAssertEqual(problem(), .unavailable)
        XCTAssertTrue(state.client.detailFields.contains("softArchived"))
    }

    func testDraftFolderKeepsTheTextOnOfflineAndMissingIssues() async throws {
        URLProtocol.registerClass(GoneStub.self)
        defer { URLProtocol.unregisterClass(GoneStub.self) }
        let missing = AccountState(
            account: Account(site: URL(string: "https://gone.atlassian.net")!, email: "e", token: "t"))
        for account in [state!, missing] {
            let item = IssueTarget(accountID: account.id, key: "QA-1")
            defer { Drafts.shared.update(item) { $0 = IssueDraft() } }
            Drafts.shared.update(item) { $0.comment = "Keep this" }
            let store = IssueDetailStore(fromDrafts: true)
            await store.load(account, key: item.key)
            XCTAssertEqual(store.gone, account === missing)
            XCTAssertEqual(DraftProblem.check(store, root: nil, signedIn: true), .unavailable)
            XCTAssertNil(store.error)
            XCTAssertEqual(Drafts.shared[item].comment, "Keep this")
        }
    }

    func testPencilOpensFoldedCommentsAndFocusesOnlyASingleDraft() async throws {
        let list = IssueListStore()
        var issue = try issueWithSubtasks()
        let comment = Comment(
            id: "9", author: nil, body: .document(markdown: "Hello"), created: .now, updated: .now, parentId: nil)
        issue.fields.comment = CommentPage(comments: [comment], total: 1)
        let store = IssueDetailStore(
            seed: PageSeed(
                target: target, issue: issue, children: [], related: [:], editMeta: nil, transitions: [], sprints: []))
        let fold = "\(target.key)|comments"
        let previous = Folds.load(state.id)
        defer { Folds.save(previous, for: state.id) }
        Folds.save([fold], for: state.id)
        Drafts.shared.update(target) {
            $0.comment = "Top level"
            $0.setReply("9", .init(text: "Under Hello", mentions: [:]))
        }
        let w = page(store, embedded: true, list: list)
        defer { w.close() }
        w.makeKeyAndOrderFront(nil)
        try await Task.sleep(for: .milliseconds(200))
        list.draftRequest = target
        try await Task.sleep(for: .milliseconds(700))  // time for one of the two to take the keyboard
        XCTAssertNil(list.draftRequest)
        XCTAssertFalse(Folds.load(state.id).contains(fold))
        XCTAssertNil(inlineEditor(w))
        XCTAssertFalse(w.firstResponder is NSTextView)
        Drafts.shared.update(target) { $0.comment = "" }
        list.draftRequest = target
        _ = try await focusedInlineEditor(w, "Under Hello")
    }

    func testAnEmptyPreviewKeepsTheThreadReadyForTheNextIssue() async throws {
        let issue: Issue = try decode(issueJSON(more: #","comment":{"comments":[],"total":0}"#))
        let store = IssueDetailStore(
            seed: PageSeed(
                target: target, issue: issue, children: [], related: [:], editMeta: nil, transitions: [], sprints: []))
        let w = page(store, embedded: true)
        defer { w.close() }
        func thread(filled: Bool) async throws -> CommentThreadView {
            await waitFor {
                w.contentView?.layoutSubtreeIfNeeded()
                return views(w.contentView, CommentThreadView.self).first.map { ($0.height > 0) == filled } == true
            }
            return try XCTUnwrap(views(w.contentView, CommentThreadView.self).first)
        }
        let first = try await thread(filled: false)
        store.issue?.thread = [
            Comment(
                id: "1", author: nil, body: .document(markdown: "Hello"), created: .now, updated: .now, parentId: nil)
        ]
        let filled = try await thread(filled: true)
        XCTAssertTrue(first === filled)
        store.issue?.thread = []
        let empty = try await thread(filled: false)
        XCTAssertTrue(first === empty)
        XCTAssertTrue(views(empty, CommentRowView.self).allSatisfy(\.isHidden))
    }

    /// An epic's thousand children held the page for over a second. Their rows are built as they come into the window, the
    /// page is as tall before as after, and VoiceOver, which finds only what is built, has them all at once (CON-503).
    func testALargeEpicsRowsAreBuiltAsTheyComeIntoTheWindow() async throws {
        let epic: Issue = try decode(issueJSON(more: #","comment":{"comments":[],"total":0}"#))
        let children: [Issue] = try (2...150).map { try decode(issueJSON("QA-\($0)", id: "\($0)", summary: "Child")) }
        for spoken in [false, true] {
            if spoken { VoiceOver.swap() }
            defer { if spoken { VoiceOver.swap() } }
            let store = IssueDetailStore(
                seed: PageSeed(
                    target: target, issue: epic, children: children, related: [:], editMeta: nil, transitions: [],
                    sprints: []))
            store.paused = true
            let page = SpokenWindow(
                IssueDetailView(target: target, writes: state.writes, open: { _ in }, embedded: true, store: store)
                    .environment(session).environment(\.jira, state).frame(width: 610, height: 900))
            defer { page.close() }
            let root = try XCTUnwrap(page.window.contentView)
            let scroll = try XCTUnwrap(views(root, NSScrollView.self).max { $0.frame.height < $1.frame.height })
            let document = try XCTUnwrap(scroll.documentView)
            func rows(_ element: AnyObject) -> Int {
                (element.accessibilityLabel?()?.contains(", Child, ") == true ? 1 : 0)
                    + (element.accessibilityChildren?() ?? []).reduce(0) { $0 + rows($1 as AnyObject) }
            }
            await waitFor("no rows") { rows(root) > 0 }
            guard !spoken else { return XCTAssertEqual(rows(root), children.count) }
            XCTAssertLessThan(rows(root), 100)
            let height = document.frame.height
            scroll.contentView.scroll(to: NSPoint(x: 0, y: height - scroll.contentView.bounds.height))
            scroll.reflectScrolledClipView(scroll.contentView)
            try await Task.sleep(for: .milliseconds(200))
            XCTAssertEqual(document.frame.height, height)
        }
    }

    /// The card above the comments folded, or the window grew, and the comments' card came into view empty until the
    /// next scroll: the thread set its rows on a scroll and on a change of its own size only (CON-528).
    func testCommentsThatComeIntoViewWithoutAScrollHaveTheirRows() async throws {
        var issue: Issue = try decode(issueJSON(more: #","comment":{"comments":[],"total":0}"#))
        issue.thread = (1...12).map {
            Comment(
                id: "\($0)", author: nil, body: .document(markdown: "Comment \($0)"), created: .now, updated: .now,
                parentId: nil)
        }
        let children: [Issue] = try (2...101).map { try decode(issueJSON("QA-\($0)", id: "\($0)", summary: "Child")) }
        defer { UserDefaults.conductor.removeObject(forKey: Folds.key(state.id)) }
        func button(_ name: String, in element: AnyObject) -> AnyObject? {
            if element.accessibilityLabel?() == name { return element }
            return (element.accessibilityChildren?() ?? []).lazy.compactMap { button(name, in: $0 as AnyObject) }.first
        }
        for (embedded, grows) in [(true, false), (false, false), (true, true), (false, true)] {
            Folds.save([], for: state.id)
            let store = IssueDetailStore(
                seed: PageSeed(
                    target: target, issue: issue, children: grows ? [] : children, related: [:], editMeta: nil,
                    transitions: [], sprints: []))
            store.paused = true
            let page = SpokenWindow(
                IssueDetailView(target: target, writes: state.writes, open: { _ in }, embedded: embedded, store: store)
                    .environment(session).environment(\.jira, state))
            defer { page.close() }
            let w = page.window
            w.setContentSize(NSSize(width: embedded ? 610 : 980, height: grows ? 250 : 800))
            w.orderFrontRegardless()
            await waitFor("no page") { views(w.contentView, CommentThreadView.self).first?.unmeasured == 0 }
            try await Task.sleep(for: .milliseconds(300))
            let thread = try XCTUnwrap(views(w.contentView, CommentThreadView.self).first)
            let clip = try XCTUnwrap(thread.enclosingScrollView?.contentView)
            func inView() -> CGRect { thread.convert(clip.bounds, from: clip).intersection(thread.bounds) }
            func rows() -> [CommentRowView] { views(thread, CommentRowView.self).filter { !$0.isHidden } }
            XCTAssertTrue(inView().isEmpty)
            let start = clip.bounds.minY
            if grows {
                w.setContentSize(NSSize(width: w.frame.width, height: 800))
            } else {
                let root = try XCTUnwrap(w.contentView)
                XCTAssertEqual(button("Collapse", in: root)?.accessibilityPerformPress?(), true)
            }
            await waitFor("not in view") { inView().height > 100 }
            try await Task.sleep(for: .milliseconds(500))
            XCTAssertGreaterThanOrEqual(rows().map(\.frame.maxY).max() ?? 0, inView().maxY - CommentThreadView.spacing)
            XCTAssertEqual(clip.bounds.minY, start)
        }
    }

    /// A file still coming down as the page moved on opened over the next issue (CON-487).
    func testAFileThatLandsAfterThePageMovedOnStaysAway() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [HeldFiles.self]
        state.client.mediaSession = URLSession(configuration: config)
        HeldFiles.held.withLock { $0 = [] }
        let file = Attachment(
            id: "7", filename: "a.txt", mimeType: "text/plain", size: 4,
            content: state.account.site.appending(path: "7"), thumbnail: nil, created: .now, author: nil)
        let folder = DiskCache.previewFolder(state.account)
        defer { try? FileManager.default.removeItem(at: folder) }
        var issue: Issue = try decode(issueJSON(more: #","comment":{"comments":[],"total":0}"#))
        issue.fields.attachment = [file]
        let store = IssueDetailStore(
            seed: PageSeed(
                target: target, issue: issue, children: [], related: [:], editMeta: nil, transitions: [], sprints: []))
        let w = page(store, embedded: true)
        defer { w.close() }
        await waitFor("no page") {
            w.contentView?.layoutSubtreeIfNeeded()
            return !views(w.contentView, CommentThreadView.self).isEmpty
        }
        try XCTUnwrap(views(w.contentView, CommentThreadView.self).first).onPreview(file)
        await waitFor("not asked for") { HeldFiles.held.withLock { !$0.isEmpty } }

        await store.load(state, key: "QA-2")
        XCTAssertEqual(store.displayed?.key, "QA-2")
        for land in HeldFiles.held.withLock({ $0 }) { land() }
        await waitFor("not here") { FileManager.default.fileExists(atPath: folder.appending(path: "7/a.txt").path) }
        try await Task.sleep(for: .milliseconds(200))  // time for it to open
        XCTAssertNil(store.previewURL)
        await closeQuickLook()
    }

    private func picture(_ w: NSWindow) throws -> Data {
        let v = try XCTUnwrap(w.contentView)
        v.layoutSubtreeIfNeeded()
        let rep = try XCTUnwrap(v.bitmapImageRepForCachingDisplay(in: v.bounds))
        v.cacheDisplay(in: v.bounds, to: rep)
        return try XCTUnwrap(rep.tiffRepresentation)
    }
    private func decode<T: Decodable>(_ json: String) throws -> T {
        try state.client.decoder.decode(T.self, from: Data(json.utf8))
    }

    /// What was just changed shows on `live` as on a page opened after the change; its picture, for the next one.
    private func assertDrawn(_ what: String, on live: NSWindow, of store: IssueDetailStore, since before: Data)
        async throws -> Data
    {
        let fresh = IssueDetailStore(
            seed: PageSeed(
                target: target, issue: try XCTUnwrap(store.issue), children: store.children, related: store.related,
                editMeta: nil, transitions: [], sprints: []))
        fresh.paused = true
        let new = page(fresh)
        try await Task.sleep(for: .milliseconds(60))
        let (now, wanted) = (try picture(live), try picture(new))
        XCTAssertNotEqual(now, before, "\(what) changed nothing on the page")
        XCTAssertEqual(now, wanted, "\(what) is not drawn as on a page opened on it")
        new.contentView = nil
        return now
    }

    private func record(_ n: Int) -> String {
        issueJSON(
            "QA-\(n)", id: "\(n)", summary: "Issue \(n)",
            more: #","created":"2026-10-0\#(n)T09:56:55.551+0300","assignee":{"accountId":"me","displayName":"Me"}"#)
    }
    private func issueWithSubtasks() throws -> Issue {
        try decode(
            issueJSON(
                "QA-1", summary: "Title",
                more: #","comment":{"comments":[],"total":0},"subtasks":[\#(record(2)),\#(record(3))]"#)
        )
    }

    func testReusedPageShowsEachLoginsOwnFoldsAndSubtaskOrder() async throws {
        let other = AccountState(account: Account(site: state.account.site, email: UUID().uuidString, token: "fixture"))
        other.colorName = state.colorName
        other.me = state.me
        session.attach(other)
        let defaults = UserDefaults.conductor
        defer {
            defaults.removeObject(forKey: Folds.key(other.id))
            defaults.removeObject(forKey: ChildSorts.key(other.id))
        }
        Folds.save(["QA-1|comments"], for: other.id)
        let order = ListFilters.Sort(field: .created, descending: true)
        defaults.set(try JSONEncoder().encode(["QA-1": order]), forKey: ChildSorts.key(other.id))
        let issue = try issueWithSubtasks()
        func preview(_ account: AccountState) -> some View {
            let item = IssueTarget(accountID: account.id, key: issue.key)
            let store = IssueDetailStore(
                seed: PageSeed(
                    target: item, issue: issue, children: [], related: [:], editMeta: nil, transitions: [], sprints: [])
            )
            store.paused = true
            return IssueDetailView(target: item, writes: account.writes, open: { _ in }, embedded: true, store: store)
                .environment(session).environment(\.jira, account).frame(width: 610, height: 1100)
        }
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 610, height: 1100), styleMask: [.titled], backing: .buffered,
            defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: preview(state))
        window.contentView = host
        try await Task.sleep(for: .milliseconds(150))
        let before = try picture(window)
        host.rootView = preview(other)
        try await Task.sleep(for: .milliseconds(350))
        let switched = try picture(window)
        XCTAssertNotEqual(switched, before)
        host.rootView = preview(state)
        try await Task.sleep(for: .milliseconds(350))
        XCTAssertEqual(try picture(window), before)
        window.contentView = NSHostingView(rootView: preview(other))
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(try picture(window), switched)
    }

    /// What comes beside the issue: the order its subtasks and children are given in a menu, which the page holds, and
    /// their records, which can arrive after it.
    func testAnOrderAndRecordsThatComeLaterAreDrawn() async throws {
        let sortKey = ChildSorts.key(target.accountID)
        let sorts = UserDefaults.conductor.data(forKey: sortKey)
        defer { UserDefaults.conductor.set(sorts, forKey: sortKey) }
        UserDefaults.conductor.removeObject(forKey: sortKey)
        let issue = try issueWithSubtasks()
        let store = IssueDetailStore(
            seed: PageSeed(
                target: target, issue: issue, children: [], related: [:], editMeta: nil, transitions: [], sprints: []))
        store.paused = true
        let live = page(store)
        try await Task.sleep(for: .milliseconds(200))
        var before = try picture(live)
        let newestFirst = ListFilters.Sort(field: .created, descending: true)
        UserDefaults.conductor.set(try JSONEncoder().encode(["QA-1": newestFirst]), forKey: sortKey)
        before = try await assertDrawn("the order", on: live, of: store, since: before)
        store.related = ["QA-2": try decode(record(2)), "QA-3": try decode(record(3))]
        before = try await assertDrawn("the subtasks' records", on: live, of: store, since: before)
        store.children = [try decode(record(4)), try decode(record(5))]
        before = try await assertDrawn("the children", on: live, of: store, since: before)
        UserDefaults.conductor.removeObject(forKey: sortKey)
        _ = try await assertDrawn("the standard order", on: live, of: store, since: before)
        live.contentView = nil
    }

    /// A page whose issue changes in one field looks as a page opened on the changed issue, for every field in turn.
    func testAChangeOfAnyFieldIsDrawn() async throws {
        let other = issueJSON("QA-2", id: "2", summary: "Other")
        let day = "2026-10-05T09:56:55.551+0300"
        let doc = { (t: String) in
            #"{"type":"doc","version":1,"content":[{"type":"paragraph","content":[{"type":"text","text":"\#(t)"}]}]}"#
        }
        let changes: [(String, String)] = [
            ("summary", #""Another title""#), ("description", doc("Some words")), ("labels", #"["one","two"]"#),
            ("status", #"{"id":"3","name":"Done","statusCategory":{"key":"done","name":"Done"}}"#),
            ("priority", #"{"id":"1","name":"Highest"}"#), ("assignee", #"{"accountId":"me","displayName":"Me"}"#),
            ("reporter", #"{"accountId":"b","displayName":"Someone"}"#), ("issuetype", #"{"id":"4","name":"Story"}"#),
            ("parent", other), ("duedate", #""2026-01-02""#), ("components", #"[{"id":"1","name":"Core"}]"#),
            ("fixVersions", #"[{"id":"1","name":"2.0"}]"#), ("watches", #"{"watchCount":3,"isWatching":true}"#),
            ("created", "\"\(day)\""), ("updated", "\"\(day)\""), ("subtasks", "[\(other)]"),
            (
                "issuelinks",
                #"[{"id":"9","type":{"id":"1","name":"Relates","inward":"relates to","outward":"relates to"},"outwardIssue":\#(other)}]"#
            ),
            (
                "worklog",
                #"{"worklogs":[{"id":"1","author":{"accountId":"me","displayName":"Me"},"started":"\#(day)","timeSpent":"1d","timeSpentSeconds":28800}],"total":1}"#
            ), ("timetracking", #"{"originalEstimate":"2d","remainingEstimate":"1d"}"#),
            (
                "attachment",
                #"[{"id":"7","filename":"a.txt","mimeType":"text/plain","size":12,"content":"https://parts.invalid/7","created":"\#(day)"}]"#
            ),
            (
                "comment",
                #"{"comments":[{"id":"9","author":{"accountId":"me","displayName":"Me"},"created":"\#(day)","updated":"\#(day)","body":\#(doc("Hello"))}],"total":1}"#
            ),
        ]
        var fields = [
            "summary": #""Title""#,
            "status": #"{"id":"1","name":"To Do","statusCategory":{"key":"new","name":"To Do"}}"#,
            "issuetype": #"{"id":"1","name":"Task"}"#, "comment": #"{"comments":[],"total":0}"#,
        ]
        func issue() throws -> Issue {
            try decode(
                #"{"id":"1","key":"QA-1","fields":{\#(fields.map { "\"\($0)\":\($1)" }.joined(separator: ","))}}"#)
        }
        let store = IssueDetailStore(
            seed: PageSeed(
                target: target, issue: try issue(), children: [], related: [:], editMeta: nil, transitions: [],
                sprints: []))
        store.paused = true
        let live = page(store)
        try await Task.sleep(for: .milliseconds(200))
        var before = try picture(live)
        for (name, value) in changes {
            fields[name] = value
            store.issue = try issue()
            before = try await assertDrawn(name, on: live, of: store, since: before)
        }
        live.contentView = nil
    }
}
