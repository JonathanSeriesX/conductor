import SwiftUI
import Synchronization
import XCTest

@testable import Conductor

/// picker.atlassian.net: a search for QA-1 finds QA-10 first, a sign-in never gets its answer.
private final class PickerStub: StubProtocol {
    static let signingIn = Mutex(false)
    override class func canInit(with request: URLRequest) -> Bool { request.url?.host() == "picker.atlassian.net" }
    override func startLoading() {
        switch request.url!.lastPathComponent {
        case "picker" where request.url!.query()!.contains("query=QA-17"): answer(#"{"sections":[]}"#)
        case "picker": answer(#"{"sections":[{"issues":[{"key":"QA-10"},{"key":"QA-1"}]}]}"#)
        case "myself": Self.signingIn.withLock { $0 = true }
        default: answer("{}", status: 403)
        }
    }
}

/// watchers.atlassian.net: who watches each issue, or why Jira does not say.
private final class WatchersStub: StubProtocol {
    override class func canInit(with request: URLRequest) -> Bool { request.url?.host() == "watchers.atlassian.net" }
    override func startLoading() {
        switch request.url!.deletingLastPathComponent().lastPathComponent {
        case "QA-1": answer(#"{"watchers":[{"accountId":"1","displayName":"Ann"}]}"#)
        case "QA-2": answer(#"{"watchers":[]}"#)
        case "QA-3": answer(#"{"errorMessages":["You may not view watchers."]}"#, status: 403)
        default: client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
        }
    }
}

/// SwiftUI tells what its views are to VoiceOver only while an assistive app is about, which sets this attribute. Its
/// selector, declared here because AppKit's own is deprecated.
@objc private protocol Assisted {
    @objc(accessibilitySetValue:forAttribute:) func assist(_ on: NSNumber, _ attribute: String)
}

/// A view in a window of its own, off the screen, as VoiceOver finds it.
@MainActor final class SpokenWindow {
    let window: NSWindow

    init(_ view: some View) {
        window = NSWindow(contentViewController: NSHostingController(rootView: view))
        window.isReleasedWhenClosed = false
        window.layoutIfNeeded()
        assist(true)
    }

    func close() {
        assist(false)
        window.close()
    }

    private func assist(_ on: Bool) { (NSApp as AnyObject).assist?(on as NSNumber, "AXEnhancedUserInterface") }

    private var views: [NSView] {
        func all(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(all) }
        return all(window.contentView!)
    }

    /// What VoiceOver walks through, toolbar and all.
    private var elements: [AnyObject] {
        func all(_ e: AnyObject) -> [AnyObject] {
            [e] + (e.accessibilityChildren?() ?? []).flatMap { all($0 as AnyObject) }
        }
        return all(window)
    }

    func element(_ name: String) -> AnyObject? { elements.first { $0.accessibilityLabel?() == name } }

    /// Every text the window reads out.
    var texts: [String] {
        elements.filter { $0.accessibilityRole?() == .staticText }.compactMap(value)
    }

    /// The name of what has the keyboard.
    var focused: String? { elements.last { $0.isAccessibilityFocused?() == true }?.accessibilityLabel?() }

    func value(_ element: AnyObject) -> String? {
        let value: (() -> Any?)? = element.accessibilityValue
        return value?() as? String
    }

    /// A spinner turns in it.
    var isBusy: Bool { views.contains { $0 is NSProgressIndicator } }

    /// What the window's last text field shows.
    var typed: String? { views.compactMap { $0 as? NSTextField }.last { $0.isEditable }?.stringValue }

    /// Types into the window's last text field.
    func type(_ text: String) throws {
        let field = try XCTUnwrap(views.compactMap { $0 as? NSTextField }.last { $0.isEditable })
        XCTAssertTrue(window.makeFirstResponder(field))
        let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
        editor.insertText(text, replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
    }
}

@MainActor final class AccessibilityTests: XCTestCase {
    private var said: [String] = []
    private var sink: ((String) -> Void)?

    override func setUp() async throws {
        sink = Speech.sink
        Speech.sink = { [unowned self] in said.append($0) }
        URLProtocol.registerClass(PickerStub.self)
    }

    override func tearDown() async throws {
        if let sink { Speech.sink = sink }
        URLProtocol.unregisterClass(PickerStub.self)
    }

    private struct Refusal: LocalizedError {
        var errorDescription: String? { "Field 'priority' cannot be set." }
    }

    private func task(_ n: Int = 14) throws -> Issue {
        let json = #"""
            {"id":"\#(n)","key":"QA-\#(n)","fields":{"summary":"Keyboard test",
            "status":{"id":"1","name":"To Do","statusCategory":{"key":"new","name":"To Do"}},
            "issuetype":{"id":"1","name":"Task"},"priority":{"id":"3","name":"Medium"}}}
            """#
        return try JSONDecoder().decode(Issue.self, from: Data(json.utf8))
    }

    func testARowReadsAsOneSentenceWithStatusAssigneePriorityTypeAndAccount() throws {
        var issue = try task()
        XCTAssertEqual(
            issue.spokenLabel(site: "Personal"),
            "QA-14, Keyboard test, To Do, \(String(localized: "Unassigned")), Medium, Task, Personal")
        issue.fields.assignee = try JSONDecoder().decode(
            JiraUser.self, from: Data(#"{"accountId":"1","displayName":"QA Author"}"#.utf8))
        issue.fields.priority = nil
        XCTAssertEqual(issue.spokenLabel(), "QA-14, Keyboard test, To Do, QA Author, Task")
    }

    func testVoiceOverActionsFollowTheIssueWhenTheRowIsReused() throws {
        let session = Session(accounts: [])
        let state = AccountState(account: Account(site: URL(string: "https://qa.invalid")!, email: "e", token: "t"))
        let parent = ListRow(issue: try task(), state: state)
        let child = ListRow(issue: try task(15), state: state)
        let row = IssueTableRow()
        var toggles = 0
        func show(_ task: ListRow, expanded: Bool = false, children: [ListRow] = []) {
            let view = ListRowView(
                d: DisplayRow(row: task, children: children), site: false, sort: .init(), selected: false,
                emphasized: false, above: false, below: false, expanded: expanded, pending: false, stale: false,
                tips: false, toggle: children.isEmpty ? nil : { toggles += 1 })
            row.show(TableCell(content: .issue(view), separator: false, session: session), id: task.id)
        }
        show(parent, children: [child])
        let actions = row.accessibilityActionNames()
        XCTAssertEqual(actions.count, 4)
        XCTAssertTrue(actions.contains(.press) && actions.contains(.showMenu))
        let fold = try XCTUnwrap(
            actions.first { row.accessibilityActionDescription($0) == String(localized: "Show subtasks") })
        row.accessibilityPerformAction(fold)
        XCTAssertEqual(toggles, 1)
        show(parent, expanded: true, children: [child])
        XCTAssertEqual(row.accessibilityActionDescription(fold), String(localized: "Hide subtasks"))
        show(child)
        let plain = row.accessibilityActionNames()
        XCTAssertEqual(plain.count, 3)
        XCTAssertTrue(plain.contains { row.accessibilityActionDescription($0) == String(localized: "Copy Key") })
        XCTAssertFalse(plain.contains(fold))
        row.show(TableCell(content: .caption, separator: false, session: session), id: "caption")
        XCTAssertTrue(row.accessibilityActionNames().isEmpty)
    }

    func testAConfirmedWriteSaysWhatItDid() {
        Speech.save.confirmed("QA-14")
        Speech.comment.confirmed("QA-14")
        Speech.transition("Done").confirmed("QA-14, QA-15")
        Speech.refreshed(3)
        XCTAssertEqual(
            said,
            [
                String(localized: "\("QA-14") saved"), String(localized: "Comment sent on \("QA-14")"),
                String(localized: "\("QA-14, QA-15") moved to \("Done")"),
                String(localized: "Refreshed. \(issues(3))"),
            ])
        XCTAssertTrue(said[0].contains("QA-14") && said[2].contains("Done"), "\(said)")
    }

    func testARefusedWriteSaysTheIssueAndJirasReasonAndACancelledOneNothing() {
        let writes = OutgoingWrites()
        writes.refused(["QA-14"], Refusal(), owner: nil)
        writes.refused(["QA-15"], CancellationError(), owner: nil)
        writes.refused(["QA-16"], URLError(.cancelled), owner: nil)
        XCTAssertEqual(said, ["QA-14 — Field 'priority' cannot be set."])
    }

    // MARK: The parent picker and the sign-in card (CON-497)

    private let picker = AccountState(
        account: Account(site: URL(string: "https://picker.atlassian.net")!, email: "e@x.com", token: "t"))

    /// Jira may list QA-10 before QA-1: Set takes the key typed, as ↩ does.
    func testTheParentPickersButtonTakesTheTypedKey() async throws {
        var saved: [String?] = []
        let parent = SpokenWindow(
            ParentPicker(current: nil, jql: "project = QA") { saved.append($0) }.environment(\.jira, picker))
        defer { parent.close() }
        try parent.type("QA-1")
        await waitFor { parent.element("Set")?.isAccessibilityEnabled?() == true }
        XCTAssertEqual(parent.element("Set")?.accessibilityPerformPress?(), true)
        XCTAssertEqual(saved, ["QA-1"])
    }

    /// The field went on showing the whole link when its key found nothing, as an issue that cannot be a parent (CON-529).
    func testAPastedLinkReadsAsItsKeyWhateverItFinds() async throws {
        let parent = SpokenWindow(ParentPicker(current: nil, jql: "project = QA") { _ in }.environment(\.jira, picker))
        let link = SpokenWindow(LinkIssueView(key: "QA-2", types: []) { _, _, _ in }.environment(\.jira, picker))
        for window in [parent, link] {
            defer { window.close() }
            try window.type("https://picker.atlassian.net/browse/QA-17")
            await waitFor("the link stays") { window.typed == "QA-17" }
        }
    }

    /// The same link pasted again searches again.
    func testALinkPastedOverItsOwnKeyFindsTheIssueAgain() async throws {
        let parent = SpokenWindow(ParentPicker(current: nil, jql: "project = QA") { _ in }.environment(\.jira, picker))
        defer { parent.close() }
        for _ in 1...2 {
            try parent.type("https://picker.atlassian.net/browse/QA-1")
            await waitFor { parent.typed == "QA-1" && parent.element("Set")?.isAccessibilityEnabled?() == true }
        }
    }

    /// Offline, or where Jira refuses, the popover said that nobody watches the issue (CON-549).
    func testAWatchersListThatFailedSaysWhyAndAnEmptyOneNothing() async {
        URLProtocol.registerClass(WatchersStub.self)
        defer { URLProtocol.unregisterClass(WatchersStub.self) }
        let state = AccountState(
            account: Account(site: URL(string: "https://watchers.atlassian.net")!, email: "e@x.com", token: "t"))
        let title = String(localized: "Watchers")
        for (key, said) in [
            ("QA-1", [title, "Ann"]), ("QA-2", [title]), ("QA-3", [title, "You may not view watchers."]),
            ("QA-4", [title, URLError(.notConnectedToInternet).localizedDescription]),
        ] {
            let list = SpokenWindow(WatchersView(key: key) { Button("Watch") {} }.environment(\.jira, state))
            defer { list.close() }
            await waitFor("\(key): \(list.texts)") { list.texts == said && !list.isBusy }
        }
    }

    func testTheSignInButtonKeepsItsNameWhileBusy() async throws {
        let card = SpokenWindow(
            LoginView(isSheet: true, updating: picker.account).environment(Session(accounts: [])))
        defer { card.close() }
        try card.type("token")
        await waitFor { card.element("Update")?.isAccessibilityEnabled?() == true }
        XCTAssertEqual(card.element("Update")?.accessibilityPerformPress?(), true)
        await waitFor { PickerStub.signingIn.withLock { $0 } }
        await waitFor("the busy button has no name") { card.element("Update")?.isAccessibilityEnabled?() == false }
    }

    /// The ⓧ after the filter chips read as its symbol's own name, "Close" (CON-506).
    func testTheButtonThatClearsTheFiltersSaysSo() async {
        struct Filtered: View {
            @FocusState var sidebar: Bool
            var body: some View {
                IssueListView(
                    filters: .constant(ListFilters(reporter: .me, updated: .today)), selection: .constant([]),
                    titleWidth: .constant(0), store: IssueListStore(), sidebarFocused: $sidebar)
            }
        }
        let list = SpokenWindow(Filtered().frame(width: 700, height: 400).environment(Session(accounts: [])))
        defer { list.close() }
        await waitFor("no button to clear the filters") { list.element("Clear filters") != nil }
        XCTAssertEqual(list.element("Clear filters")?.accessibilityRole?(), .button)
    }

    /// CON-445. Off, a site's own animation goes through untouched and a scroll glides; on, both are there at once.
    func testReduceMotionTakesTheTravelOutAndOffChangesNothing() throws {
        try XCTSkipIf(NSWorkspace.shared.accessibilityDisplayShouldReduceMotion, "this Mac has Reduce Motion on")
        let was = Motion.forced
        defer { Motion.forced = was }
        let window = NSWindow(
            contentRect: NSRect(x: -30_000, y: -30_000, width: 200, height: 400), styleMask: [.borderless],
            backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        func landsAtOnce() -> Bool {
            let sv = NSScrollView(frame: NSRect(x: 0, y: 0, width: 200, height: 400))
            sv.documentView = NSHostingView(rootView: Color.clear.frame(width: 200, height: 2000))
            sv.documentView?.frame = NSRect(x: 0, y: 0, width: 200, height: 2000)
            window.contentView = sv
            window.orderFrontRegardless()
            sv.glide(to: 300)
            return sv.contentView.bounds.minY == 300
        }
        for animation in [.default, .smooth(duration: 0.35), .snappy(duration: 0.25)] as [Animation] {
            Motion.forced = false
            XCTAssertEqual(Motion.animation(animation), animation)
            Motion.forced = true
            XCTAssertNil(Motion.animation(animation))
        }
        XCTAssertTrue(landsAtOnce())
        Motion.forced = false
        XCTAssertFalse(landsAtOnce())
    }
}
