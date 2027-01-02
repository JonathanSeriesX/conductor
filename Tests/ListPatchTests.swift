import AppKit
import SwiftUI
import Synchronization
import XCTest

@testable import Conductor

/// kept.atlassian.net: QA-1, in the list until `listed` is off, and read by key only once the test lets it.
private final class KeptRowStub: StubProtocol {
    struct Jira {
        var listed = true
        var (summary, labels) = ("old", ["first"])
        var holds = false
        var reply: Unchecked<() -> Void>?
        var reads = 0
    }
    static let jira = Mutex(Jira())
    static func release() {
        let reply = jira.withLock { j in
            defer { (j.reply, j.holds) = (nil, false) }
            return j.reply
        }
        reply?.value()
    }

    override class func canInit(with request: URLRequest) -> Bool { request.url?.host() == "kept.atlassian.net" }

    override func startLoading() {
        let query = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let byKey = query.first { $0.name == "jql" }?.value?.hasPrefix("issuekey in") == true
        let me = Unchecked(value: self)
        let body = Self.jira.withLock { j -> String? in
            let labels = j.labels.map { "\"\($0)\"" }.joined(separator: ",")
            let row = issueJSON("QA-1", summary: j.summary, more: #","labels":[\#(labels)]"#)
            let body = #"{"issues":[\#(byKey || j.listed ? row : "")],"isLast":true,"count":1}"#
            if byKey { j.reads += 1 }
            guard byKey, j.holds else { return body }
            j.reply = Unchecked { me.value.answer(body) }
            return nil
        }
        if let body { answer(body) }
    }
}

final class ListPatchTests: XCTestCase {
    /// CON-494: a row kept greyed is read again by key. The answer took back an edit made while it was on its way, and
    /// no later reload brought the row, so the old value stayed.
    @MainActor func testAGreyedRowKeepsAnEditMadeWhileItIsReadAgain() async throws {
        URLProtocol.registerClass(KeptRowStub.self)
        defer { URLProtocol.unregisterClass(KeptRowStub.self) }
        for accepted in [false, true] {
            KeptRowStub.jira.withLock { $0 = .init() }
            let state = AccountState(
                account: Account(site: URL(string: "https://kept.atlassian.net")!, email: "e", token: "t"))
            let target = IssueTarget(accountID: state.id, key: "QA-1")
            let store = IssueListStore()
            let filters = ListFilters(account: state.id, text: "kept")
            await store.load(filters, accounts: [state])
            store.keep([target])
            KeptRowStub.jira.withLock { ($0.listed, $0.holds, $0.labels) = (false, true, ["second"]) }
            await store.load(filters, accounts: [state])
            await waitFor { KeptRowStub.jira.withLock { $0.reply != nil } }

            let issue = try XCTUnwrap(store.rows.first?.issue)
            let finish = state.writes.stage(issue, \.fields.summary, "new")
            store.patch([target]) { $0.fields.summary = "new" }
            if accepted {
                XCTAssertNil(finish(true))
                state.writes.committed("QA-1", id: "1")
                KeptRowStub.jira.withLock { $0.summary = "new" }
            }
            KeptRowStub.release()
            // The rest of the row is Jira's.
            await waitFor { store.rows.first?.issue.fields.labels == ["second"] }
            XCTAssertEqual(store.rows.first?.issue.fields.summary, "new")
            XCTAssertEqual(KeptRowStub.jira.withLock { $0.reads }, accepted ? 2 : 1)
            if !accepted { XCTAssertNil(finish(true)) }
        }
    }

    @MainActor func testReopeningUsesAllCachedAccountsAndKeepsTheirPendingEditsSeparate() throws {
        func site(_ name: String) -> AccountState {
            AccountState(account: Account(site: URL(string: "https://\(name).atlassian.net")!, email: "e", token: "t"))
        }
        let a = site("reopen-a")
        let b = site("reopen-b")
        let f = Smart.assigned.filters(account: nil)
        let name = "list-" + DiskCache.hash(f.jql)
        let issue = try a.client.decoder.decode(Issue.self, from: Data(issueJSON("QA-1", summary: "Original").utf8))
        a.lists[name] = [issue]
        let store = IssueListStore()
        store.reopen(f, accounts: [a, b])
        XCTAssertNil(store.shownKey)
        XCTAssertTrue(store.rows.isEmpty)
        b.lists[name] = [issue]
        let finish = a.writes.stage(issue, \.fields.summary, "Pending")
        var search = f
        search.text = "other"
        store.reopen(search, accounts: [a, b])
        XCTAssertNil(store.shownKey)
        store.reopen(f, accounts: [a, b])
        XCTAssertEqual(store.shown, f)
        XCTAssertEqual(store.rows.count, 2)
        XCTAssertEqual(store.rows.first { $0.state === a }?.issue.fields.summary, "Pending")
        XCTAssertEqual(store.rows.first { $0.state === b }?.issue.fields.summary, "Original")
        _ = finish(false)
    }

    /// A unified list holds ABC-12 from two sites: an edit made through one account changes that account's row only.
    @MainActor func testPatchChangesOnlyTheTargetedAccountsRow() throws {
        let site = { (h: String) in
            AccountState(account: Account(site: URL(string: "https://\(h).atlassian.net")!, email: "e", token: "t"))
        }
        let (a, b) = (site("a"), site("b"))
        let issue = try a.client.decoder.decode(Issue.self, from: Data(issueJSON("ABC-12").utf8))
        let store = IssueListStore()
        store.rows = [ListRow(issue: issue, state: a), ListRow(issue: issue, state: b)]
        store.patch([IssueTarget(accountID: b.id, key: "ABC-12")]) { $0.fields.summary = "changed" }
        XCTAssertEqual(store.rows.map(\.issue.fields.summary), ["s", "changed"])
    }

    @MainActor func testEditsKeepTheHeightSweepUntilRowIdentityOrLayoutChanges() throws {
        let state = AccountState(account: Account(site: URL(string: "https://rows.invalid")!, email: "e", token: "t"))
        let issue = try state.client.decoder.decode(Issue.self, from: Data(issueJSON("QA-1", summary: "Original").utf8))
        let store = IssueListStore()
        let row = ListRow(issue: issue, state: state)
        store.rows = [row]
        let before = store.displayRows(toggled: [])
        store.apply(
            .init(targets: [row.target], change: { $0.fields.watches = Watches(watchCount: 1, isWatching: true) }))
        let after = store.displayRows(toggled: [])
        XCTAssertTrue(after[0].row.issue.fields.watches?.isWatching == true)
        let same = IssueTable.Coordinator.sameLayout
        XCTAssertTrue(same(before, after))
        var deeper = after
        deeper[0].continues = [false]
        XCTAssertFalse(same(before, deeper))
        var middle = deeper
        middle[0].continues = [true]
        XCTAssertNotEqual(middle, deeper)
        XCTAssertTrue(same(middle, deeper))
        store.patch([row.target]) { $0.fields.summary = "Changed" }
        XCTAssertFalse(same(before, store.displayRows(toggled: [])))
        let other = AccountState(account: Account(site: URL(string: "https://other.invalid")!, email: "e", token: "t"))
        XCTAssertFalse(same(before, [DisplayRow(row: ListRow(issue: issue, state: other))]))
        XCTAssertFalse(same(before, []))
    }

    /// Flipping the order's direction keeps every row's measured height; another field, or the account tag, does not.
    @MainActor func testSortDirectionFlipKeepsRowHeights() {
        typealias C = IssueTable.Coordinator
        let down = ListFilters.Sort(field: .updated, descending: true)
        let up = ListFilters.Sort(field: .updated, descending: false)
        XCTAssertEqual(C.layout(site: false, sort: down), C.layout(site: false, sort: up))
        XCTAssertNotEqual(
            C.layout(site: false, sort: down), C.layout(site: false, sort: .init(field: .due, descending: true)))
        XCTAssertNotEqual(C.layout(site: false, sort: down), C.layout(site: true, sort: down))
    }

    /// A direction flip on a long list is the whole list reversed: past the move limit, it goes in at once.
    func testReversedLongListGoesInAtOnce() {
        let rows = (0..<500).map { "a|QA-\($0)" }
        XCTAssertNil(IssueTable.Coordinator.steps(from: rows, to: rows.reversed(), moves: 100))
    }

    /// CON-303: an issue edited far down sorts to the top in one move, and its row leaves its place in sight with
    /// neither a fade nor a slide, so nothing of it shows over or under its neighbours during the glide.
    func testFarMoveLeavesWithoutFadeOrSlide() {
        var rows = (0..<110).map { "a|QA-\($0)" }
        let old = rows
        rows.insert(rows.remove(at: 55), at: 0)
        XCTAssertEqual(IssueTable.Coordinator.steps(from: old, to: rows, moves: 100), [.move(55, 0)])
        let leaving = IssueTable.Coordinator.leaving([.effectFade, .slideUp])
        XCTAssertFalse(leaving.contains(.effectFade))
        XCTAssertFalse(leaving.contains(.slideUp))
        XCTAssertEqual(leaving, [])
    }
}
extension ListPatchTests {

    /// CON-304: Escape that closed the Recent Searches strip is the strip's, however recent; the app's own presses
    /// and clicks just before still leave the field as it is.
    func testStripClosedByEscapeIsNotTheAppsOwn() {
        XCTAssertFalse(IssueListView.stripClosedByOwnEvent(.keyDown, keyCode: 53, inStrip: false, age: 0.01))
        XCTAssertFalse(IssueListView.stripClosedByOwnEvent(.keyDown, keyCode: 53, inStrip: true, age: 0.01))
        XCTAssertTrue(IssueListView.stripClosedByOwnEvent(.keyDown, keyCode: 36, inStrip: false, age: 0.01))  // ↩
        XCTAssertTrue(IssueListView.stripClosedByOwnEvent(.leftMouseDown, keyCode: nil, inStrip: false, age: 0.1))
        XCTAssertTrue(IssueListView.stripClosedByOwnEvent(.leftMouseUp, keyCode: nil, inStrip: true, age: 5))
        XCTAssertFalse(IssueListView.stripClosedByOwnEvent(.keyDown, keyCode: 0, inStrip: false, age: 1))
        XCTAssertFalse(IssueListView.stripClosedByOwnEvent(.keyUp, keyCode: nil, inStrip: false, age: 0.01))
    }

    /// CON-313: the strip is fed only while the search field's editor has the keyboard.
    @MainActor func testSearchFieldEditingNeedsTheSearchFieldsEditor() {
        let editor = NSTextView()
        editor.isFieldEditor = true
        XCTAssertFalse(IssueListView.searchFieldEditing(nil))
        XCTAssertFalse(IssueListView.searchFieldEditing(NSTableView()))
        XCTAssertFalse(IssueListView.searchFieldEditing(editor))  // no field: another editor, or none
        final class Field: NSSearchField, NSTextViewDelegate {}
        let field = Field()
        editor.delegate = field
        XCTAssertTrue(IssueListView.searchFieldEditing(editor))
        editor.isFieldEditor = false
        XCTAssertFalse(IssueListView.searchFieldEditing(editor))
    }

    /// CON-540: after a pick the field hears a change, so that the next rows show, and its text and caret are the same.
    /// Text the user has changed, selected or left since is left alone.
    @MainActor func testAPickReopensTheStripAndLeavesTheText() throws {
        final class Heard: NSObject, NSSearchFieldDelegate {
            var texts: [String] = []
            func controlTextDidChange(_ n: Notification) { texts.append((n.object as! NSTextField).stringValue) }
        }
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 300, height: 60), styleMask: [], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let (field, heard) = (NSSearchField(frame: NSRect(x: 10, y: 10, width: 200, height: 24)), Heard())
        field.delegate = heard
        window.contentView?.addSubview(field)
        let text = #"status = "In Progress" "#
        field.stringValue = text
        XCTAssertTrue(window.makeFirstResponder(field))
        let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
        let end = NSRange(location: text.utf16.count, length: 0)
        editor.setSelectedRange(end)
        IssueListView.reopenStrip(window.firstResponder, for: text)
        XCTAssertEqual(heard.texts, [text + " ", text])
        XCTAssertEqual(editor.string, text)
        XCTAssertEqual(editor.selectedRange(), end)

        IssueListView.reopenStrip(window.firstResponder, for: "status = ")
        editor.selectAll(nil)
        IssueListView.reopenStrip(window.firstResponder, for: text)
        window.makeFirstResponder(nil)
        IssueListView.reopenStrip(window.firstResponder, for: text)
        XCTAssertEqual(heard.texts.count, 2)
        XCTAssertEqual(field.stringValue, text)
    }

    /// CON-505: the clause being typed completes, whatever comes before it; an "and" inside quotes is part of a value.
    func testCompletionReadsTheLastClause() {
        func parts(_ query: String) -> [String] {
            let (done, clause) = IssueListView.lastClause(query)
            return [done, clause]
        }
        XCTAssertEqual(parts("sta"), ["", "sta"])
        XCTAssertEqual(parts("project = QA AND sta"), ["project = QA AND ", "sta"])
        XCTAssertEqual(parts("a = 1 or b = 2 and  status = In P"), ["a = 1 or b = 2 and  ", "status = In P"])
        XCTAssertEqual(
            parts(#"project = "R and D" AND text ~ "salt and p"#),
            [#"project = "R and D" AND "#, #"text ~ "salt and p"#])
        XCTAssertEqual(parts("status = brand"), ["", "status = brand"])
    }

    private static let jqlFields: [JQLAutocomplete.Field] = [
        .init(value: "created", displayName: "created", auto: nil, operators: ["=", "!=", ">", ">=", "<", "<=", "is"]),
        .init(value: "project", displayName: "project", auto: "true"),
        .init(value: "\"Start date\"", displayName: "Start date - cf[10015]", auto: nil),
        .init(value: "status", displayName: "status", auto: "true", operators: ["was", "is", "in", "=", "not in"]),
        .init(value: "statusCategory", displayName: "statusCategory", auto: "true"),
        .init(value: "text", displayName: "text", auto: nil, operators: ["~"]),
    ]

    /// CON-505: a word offers the issues that match it, five at most, and then the fields that start with it. It used
    /// to offer the fields only when no issue matched.
    func testAWordOffersFiveIssuesAndThenFields() throws {
        XCTAssertEqual(
            IssueListView.completion(for: "sta", fields: Self.jqlFields), .issues(fieldPrefix: "sta", head: ""))
        let issues = try (1...6).map {
            try JSONDecoder().decode(Issue.self, from: Data(issueJSON("QA-\($0)", summary: "Start").utf8))
        }
        func rows(_ count: Int, _ prefix: String = "sta") -> [String] {
            IssueListView.suggestionRows(
                Array(issues.prefix(count)), Self.jqlFields, startingWith: prefix, head: ""
            ).map(\.completion)
        }
        let fields = ["status ", "statusCategory ", "\"Start date\" "]
        XCTAssertEqual(rows(6), ["QA-1", "QA-2", "QA-3", "QA-4", "QA-5"] + fields)
        XCTAssertEqual(rows(0), fields)
        XCTAssertEqual(rows(1, ""), ["QA-1"])
        let many = (1...20).map { JQLAutocomplete.Field(value: "sta\($0)", displayName: "", auto: nil) }
        XCTAssertEqual(IssueListView.suggestionRows(issues, many, startingWith: "sta", head: "").count, 8)
    }

    /// CON-505: a plain search offers no fields past its first word, whichever JQL words or field names are in it.
    func testAPlainSearchIsNotCompletedAsJQL() {
        for text in [
            "fix the login", "login and logout", "sign in", "status update", "project is late", "text in header file",
            "not sta", "s", "log-in", #"fix "this and sta"#,
        ] {
            XCTAssertEqual(
                IssueListView.completion(for: text, fields: Self.jqlFields), .issues(fieldPrefix: "", head: ""), text)
        }
    }

    /// CON-505: JQL is completed by where the caret is in it, and offers no issues.
    func testJQLIsCompletedByItsContext() {
        func check(_ text: String, _ expected: IssueListView.Completion, line: UInt = #line) {
            XCTAssertEqual(
                IssueListView.completion(for: text, fields: Self.jqlFields), expected, text, line: line)
        }
        func value(_ field: String, _ partial: String, _ head: String, tail: String = " ") -> IssueListView.Completion {
            .values(field: field, partial: partial, head: head, tail: tail)
        }
        // A field.
        check("project = QA AND sta", .fields(prefix: "sta", head: "project = QA AND "))
        check("project = QA and not (sta", .fields(prefix: "sta", head: "project = QA and not ("))
        check(#"project = QA AND "Start d"#, .fields(prefix: #""Start d"#, head: "project = QA AND "))
        check("NOT sta", .issues(fieldPrefix: "sta", head: "NOT "))
        // An operator: those the field takes, or all.
        check("status ", .keywords(["=", "in", "not in", "is"], head: "status "))
        check("project = QA AND status n", .keywords(["not in"], head: "project = QA AND status "))
        check("project !", .keywords(["!=", "!~"], head: "project "))
        check("created <", value("created", "", "created < "))
        // A value.
        check("status = In", value("status", "In", "status = "))
        check("status = In P", value("status", "In P", "status = "))
        check("project = QA AND status = In", value("status", "In", "project = QA AND status = "))
        check(#""start date" = 1"#, value("start date", "1", #""start date" = "#))
        check(#"text ~ "salt and sta"#, value("text", "salt and sta", "text ~ "))
        check("status is ", .keywords(["EMPTY", "NULL", "NOT EMPTY"], head: "status is "))
        check("status is not e", .keywords(["EMPTY"], head: "status is not "))
        check(#"status = "In Progress""#, .nothing)
        // A list.
        check("status in Do", value("status", "Do", "status in (", tail: ""))
        check("status in (Do", value("status", "Do", "status in (", tail: ""))
        check(#"status not in ("To Do", In"#, value("status", "In", #"status not in ("To Do", "#, tail: ""))
        check(#"status in (Done, "In P"#, value("status", "In P", "status in (Done, ", tail: ""))
        check(#"status in (f("a"), D"#, value("status", "D", #"status in (f("a"), "#, tail: ""))
        // What follows a whole clause.
        check("project = QA ", .keywords(["AND", "OR", "ORDER BY"], head: "project = QA "))
        check("(project = QA) o", .keywords(["OR", "ORDER BY"], head: "(project = QA) "))
        check(#"status in (Done, "To Do") a"#, .keywords(["AND"], head: #"status in (Done, "To Do") "#))
        check("sprint in openSprints() ", .keywords(["AND", "OR", "ORDER BY"], head: "sprint in openSprints() "))
        check("status is not EMPTY ord", .keywords(["ORDER BY"], head: "status is not EMPTY "))
        // The order.
        check("project = QA ORDER BY cre", .fields(prefix: "cre", head: "project = QA ORDER BY "))
        check("order by created, sta", .fields(prefix: "sta", head: "order by created, "))
        check("order by created ", .keywords(["ASC", "DESC"], head: "order by created "))
        check(#"order by "Start date" d"#, .keywords(["DESC"], head: #"order by "Start date" "#))
    }

    /// CON-270: the search prompt ends in "…" instead of being clipped mid-word.
    @MainActor func testSearchPromptTruncatesAtTheTail() {
        final class Field: NSSearchField, NSTextViewDelegate {}
        let field = Field()
        field.placeholderString = "Search, JQL, or paste a Jira link"
        SearchFieldTruncation.truncateTail(field)
        XCTAssertEqual(field.cell?.lineBreakMode, .byTruncatingTail)
        XCTAssertEqual(field.cell?.truncatesLastVisibleLine, true)
    }

    /// CON-505: SwiftUI's own update of the toolbar's field put clipping back.
    @MainActor func testSearchPromptKeepsItsTailAsSwiftUIUpdatesTheField() async throws {
        let previous = IssueWindows.session
        defer { IssueWindows.session = previous }
        struct List: View {
            let filters: Binding<ListFilters>
            @FocusState var sidebarFocused: Bool
            let store = IssueListStore()
            var body: some View {
                IssueListView(
                    filters: filters, selection: .constant([]), titleWidth: .constant(0), store: store,
                    sidebarFocused: $sidebarFocused)
            }
        }
        let session = Session(accounts: [])
        let filters = Binding(
            get: { session.navigationRequest ?? ListFilters() }, set: { session.navigationRequest = $0 })
        let host = NSHostingView(rootView: List(filters: filters).environment(session))
        host.sceneBridgingOptions = .all
        let window = NSWindow(
            contentRect: NSRect(x: -30000, y: -30000, width: 900, height: 400), styleMask: [.titled, .resizable],
            backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFrontRegardless()
        defer { window.close() }
        func field() -> NSSearchField? {
            window.toolbar?.items.lazy.compactMap { ($0 as? NSSearchToolbarItem)?.searchField }.first
        }
        await waitFor("no search field") { field() != nil }
        filters.wrappedValue.text = "typed"
        await waitFor("not updated") { field()?.stringValue == "typed" }
        XCTAssertEqual(field()?.cell?.lineBreakMode, .byTruncatingTail)
    }

    /// CON-505: the page scrolls under the toolbar, and a click there, on the search field say, is not the page's.
    @MainActor func testAClickOnTheToolbarLeavesTheKeyboardWhereItIs() async throws {
        // The page's monitor sees the press first; a title bar would then follow it.
        final class Deaf: NSWindow { override func sendEvent(_ event: NSEvent) {} }
        let window = Deaf(
            contentRect: NSRect(x: -30000, y: -30000, width: 400, height: 300),
            styleMask: [.titled, .fullSizeContentView], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let content = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        let scroll = NSScrollView(frame: content.bounds)
        let page = PageKeyView(frame: scroll.bounds)
        scroll.documentView = NSView(frame: scroll.bounds)
        window.contentView = content
        content.addSubview(scroll)
        scroll.documentView?.addSubview(page)
        window.orderFrontRegardless()
        func click(y: CGFloat) async throws -> NSResponder? {
            window.makeFirstResponder(nil)
            NSApp.sendEvent(
                try XCTUnwrap(
                    NSEvent.mouseEvent(
                        with: .leftMouseDown, location: NSPoint(x: 250, y: y), modifierFlags: [],
                        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                        context: nil, eventNumber: 0, clickCount: 1, pressure: 1)))
            try await Task.sleep(for: .milliseconds(50))  // the page takes the keyboard a turn later
            return window.firstResponder
        }
        XCTAssertLessThan(window.contentLayoutRect.maxY, 300)
        let afterToolbar = try await click(y: 295)
        XCTAssertTrue(afterToolbar === window)
        let afterPage = try await click(y: 150)
        XCTAssertTrue(afterPage === page)
    }
}

extension ListPatchTests {
    /// A throwaway folder for one test, removed when it ends; the folder itself is left for the writer to make.
    private func binFile() -> URL {
        let dir = FileManager.default.temporaryDirectory.appending(
            path: "BinWriterTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir.appending(path: "items.json")
    }

    private func binItem(_ key: String) -> BinItem {
        BinItem(id: UUID(), date: .now, accountID: nil, key: key, kind: .parent(nil))
    }

    private func savedKeys(_ file: URL) throws -> [String] {
        try JSONDecoder().decode([BinItem].self, from: Data(contentsOf: file)).map(\.key)
    }

    func testClosingAfterRapidDraftChangesPersistsOnlyTheLastEdit() throws {
        let key = "test-drafts-\(UUID().uuidString)"
        XCTAssertFalse(UserDefaults.conductor === UserDefaults.standard)
        XCTAssertNotEqual(UserDefaults.conductorDomain, Bundle.main.bundleIdentifier)
        defer { UserDefaults.conductor.removeObject(forKey: key) }
        let target = IssueTarget(accountID: UUID(), key: "QA-1")
        let writer = SnapshotWriter<[IssueTarget: IssueDraft]>(defaultsKey: key)
        var draft = IssueDraft()
        draft.description = String(repeating: "abc🙂", count: 8000)
        for i in 1...70 {
            draft.comment = "Edit \(i)"
            writer.save([target: draft])
        }
        writer.flush()
        func saved() throws -> [IssueTarget: IssueDraft] {
            try JSONDecoder().decode(
                [IssueTarget: IssueDraft].self, from: XCTUnwrap(UserDefaults.conductor.data(forKey: key)))
        }
        XCTAssertEqual(try saved(), [target: draft])
        XCTAssertNil(UserDefaults.standard.data(forKey: key))
        writer.save([:])
        writer.flush()
        XCTAssertTrue(try saved().isEmpty)
    }

    /// CON-330: a bulk status update's many saves are one write of the newest list, made off the caller's thread.
    func testBinWritesCoalesceToTheNewestList() throws {
        let file = binFile()
        let writer = SnapshotWriter<[BinItem]>(file: file, delay: 60)
        var items: [BinItem] = []
        for i in 0..<50 {
            items.insert(binItem("QA-\(i)"), at: 0)
            writer.save(items)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))  // nothing written per save
        writer.flush()
        XCTAssertEqual(try savedKeys(file), items.map(\.key))
    }

    /// CON-330: waiting saves are written on their own soon after, and a flush (as at quit) is on disk on return.
    func testBinWriteLandsWithoutAFlushAndFlushIsDurable() throws {
        let file = binFile()
        let writer = SnapshotWriter<[BinItem]>(file: file, delay: 0.05)
        writer.save([binItem("QA-1")])
        let landed = expectation(description: "written")
        DispatchQueue.global().asyncAfter(deadline: .now() + 1) {
            if FileManager.default.fileExists(atPath: file.path) { landed.fulfill() }  // before any flush
        }
        wait(for: [landed], timeout: 5)
        XCTAssertEqual(try savedKeys(file), ["QA-1"])

        writer.save([binItem("QA-2"), binItem("QA-1")])
        writer.flush()
        XCTAssertEqual(try savedKeys(file), ["QA-2", "QA-1"])
        writer.save([])
        writer.flush()
        XCTAssertEqual(try savedKeys(file), [])
    }
}

extension ListPatchTests {
    @MainActor func testAReplyClearsOnlyItsOwnOfflineMarkAndRejectsLateFailures() async {
        let c = Connectivity()
        let sent = ContinuousClock.now
        c.report(URLError(.timedOut), host: "one")
        c.report(URLError(.timedOut), host: "two")
        await c.received(host: "one")
        c.report(URLError(.timedOut), host: "one", sent: sent)
        XCTAssertEqual(c.offlineHosts, ["two"])
        await c.received(host: "two")
        XCTAssertFalse(c.isOffline)
    }

    func testPastedImageConvertsOnlyTheBitmapAndPreservesFileBytes() async throws {
        let bitmap = try XCTUnwrap(
            NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: 4, pixelsHigh: 3, bitsPerSample: 8, samplesPerPixel: 4,
                hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        let tiff = try XCTUnwrap(bitmap.tiffRepresentation)
        let png = try await PastedImage(source: .image(tiff), name: "test.png").bytes()
        XCTAssertTrue(png.starts(with: [137, 80, 78, 71]))
        let pass = try await PastedImage(source: .png(png), name: "test.png").bytes()
        XCTAssertEqual(pass, png)
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        try tiff.write(to: url)
        let file = try await PastedImage(source: .file(url), name: "original.tiff").bytes()
        XCTAssertEqual(file, tiff)
    }
}

extension ListPatchTests {
    /// CON-302. A new query can contain exactly the same rows, so a table diff will not
    /// interrupt an arrow-key glide. The previous animation must not carry the new list away.
    @MainActor func testSwitchWhileScrollingOpensAtTheTop() throws {
        let session = Session(accounts: [])
        let state = AccountState(account: Account(site: URL(string: "https://scroll.invalid")!, email: "e", token: "t"))
        var rows = try (1...81).map { n in
            let json = issueJSON("QA-\(n)", id: "\(n)", summary: "row")
            let issue = try JSONDecoder().decode(Issue.self, from: Data(json.utf8))
            return DisplayRow(row: ListRow(issue: issue, state: state))
        }
        let arriving = rows.removeLast()
        func table(_ rows: [DisplayRow], list: ListKey) -> IssueTable {
            IssueTable(
                rows: rows, footer: nil, selection: .constant([]), chips: 35,
                content: { i in
                    ListRowView(
                        d: rows[i], site: false, sort: .init(), selected: false, emphasized: false, above: false,
                        below: false, expanded: false, pending: false, stale: false, tips: false, toggle: nil)
                }, session: session, menu: { _ in nil }, open: { _ in }, key: { _ in false }, lastShown: { _ in },
                list: list)
        }
        var list = ListKey(accounts: [state.id], jql: "project = QA", typed: true)
        let host = NSHostingView(rootView: table(rows, list: list))
        let window = NSWindow(
            contentRect: NSRect(x: -30_000, y: -30_000, width: 750, height: 600),
            styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFrontRegardless()
        defer { window.close() }
        func settle(_ delay: TimeInterval) {
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            RunLoop.main.run(until: Date(timeIntervalSinceNow: delay))
        }
        func find(_ v: NSView) -> NSScrollView? {
            if let sv = v as? NSScrollView, sv.documentView is IssueOutline { return sv }
            return v.subviews.lazy.compactMap(find).first
        }
        settle(0.2)
        let sv = try XCTUnwrap(find(host))
        sv.glide(to: 1800)
        settle(0.05)
        XCTAssertGreaterThan(sv.contentView.bounds.minY, 500)
        list.jql = "project = QA order by key"
        host.rootView = table(rows, list: list)
        settle(0.4)
        XCTAssertTrue(find(host) === sv)
        XCTAssertEqual(sv.contentView.bounds.minY, -sv.contentInsets.top, accuracy: 1)

        // The server can return a different order once the locally sorted rows are already on screen (CON-362).
        let moved = Array(rows.prefix(8))
        rows.removeFirst(moved.count)
        rows.append(contentsOf: moved)
        withAnimation(.smooth(duration: 0.35)) { host.rootView = table(rows, list: list) }
        settle(0.5)
        XCTAssertEqual(sv.contentView.bounds.minY, -sv.contentInsets.top, accuracy: 1)

        // A refresh while reading farther down keeps the visible row and its offset when a row arrives above it.
        sv.glide(to: 1660, animated: false)
        settle(0.2)
        let outline = try XCTUnwrap(sv.documentView as? IssueOutline)
        func top() -> CGFloat { outline.convert(sv.contentView.bounds, from: sv.contentView).minY }
        let first = outline.row(at: NSPoint(x: outline.bounds.midX, y: top() + sv.contentInsets.top + 1))
        guard first > 0 else { return XCTFail("Expected to be reading past the start of the list") }
        let offset = outline.rect(ofRow: first).minY - top()
        rows.insert(arriving, at: 0)
        withAnimation(.smooth(duration: 0.35)) { host.rootView = table(rows, list: list) }
        settle(0.5)
        XCTAssertEqual(outline.rect(ofRow: first + 1).minY - top(), offset, accuracy: 1)
    }
}

extension ListPatchTests {
    /// CON-509. The filter chips take their height a pass after a launch's first rows, and the scroll view then kept the
    /// rows where they were under them: a list left at its end opened short of it by that much, for a frame.
    @MainActor func testAListLeftAtItsEndStaysThereAsTheChipsComeIn() throws {
        let session = Session(accounts: [])
        let state = AccountState(account: Account(site: URL(string: "https://end.invalid")!, email: "e", token: "t"))
        session.attach(state)
        let rows = try (1...60).map { n in
            let json = issueJSON("QA-\(n)", id: "\(n)", summary: "row")
            let issue = try JSONDecoder().decode(Issue.self, from: Data(json.utf8))
            return DisplayRow(row: ListRow(issue: issue, state: state))
        }
        let list = ListKey(accounts: [state.id], jql: "project = END")
        ScrollMemory.keep(.init(list: list, anchors: [.end], deep: false))
        defer { ScrollMemory.forget(account: state.id, defaults: .conductor) }
        func table(chips: CGFloat) -> IssueTable {
            IssueTable(
                rows: rows, footer: nil, selection: .constant([]), chips: chips,
                content: { i in
                    ListRowView(
                        d: rows[i], site: false, sort: .init(), selected: false, emphasized: false, above: false,
                        below: false, expanded: false, pending: false, stale: false, tips: false, toggle: nil)
                }, session: session, menu: { _ in nil }, open: { _ in }, key: { _ in false }, lastShown: { _ in },
                list: list)
        }
        let host = NSHostingView(rootView: table(chips: 0))
        let window = NSWindow(
            contentRect: NSRect(x: -30_000, y: -30_000, width: 750, height: 600),
            styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFrontRegardless()
        defer { window.close() }
        func find(_ v: NSView) -> NSScrollView? {
            if let sv = v as? NSScrollView, sv.documentView is IssueOutline { return sv }
            return v.subviews.lazy.compactMap(find).first
        }
        host.layoutSubtreeIfNeeded()
        let sv = try XCTUnwrap(find(host))
        func short() throws -> CGFloat { try XCTUnwrap(sv.documentView).frame.height - sv.contentView.bounds.maxY }
        XCTAssertEqual(try short(), 0, accuracy: 1)
        for chips in [35, 83, 35] as [CGFloat] {
            host.rootView = table(chips: chips)
            host.layoutSubtreeIfNeeded()
            XCTAssertEqual(try short(), 0, accuracy: 1)
            window.displayIfNeeded()
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.3))
        }
    }
}

extension ListPatchTests {
    @MainActor func testUnchangedWholeListTouchesOnlyItsOwnLastSave() throws {
        let state = AccountState(account: Account(site: URL(string: "https://cache.invalid")!, email: "e", token: "t"))
        func row(_ n: Int, summary: String = "row") throws -> ListRow {
            let json = issueJSON("QA-\(n)", id: "\(n)", summary: summary)
            return ListRow(issue: try JSONDecoder().decode(Issue.self, from: Data(json.utf8)), state: state)
        }
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        typealias Snapshot = DiskCache.ListSnapshot
        let date = Date(timeIntervalSinceReferenceDate: 820_000_000.5)
        let (one, two) = try (row(1), row(2))
        let first = Snapshot(rows: [one, two], date: date)
        XCTAssertTrue(try first.save(to: url, replacing: nil))
        let next = Snapshot(rows: [try row(1), two], date: date + 5)
        XCTAssertFalse(try next.save(to: url, replacing: first))
        XCTAssertEqual(
            try FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date, next.date)
        let edited = Snapshot(rows: [try row(1, summary: "edited"), two], date: date + 10)
        XCTAssertTrue(try edited.save(to: url, replacing: next))
        let reordered = Snapshot(rows: edited.rows.reversed(), date: date + 15)
        XCTAssertTrue(try reordered.save(to: url, replacing: edited))
        // A different window replaced our copy. A match with our last save no longer suffices.
        let back = Snapshot(rows: next.rows, date: date + 20)
        XCTAssertTrue(try back.save(to: url, replacing: next))
        XCTAssertEqual(try JSONDecoder().decode([Issue].self, from: Data(contentsOf: url)), [one.issue, two.issue])
        try FileManager.default.removeItem(at: url)
        XCTAssertTrue(try back.save(to: url, replacing: back))
    }
}

extension ListPatchTests {
    /// A search edit sends the same rows back to the table. They keep AppKit's layout schedule.
    /// A real change still needs to draw before the frame that brings it.
    @MainActor func testUnchangedCellsDoNotForceLayoutButChangedCellsStillDo() throws {
        let session = Session(accounts: [])
        let row = IssueTableRow()
        let window = NSWindow(
            contentRect: NSRect(x: -30_000, y: -30_000, width: 400, height: 56), styleMask: .borderless,
            backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = row
        let caption = TableCell(content: .caption, separator: false, session: session)
        row.show(caption, id: "caption")
        let host = try XCTUnwrap(
            row.subviews.flatMap(\.subviews).first { $0.nextResponder is NSHostingController<TableCell> })
        host.needsLayout = true
        row.show(caption, id: "caption")
        XCTAssertTrue(host.needsLayout)
        row.show(TableCell(content: .spinner, separator: false, session: session), id: "spinner")
        XCTAssertEqual(row.rowID, "spinner")
        XCTAssertFalse(host.needsLayout)
    }

    /// Closing a table before its first display-link tick must release the coordinator.
    @MainActor func testClosingAnIssueListStopsItsBackgroundMeasurements() {
        weak var owner: IssueTable.Coordinator?
        autoreleasepool {
            let frame = NSRect(x: 0, y: 0, width: 420, height: 600)
            let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: true)
            let scroll = NSScrollView(frame: frame)
            let table = IssueOutline(frame: frame)
            table.addTableColumn(NSTableColumn(identifier: .init("Row")))
            let coordinator = IssueTable.Coordinator()
            owner = coordinator
            coordinator.outline = table
            table.coordinator = coordinator
            scroll.documentView = table
            window.contentView = scroll
            XCTAssertNotNil(table.window)
            window.contentView = nil
            XCTAssertNil(table.window)
        }
        XCTAssertNil(owner)
    }
}

extension ListPatchTests {
    /// CON-529. At a zoom a row takes a part of a point more than it was measured at out of the window: folded and
    /// unfolded, a summary of two lines came back cut to one.
    @MainActor func testRowsHaveRoomForTheirSummariesAtAnyZoomAndAfterAFold() throws {
        let session = Session(accounts: [])
        let state = AccountState(account: Account(site: URL(string: "https://fold.invalid")!, email: "e", token: "t"))
        session.attach(state)
        let long = String(repeating: "A summary that takes two lines ", count: 4)
        func row(_ n: Int, _ summary: String, under parent: Int? = nil, level: Int = 0) throws -> ListRow {
            let more = parent.map { #","parent":{"id":"\#($0)","key":"QA-\#($0)","fields":{"summary":"p"}}"# } ?? ""
            let json = issueJSON("QA-\(n)", id: "\(n)", summary: summary, more: more)
            var issue = try JSONDecoder().decode(Issue.self, from: Data(json.utf8))
            issue.fields.issuetype.hierarchyLevel = level
            return ListRow(issue: issue, state: state)
        }
        let epic = try row(2, "An epic", level: 1)
        let rows =
            try [
                row(1, "Above"), epic, row(3, long, under: 2), row(4, "Its subtask", under: 3, level: -1),
                row(5, "Short", under: 2), row(6, long, under: 2),
            ] + (7...40).map { try row($0, $0.isMultiple(of: 2) ? long : "Below", under: $0 == 9 ? 99 : nil) }
        func table(folded: Bool, zoom: CGFloat) -> some View {
            let toggled: Set<String> = folded ? [epic.foldID] : []
            let shown = DisplayRow.nest(rows, toggled: toggled, sort: .init(field: .created, descending: true))
            return IssueTable(
                rows: shown, footer: nil, selection: .constant([]), chips: 35,
                content: { i in
                    ListRowView(
                        d: shown[i], site: false, sort: .init(), selected: false, emphasized: false, above: false,
                        below: false, expanded: shown[i].isOpen(toggled), pending: false, stale: false, tips: false,
                        toggle: shown[i].children.isEmpty ? nil : {})
                }, session: session, menu: { _ in nil }, open: { _ in }, key: { _ in false }, lastShown: { _ in }
            ).interfaceZoom(zoom)
        }
        func find(_ v: NSView) -> IssueOutline? { v as? IssueOutline ?? v.subviews.lazy.compactMap(find).first }
        for zoom in [1, 1.1, 1.3] as [CGFloat] {
            let host = NSHostingView(rootView: table(folded: false, zoom: zoom))
            let window = NSWindow(
                contentRect: NSRect(x: -30_000, y: -30_000, width: 460 * zoom, height: 700), styleMask: .borderless,
                backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.orderFrontRegardless()
            defer { window.close() }
            func settle() {
                host.layoutSubtreeIfNeeded()
                RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.6))
            }
            settle()
            let outline = try XCTUnwrap(find(host))
            /// The heights of the rows in the window, each as high as what it draws in it.
            func heights(_ when: String) throws -> [CGFloat] {
                let rows = outline.rows(in: outline.visibleRect)
                return try (rows.location..<NSMaxRange(rows)).map { i in
                    let row = try XCTUnwrap(outline.rowView(atRow: i, makeIfNecessary: false))
                    let cell = try XCTUnwrap(
                        row.subviews.flatMap(\.subviews).lazy.compactMap {
                            $0.nextResponder as? NSHostingController<TableCell>
                        }.first)
                    let height = outline.rect(ofRow: i).height
                    XCTAssertEqual(
                        cell.sizeThatFits(in: cell.view.frame.size).height, height, accuracy: 0.01,
                        "row \(i) at \(zoom) \(when)")
                    return height
                }
            }
            let before = try heights("as it opens")
            for folded in [true, false] {
                withAnimation(.snappy(duration: 0.25)) { host.rootView = table(folded: folded, zoom: zoom) }
                settle()
            }
            XCTAssertEqual(try heights("unfolded"), before)
            outline.scrollRowToVisible(outline.numberOfRows - 1)
            settle()
            _ = try heights("at the end")
        }
    }
}
