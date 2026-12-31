import SwiftUI
import Synchronization
import XCTest

@testable import Conductor

/// Takes every write to parts.atlassian.net and keeps it; offline for every read.
private final class PartsStub: URLProtocol, @unchecked Sendable {
    static let writes = Mutex<[(line: String, body: String)]>([])
    /// Jira says no to every write.
    static let refuses = Mutex(false)
    override class func canInit(with request: URLRequest) -> Bool { request.url?.host() == "parts.atlassian.net" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        guard let method = request.httpMethod, method != "GET", let path = request.url?.path(),
            path.contains("/issue/QA-")
        else {
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
            return
        }
        var body = Data()
        if let s = request.httpBodyStream {
            s.open()
            var chunk = [UInt8](repeating: 0, count: 4096)
            while case let n = s.read(&chunk, maxLength: chunk.count), n > 0 { body.append(chunk, count: n) }
            s.close()
        }
        let line = method + " " + path.replacing(/.*\/issue/, with: "issue")
        Self.writes.withLock { $0.append((line, String(decoding: body, as: UTF8.self))) }
        client?.urlProtocol(
            self,
            didReceive: HTTPURLResponse(
                url: request.url!, statusCode: Self.refuses.withLock { $0 } ? 400 : 204, httpVersion: nil,
                headerFields: nil)!,
            cacheStoragePolicy: .notAllowed)
        client?.urlProtocolDidFinishLoading(self)
    }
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
        session = Session()
        try XCTSkipUnless(session.accounts.isEmpty)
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
    }

    override func tearDown() async throws {
        guard state != nil else { return }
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
            let json = #"""
                {"id":"\#(t.key)","key":"\#(t.key)","fields":{"summary":"\#(t.key)","status":{"id":"1","name":"To Do","statusCategory":{"key":"new","name":"To Do"}},"issuetype":{"id":"1","name":"Task"},"comment":{"comments":[],"total":0}}}
                """#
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
        func select(_ t: IssueTarget) async throws {
            host.rootView = preview(t)
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(100))
        }

        try await select(target)
        XCTAssertEqual(second.displayed, target)
        XCTAssertEqual(second.page.summary, "Pending")
        XCTAssertTrue(second.holds(state, target.key))
        try await select(other)
        XCTAssertEqual(second.page.summary, other.key)
        XCTAssertNotNil(settle(false))
        try await select(target)
        XCTAssertEqual(second.page.summary, original.fields.summary)
        XCTAssertFalse(views(w.contentView, CommentThreadView.self).isEmpty)
        try await select(IssueTarget(accountID: UUID(), key: other.key))
        XCTAssertEqual(second.displayed, target)
        XCTAssertTrue(views(w.contentView, CommentThreadView.self).isEmpty)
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

    private func open(twoThreads: Bool = false) async throws -> NSWindow {
        let json = """
            {"id":"1","key":"QA-1","fields":{"summary":"S","status":{"id":"1","name":"To Do","statusCategory":{"key":"new","name":"To Do"}},
            "issuetype":{"id":"1","name":"Task"},"comment":{"comments":[{"id":"9","author":{"accountId":"me","displayName":"Me"},
            "created":"2026-10-05T09:56:55.551+0300","updated":"2026-10-05T09:56:55.551+0300",
            "body":{"type":"doc","version":1,"content":[{"type":"paragraph","content":[{"type":"text","text":"Hello"}]}]}}],"total":1}}}
            """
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
        try await Task.sleep(for: .milliseconds(300))
        return window
    }

    /// Whether something on the page takes the key as its shortcut.
    private func press(_ key: String, _ code: UInt16, _ flags: NSEvent.ModifierFlags, in w: NSWindow) throws -> Bool {
        w.performKeyEquivalent(
            with: try XCTUnwrap(
                NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: flags,
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: w.windowNumber, context: nil,
                    characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: code)))
    }

    /// Types `text` into `editor` and presses ⌘↩ in it: what reached Jira.
    private func commandReturn(_ text: String, in editor: NSTextView?, of w: NSWindow) async throws -> [String] {
        let editor = try XCTUnwrap(editor, "no editor")
        w.makeFirstResponder(editor)
        try await Task.sleep(for: .milliseconds(150))
        // As fast as it comes, and ⌘↩ straight after the last letter: the page has not heard of them all (CON-315).
        for letter in text {
            editor.insertText(String(letter), replacementRange: editor.selectedRange())
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(try press("\r", 36, .command, in: w), "nothing on the page takes ⌘↩")
        for _ in 0..<40 where PartsStub.writes.withLock({ $0.isEmpty }) { try await Task.sleep(for: .milliseconds(50)) }
        return PartsStub.writes.withLock { $0.filter { $0.body.contains(text) }.map(\.line) }
    }

    /// The button has the shortcut only while its editor has the keyboard; the box around it was not drawn again for
    /// that, and ⌘↩ posted nothing (CON-349).
    func testCommandReturnPostsTheComment() async throws {
        let w = try await open()
        XCTAssertEqual(editors(w).count, 1)
        let sent = try await commandReturn("A new comment", in: editors(w).first, of: w)
        XCTAssertEqual(sent, ["POST issue/QA-1/comment"])
        XCTAssertFalse(Outbox.shared.items.contains { $0.draftID.target == target })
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
        w.makeFirstResponder(comment)
        try await Task.sleep(for: .milliseconds(150))
        try type("Sent", into: comment)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(try press("\r", 36, .command, in: w))
        try await Task.sleep(for: .milliseconds(350))
        XCTAssertEqual(PartsStub.writes.withLock { $0.map(\.line) }, ["POST issue/QA-1/comment"])
        XCTAssertEqual(editors(w).last?.string, "")
    }

    func testPostedCommentLeavesUndoForTheNextDraft() async throws {
        let w = try await open()
        try await postComment(in: w)
        let editor = try XCTUnwrap(editors(w).last)
        w.makeFirstResponder(editor)
        try await Task.sleep(for: .milliseconds(100))
        let undo = try XCTUnwrap(editor.undoManager)
        XCTAssertFalse(undo.canUndo, "The empty box still has the sent text's undo history")
        XCTAssertFalse(undo.canRedo)
        try type("Next", into: editor)
        try await Task.sleep(for: .milliseconds(100))
        undo.undo()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertFalse(undo.canUndo)
        XCTAssertEqual(editor.string, "")
        XCTAssertEqual(Drafts.shared[target].comment, "")
        XCTAssertTrue(undo.canRedo)
        undo.redo()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(editor.string, "Next")
        XCTAssertEqual(Drafts.shared[target].comment, "Next")
        w.close()
        XCTAssertFalse(undo.canUndo)
        XCTAssertEqual(Drafts.shared[target].comment, "Next")
    }

    func testPostingKeepsAnUnfinishedDescriptionsUndo() async throws {
        Drafts.shared.update(target) { $0.description = "" }
        let w = try await open()
        XCTAssertEqual(editors(w).count, 2)
        let description = try XCTUnwrap(editors(w).first)
        w.makeFirstResponder(description)
        try await Task.sleep(for: .milliseconds(150))
        try type("Unsent", into: description)
        try await Task.sleep(for: .milliseconds(150))
        try await postComment(in: w)
        w.makeFirstResponder(description)
        XCTAssertEqual(description.string, "Unsent")
        let undo = try XCTUnwrap(description.undoManager)
        XCTAssertTrue(undo.canUndo)
        undo.undo()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(description.string, "")
        XCTAssertEqual(Drafts.shared[target].description, "")
        XCTAssertEqual(editors(w).last?.string, "")
    }

    func testCommandReturnPostsTheReply() async throws {
        let w = try await open()
        try XCTUnwrap(views(w.contentView, CommentThreadView.self).first).onReply("9")
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(editors(w).count, 2)
        let sent = try await commandReturn("A new reply", in: inlineEditor(w), of: w)
        XCTAssertEqual(sent, ["POST issue/QA-1/comment"])
        XCTAssertFalse(Outbox.shared.items.contains { $0.draftID.target == target })
        XCTAssertTrue(PartsStub.writes.withLock { $0.contains { $0.body.contains(#""parentId":"9""#) } })
    }

    func testRefusedReplyAfterCloseKeepsItsParentOnDisk() async throws {
        let w = try await open()
        try XCTUnwrap(views(w.contentView, CommentThreadView.self).first).onReply("9")
        try await Task.sleep(for: .milliseconds(350))
        let editor = try XCTUnwrap(inlineEditor(w))
        XCTAssertTrue(w.firstResponder === editor)
        editor.insertText("Reply", replacementRange: editor.selectedRange())
        // The Reply button becomes enabled in the next update, before the next key event.
        try await Task.sleep(for: .milliseconds(100))
        try await refuseAfterClose(w, text: "Reply") {
            XCTAssertTrue(try press("\r", 36, .command, in: w))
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
        try XCTUnwrap(controller.page.actions).perform(.editSummary)
        try await Task.sleep(for: .milliseconds(400))
        let editor = try XCTUnwrap(w.firstResponder as? NSTextView)
        XCTAssertTrue(editor.isFieldEditor)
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
        _ w: NSWindow, text: String, send: () throws -> Void,
        saved: () -> String?
    ) async throws {
        PartsStub.refuses.withLock { $0 = true }
        let (gate, release) = AsyncStream<Void>.makeStream()
        defer { release.finish() }
        _ = state.writes.enqueue([target.key]) { for await _ in gate {} }
        try send()
        for _ in 0..<20 where !state.writes.hasEdits(target.key) { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertTrue(state.writes.hasEdits(target.key))
        w.close()
        XCTAssertTrue(PartsStub.writes.withLock { $0.isEmpty })
        let front = showReportWindow()
        defer { front.close() }
        release.finish()
        for _ in 0..<40 where front.attachedSheet == nil {
            try await Task.sleep(for: .milliseconds(50))
        }
        front.endSheet(try XCTUnwrap(front.attachedSheet))
        XCTAssertFalse(w.isVisible)
        XCTAssertTrue(PartsStub.writes.withLock { $0.contains { $0.body.contains(text) } })
        for _ in 0..<40 where saved() != text { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertEqual(saved(), text)
    }

    func testRefusedReplyStaysWithItsParentWhileWritingAnother() async throws {
        PartsStub.refuses.withLock { $0 = true }
        let w = try await open(twoThreads: true)
        let thread = try XCTUnwrap(views(w.contentView, CommentThreadView.self).first)
        thread.onReply("9")
        try await Task.sleep(for: .milliseconds(350))
        let first = try XCTUnwrap(inlineEditor(w))
        first.insertText("First", replacementRange: first.selectedRange())
        try await Task.sleep(for: .milliseconds(100))
        let (gate, release) = AsyncStream<Void>.makeStream()
        defer { release.finish() }
        _ = state.writes.enqueue([target.key]) { for await _ in gate {} }
        XCTAssertTrue(try press("\r", 36, .command, in: w))
        try await Task.sleep(for: .milliseconds(150))
        thread.onReply("10")
        try await Task.sleep(for: .milliseconds(350))
        let second = try XCTUnwrap(inlineEditor(w))
        second.insertText("Second", replacementRange: second.selectedRange())
        release.finish()
        for _ in 0..<40 where w.attachedSheet == nil { try await Task.sleep(for: .milliseconds(50)) }
        let sheet = try XCTUnwrap(w.attachedSheet)
        w.endSheet(sheet)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(inlineEditor(w)?.string, "Second")
        XCTAssertNil(Drafts.shared[target].replies?["9"])
        let item = try XCTUnwrap(Outbox.shared.message(target, root: "9", body: .document(markdown: "First")))
        XCTAssertEqual(Outbox.shared.edit(item), .message(target, root: "9"))
        XCTAssertEqual(Drafts.shared[target].replies?["9"]?.text, "First")
        thread.onReply("9")
        try await Task.sleep(for: .milliseconds(350))
        XCTAssertEqual(inlineEditor(w)?.string, "First")
        XCTAssertEqual(Drafts.shared[target].replies?["10"]?.text, "Second")
    }

    func testCommandReturnSavesTheComment() async throws {
        let w = try await open()
        let thread = try XCTUnwrap(views(w.contentView, CommentThreadView.self).first)
        thread.onEdit(try XCTUnwrap(thread.comments.first))
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(editors(w).count, 2)
        let sent = try await commandReturn("Edited", in: inlineEditor(w), of: w)
        XCTAssertEqual(sent, ["PUT issue/QA-1/comment/9"])
    }

    func testCommandReturnSavesTheDescription() async throws {
        Drafts.shared.update(target) { $0.description = "" }  // its editor left open
        let w = try await open()
        XCTAssertEqual(editors(w).count, 2)
        let sent = try await commandReturn("A new description", in: editors(w).first, of: w)
        XCTAssertEqual(sent, ["PUT issue/QA-1"])
    }

    /// An editor a draft brought back takes Escape as its Cancel only once the reader is in it (CON-353): the card is
    /// drawn again for that.
    func testEscapeCancelsAnEditorBroughtBackOnceItHasTheKeyboard() async throws {
        Drafts.shared.update(target) { $0.description = "left open" }
        let w = try await open()
        _ = try press("\u{1b}", 53, [], in: w)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(Drafts.shared[target].description, "left open", "not touched yet")
        XCTAssertEqual(editors(w).count, 2)
        w.makeFirstResponder(editors(w).first)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertTrue(try press("\u{1b}", 53, [], in: w), "nothing on the page takes Escape")
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertNil(Drafts.shared[target].description)
        XCTAssertEqual(editors(w).count, 1)
    }

    func testEscapeInReplyLeavesTheDescriptionAlone() async throws {
        Drafts.shared.update(target) { $0.description = "Unsaved" }
        let w = try await open()
        w.makeFirstResponder(editors(w).first)
        try await Task.sleep(for: .milliseconds(150))
        let thread = try XCTUnwrap(views(w.contentView, CommentThreadView.self).first)
        thread.onReply("9")
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(editors(w).count, 3)
        XCTAssertTrue(w.firstResponder === inlineEditor(w))
        XCTAssertTrue(try press("\u{1b}", 53, [], in: w))
        try await Task.sleep(for: .milliseconds(200))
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
        let previews = thread.previews.values.sorted { $0.view.frame.minY < $1.view.frame.minY }
        XCTAssertEqual(previews.count, 2)
        let first = try XCTUnwrap(previews.first)
        XCTAssertGreaterThan(first.view.frame.height, 0)
        XCTAssertLessThan(first.view.frame.maxY, try XCTUnwrap(previews.last).view.frame.minY)
        try XCTUnwrap(previews.first { $0.rootView.text == "@Ann One" }).rootView.resume()
        try await Task.sleep(for: .milliseconds(400))
        let editor = try XCTUnwrap(inlineEditor(w))
        XCTAssertTrue(w.firstResponder === editor)
        XCTAssertEqual(editor.string, "@Ann One")
        XCTAssertEqual(thread.previews.values.map(\.rootView.text), ["Two"])
        editor.insertText("!", replacementRange: NSRange(location: editor.string.utf16.count, length: 0))
        XCTAssertTrue(try press("\u{1b}", 53, [], in: w))
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertNil(inlineEditor(w))
        XCTAssertEqual(thread.previews.count, 2)
        XCTAssertEqual(Drafts.shared[target].replies?["9"], .init(text: "@Ann One!", mentions: ["Ann": "1"]))
    }

    /// An unsent comment opens as a preview. None of the restored edits takes the keyboard until requested.
    func testTextTheLastQuitLeftIsInItsEditors() async throws {
        Drafts.shared.update(target) {
            ($0.summary, $0.description, $0.comment) = ("A title left", "A description left", "A comment left")
            ($0.editingComment, $0.edit) = ("9", "An edit left")
        }
        let w = try await open()
        let texts = editors(w).map(\.string)
        for left in ["A description left", "An edit left"] {
            XCTAssertTrue(texts.contains(left), "\(left) is not on the page: \(texts)")
        }
        XCTAssertEqual(views(w.contentView, NSTextField.self).filter(\.isEditable).map(\.stringValue), ["A title left"])
        XCTAssertFalse(w.firstResponder is NSTextView)
        XCTAssertFalse(texts.contains("A comment left"))
        try XCTUnwrap((w.delegate as? IssueWindowController)?.page.actions).perform(.comment)
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertEqual((w.firstResponder as? NSTextView)?.string, "A comment left")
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
            let w = try await open()
            let thread = try XCTUnwrap(views(w.contentView, CommentThreadView.self).first)
            if what == "reply" { thread.onReply("9") }
            if what == "edit" { thread.onEdit(try XCTUnwrap(thread.comments.first)) }
            try await Task.sleep(for: .milliseconds(400))
            _ = try await commandReturn(
                typed, in: what == "reply" || what == "edit" ? inlineEditor(w) : editors(w).first, of: w)
            try await Task.sleep(for: .milliseconds(600))
            XCTAssertNotNil(w.attachedSheet, "\(what): Jira's no is not said")
            if what == "comment" || what == "reply" {
                let root = what == "reply" ? "9" : nil
                let item = try XCTUnwrap(Outbox().message(target, root: root, body: .document(markdown: back)))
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
        try await Task.sleep(for: .milliseconds(200))
        for (root, text) in [("1" as String?, "First thread"), ("23", "Another thread"), (nil, "Top level")] {
            store.draftJump = .message(target, root: root)
            try await Task.sleep(for: .milliseconds(650))
            let editor = try XCTUnwrap(w.firstResponder as? NSTextView)
            XCTAssertEqual(editor.string, text)
            XCTAssertEqual(inlineEditor(w) != nil, root != nil)
            XCTAssertFalse(editor.visibleRect.isEmpty)
            XCTAssertNil(store.draftJump)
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
        try await Task.sleep(for: .milliseconds(700))
        XCTAssertNil(list.draftRequest)
        XCTAssertFalse(Folds.load(state.id).contains(fold))
        XCTAssertNil(inlineEditor(w))
        XCTAssertFalse(w.firstResponder is NSTextView)
        Drafts.shared.update(target) { $0.comment = "" }
        list.draftRequest = target
        try await Task.sleep(for: .milliseconds(500))
        let reply = try XCTUnwrap(inlineEditor(w))
        XCTAssertEqual(reply.string, "Under Hello")
        XCTAssertTrue(w.firstResponder === reply)
    }

    func testAnEmptyPreviewKeepsTheThreadReadyForTheNextIssue() async throws {
        let json = """
            {"id":"1","key":"QA-1","fields":{"summary":"S","status":{"id":"1","name":"To Do","statusCategory":{"key":"new","name":"To Do"}},
            "issuetype":{"id":"1","name":"Task"},"comment":{"comments":[],"total":0}}}
            """
        let issue: Issue = try decode(json)
        let store = IssueDetailStore(
            seed: PageSeed(
                target: target, issue: issue, children: [], related: [:], editMeta: nil, transitions: [], sprints: []))
        let w = page(store, embedded: true)
        defer { w.close() }
        func thread() async throws -> CommentThreadView {
            try await Task.sleep(for: .milliseconds(100))
            w.contentView?.layoutSubtreeIfNeeded()
            return try XCTUnwrap(views(w.contentView, CommentThreadView.self).first)
        }
        let first = try await thread()
        XCTAssertEqual(first.height, 0)
        store.issue?.thread = [
            Comment(
                id: "1", author: nil, body: .document(markdown: "Hello"), created: .now, updated: .now, parentId: nil)
        ]
        let filled = try await thread()
        XCTAssertTrue(first === filled)
        XCTAssertGreaterThan(filled.height, 0)
        store.issue?.thread = []
        let empty = try await thread()
        XCTAssertTrue(first === empty)
        XCTAssertEqual(empty.height, 0)
        XCTAssertTrue(views(empty, CommentRowView.self).allSatisfy(\.isHidden))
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
        #"{"id":"\#(n)","key":"QA-\#(n)","fields":{"summary":"Issue \#(n)","created":"2026-10-0\#(n)T09:56:55.551+0300","status":{"id":"1","name":"To Do","statusCategory":{"key":"new","name":"To Do"}},"issuetype":{"id":"1","name":"Task"},"assignee":{"accountId":"me","displayName":"Me"}}}"#
    }
    private func issueWithSubtasks() throws -> Issue {
        try decode(
            #"{"id":"1","key":"QA-1","fields":{"summary":"Title","status":{"id":"1","name":"To Do","statusCategory":{"key":"new","name":"To Do"}},"issuetype":{"id":"1","name":"Task"},"comment":{"comments":[],"total":0},"subtasks":[\#(record(2)),\#(record(3))]}}"#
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
        let other =
            #"{"id":"2","key":"QA-2","fields":{"summary":"Other","status":{"id":"1","name":"To Do","statusCategory":{"key":"new","name":"To Do"}},"issuetype":{"id":"1","name":"Task"}}}"#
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
