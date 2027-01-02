import Quartz
import SwiftUI
import XCTest

@testable import Conductor

/// A focused test run has no main window. Give a refusal after close a real window for its sheet.
@MainActor func showReportWindow() -> NSWindow {
    let front = NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: 500, height: 400), styleMask: .titled, backing: .buffered, defer: false)
    front.isReleasedWhenClosed = false
    front.makeKeyAndOrderFront(nil)
    return front
}

/// Fails every request to refused.atlassian.net.
private final class RefusedStub: StubProtocol {
    override class func canInit(with request: URLRequest) -> Bool { request.url?.host() == "refused.atlassian.net" }
    override func startLoading() {
        answer("{}", status: 500)
    }
}

/// The app, as a page's surroundings tell it, and what the page was drawn with each time.
@MainActor @Observable private final class AppState {
    var active = false
    @ObservationIgnored var drawn: [Bool] = []
}

private struct Reader: View {
    let app: AppState
    @Environment(\.appearsActive) private var active
    @Environment(\.controlActiveState) private var state

    var body: some View {
        let _ = app.drawn.append(active || state == .key)
        Color.clear
    }
}

/// A reader in the page's place in its window, under an app that turns active and inactive.
private struct Switched: View {
    let app: AppState
    let page: IssueWindowController.Page

    var body: some View {
        Reader(app: app).modifier(KeptPageAppearance(store: page.store))
            .environment(\.appearsActive, app.active)
            .environment(\.controlActiveState, app.active ? .key : .inactive)
    }
}

/// Counts a window's size changes, and ends a fight over its size before AppKit does, with a crash.
@MainActor private final class Resizes {
    var count = 0
    private nonisolated(unsafe) var token: (any NSObjectProtocol)?

    init(_ window: NSWindow) {
        window.setFrameAutosaveName("")  // the saved frames are the installed app's too
        token = NotificationCenter.default.addObserver(
            forName: NSWindow.didResizeNotification, object: window, queue: nil
        ) { [weak self, weak window] _ in
            MainActor.assumeIsolated {
                self?.count += 1
                if self?.count ?? 0 > 20 { window?.delegate = nil }
            }
        }
    }

    deinit { token.map(NotificationCenter.default.removeObserver) }
}

/// An issue window is kept once closed, its page and all: what happens in it out of sight.
@MainActor final class KeptWindowTests: XCTestCase {
    private var session: Session!
    private var state: AccountState!
    private var hint: Data?
    /// What a test of ages counts to: a minute either way is the same day.
    private let noon = Calendar.current.startOfDay(for: .now).addingTimeInterval(12 * 3600)

    override func setUp() async throws {
        session = Session(accounts: [])
        hint = UserDefaults.conductor.data(forKey: "lastIssueWindows")
        state = AccountState(account: Account(site: URL(string: "https://kept.invalid")!, email: "e", token: "t"))
        state.colorName = "blue"  // not dealt one, which is saved
        session.attach(state)
    }

    override func tearDown() async throws {
        ageClock = { .now }
        await closeQuickLook()
        for w in NSApp.windows where w.delegate is IssueWindowController && w.isVisible { w.close() }
        try await Task.sleep(for: .milliseconds(100))  // their bookkeeping
        UserDefaults.conductor.set(hint, forKey: "lastIssueWindows")
    }

    func testTextEditsPostponePreparingTheSpareWindow() {
        let editor = NSTextView()
        editor.insertText("a", replacementRange: NSRange(location: 0, length: 0))
        XCTAssertEqual(editor.string, "a")
        XCTAssertLessThan(IssueWindows.idleTime, 0.25)
    }

    /// An issue whose page was shown lately, as by the preview.
    private func shown(_ key: String, at date: Date = .now) async throws -> IssueTarget {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd'T'HH:mm:ss.SSSZ"
        let d = f.string(from: date)
        let json =
            #"{"id":"\#(key)","key":"\#(key)","fields":{"summary":"S","created":"\#(d)","updated":"\#(d)","status":{"id":"1","name":"To Do","statusCategory":{"key":"new","name":"To Do"}},"issuetype":{"id":"1","name":"Task"},"comment":{"comments":[{"id":"9","author":{"accountId":"a","displayName":"Someone"},"created":"\#(d)","updated":"\#(d)","body":{"type":"doc","version":1,"content":[{"type":"paragraph","content":[{"type":"text","text":"Hello"}]}]}}],"total":1}}}"#
        let target = IssueTarget(accountID: state.id, key: key)
        let issue = try state.client.decoder.decode(Issue.self, from: Data(json.utf8))
        let store = IssueDetailStore(
            seed: PageSeed(
                target: target, issue: issue, children: [], related: [:], editMeta: nil, transitions: [], sprints: []))
        let next = Task { await store.load(state, key: "QA-0") }  // leaving it keeps it among the recent pages
        await next.value
        XCTAssertNotNil(IssueDetailStore.recentSeed(target, writes: state.writes))
        return target
    }

    private func texts(_ v: NSView?) -> [String] {
        guard let v else { return [] }
        return ((v as? NSTextField).map { [$0.stringValue] } ?? []) + v.subviews.flatMap(texts)
    }

    /// What a SwiftUI view draws: its texts are in no view's hands.
    private func picture(_ v: NSView) throws -> Data {
        v.layoutSubtreeIfNeeded()
        let rep = try XCTUnwrap(v.bitmapImageRepForCachingDisplay(in: v.bounds))
        v.cacheDisplay(in: v.bounds, to: rep)
        return try XCTUnwrap(rep.tiffRepresentation)
    }

    func testBoardAndIssueWindowsSkipTheFadeDuringFocusTransfer() async throws {
        let board = BoardView(target: BoardTarget(accountID: state.id, projectKey: "QA")).environment(session)
        let window = NSWindow(contentViewController: NSHostingController(rootView: board))
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.layoutIfNeeded()
        XCTAssertEqual(window.animationBehavior, .none)

        let target = try await shown("QA-14")
        IssueWindows.open(target)
        await IssueWindows.opening?.value
        let issue = try XCTUnwrap(IssueWindows.window(for: target))
        XCTAssertEqual(issue.animationBehavior, .none)
    }

    /// CON-510: the comments follow their window from the start. The app that runs the tests is mostly not in front, and
    /// its windows never turn key.
    func testCommentsOfAWindowOpenedBehindAnotherAppAreGrey() async throws {
        let target = try await shown("QA-14")
        IssueWindows.open(target)
        await IssueWindows.opening?.value
        let window = try XCTUnwrap(IssueWindows.window(for: target))
        func rows(_ v: NSView) -> [CommentRowView] {
            [v as? CommentRowView].compactMap { $0 } + v.subviews.flatMap(rows)
        }
        let shown = rows(try XCTUnwrap(window.contentView)).filter { !$0.isHidden }
        XCTAssertEqual(shown.count, 1)
        XCTAssertEqual(shown.map(\.active), [window.isKeyWindow])
    }

    func testMovingBetweenPreviewsLeavesTheSpareAloneUntilNeeded() async throws {
        let first = try await shown("QA-1")
        let next = try await shown("QA-2")
        IssueWindows.open(first)
        let window = try XCTUnwrap(IssueWindows.window(for: first))
        await IssueWindows.opening?.value
        window.close()
        let spare = try XCTUnwrap(window.delegate as? IssueWindowController)

        IssueWindows.prepare(first)
        IssueWindows.prepare(next)
        defer { IssueWindows.prepare(nil) }
        try await Task.sleep(for: .milliseconds(1300))
        XCTAssertEqual(spare.page.target, first)
        XCTAssertFalse(window.isVisible)

        // Opening the selection explicitly never waits for the idle timer.
        IssueWindows.open(next)
        await IssueWindows.opening?.value
        XCTAssertTrue(IssueWindows.window(for: next) === window)
        XCTAssertEqual(spare.page.target, next)
        XCTAssertTrue(window.isVisible)
    }

    /// A page laid out ahead said "1 minute ago" however much later its window came up.
    func testAPageLaidOutAheadComesUpWithItsAgesAsOfNow() async throws {
        let (noon, made) = (noon, noon.addingTimeInterval(-90))
        ageClock = { noon }
        let target = try await shown("QA-1", at: made)
        let other = try await shown("QA-2")
        IssueWindows.open(other)
        let window = try XCTUnwrap(IssueWindows.window(for: other))
        await IssueWindows.opening?.value
        window.close()
        let c = try XCTUnwrap(window.delegate as? IssueWindowController)
        XCTAssertTrue(c.prepare(target))
        let store = c.page.store
        // The sidebar's Updated, beside the comment in the window itself.
        let sidebar = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 200, height: 24), styleMask: .borderless, backing: .buffered,
            defer: false)
        sidebar.isReleasedWhenClosed = false
        let updated = NSHostingView(rootView: AgeText(date: made, age: "", store: store))
        updated.sizingOptions = []  // or it gives the window its own size, and no two pictures compare
        sidebar.contentView = updated
        try await Task.sleep(for: .milliseconds(100))
        let (before, old) = (relativeTime(made), try picture(updated))
        XCTAssertTrue(texts(window.contentView).contains(before))
        ageClock = { noon.addingTimeInterval(60) }
        let now = relativeTime(made)
        XCTAssertNotEqual(now, before)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(texts(window.contentView).contains(before), "the closed page is as it was laid out")
        XCTAssertEqual(try picture(updated), old)

        IssueWindows.open(target)
        await IssueWindows.opening?.value
        XCTAssertTrue(IssueWindows.window(for: target) === window)
        XCTAssertTrue(c.page.store === store, "the page is the one laid out ahead, not a new one")
        XCTAssertTrue(texts(window.contentView).contains(now), "\(texts(window.contentView))")
        XCTAssertFalse(texts(window.contentView).contains(before))
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertNotEqual(try picture(updated), old)
    }

    /// Its alert hung from the closed window, which AppKit ordered back in, transparent; the next issue took it unread.
    func testAWriteRefusedAfterItsWindowClosedIsSaidOnTheWindowInFront() async throws {
        let target = try await shown("QA-1")
        IssueWindows.open(target)
        let window = try XCTUnwrap(IssueWindows.window(for: target))
        await IssueWindows.opening?.value
        let store = try XCTUnwrap(window.delegate as? IssueWindowController).page.store
        let write = store.perform(state, key: target.key, refresh: {}) { _ in
            try await Task.sleep(for: .milliseconds(200))
            throw URLError(.badServerResponse)
        }
        window.close()
        let front = showReportWindow()
        defer { front.close() }
        let ok = await write.value
        XCTAssertFalse(ok)
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertFalse(window.isVisible)
        XCTAssertNil(window.attachedSheet)
        XCTAssertNil(store.error)
        let sheet = try XCTUnwrap(front.attachedSheet)
        XCTAssertTrue(front.isVisible && front.alphaValue == 1)
        XCTAssertTrue(
            texts(sheet.contentView).contains { $0.hasPrefix("\u{2068}QA-1\u{2069} — ") }, "\(texts(sheet.contentView))"
        )
        front.endSheet(sheet)
    }

    /// A page being read as its window closes: nobody waits for it.
    func testALoadThatFailsInAClosedWindowSaysNothing() async throws {
        URLProtocol.registerClass(RefusedStub.self)
        defer { URLProtocol.unregisterClass(RefusedStub.self) }
        let target = try await shown("QA-1")
        let refused = AccountState(
            account: Account(site: URL(string: "https://refused.atlassian.net")!, email: "e", token: "t"))
        for closed in [false, true] {
            let store = IssueDetailStore(seed: IssueDetailStore.recentSeed(target, writes: state.writes))
            store.paused = closed
            await store.load(refused, key: target.key)
            XCTAssertEqual(store.error == nil, closed)
        }
    }

    /// A window left open went on saying "1 minute ago" when it was come back to an hour later.
    func testAWindowComeBackToSaysItsAgesAsOfNow() async throws {
        let (noon, made) = (noon, noon.addingTimeInterval(-90))
        ageClock = { noon }
        let target = try await shown("QA-1", at: made)
        IssueWindows.open(target)
        let window = try XCTUnwrap(IssueWindows.window(for: target))
        await IssueWindows.opening?.value
        let before = relativeTime(made)
        XCTAssertTrue(texts(window.contentView).contains(before))
        ageClock = { noon.addingTimeInterval(60) }
        let now = relativeTime(made)
        XCTAssertNotEqual(now, before)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(texts(window.contentView).contains(before))
        NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: window)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertTrue(texts(window.contentView).contains(now), "\(texts(window.contentView))")
    }

    /// An attachment still coming down when its window closed opened its preview over whatever was in front.
    func testAPreviewThatLandsAfterItsWindowClosedStaysAway() async throws {
        let file = URL.temporaryDirectory.appending(path: "\(UUID().uuidString).txt")
        try Data("text".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let target = try await shown("QA-1")
        IssueWindows.open(target)
        let window = try XCTUnwrap(IssueWindows.window(for: target))
        await IssueWindows.opening?.value
        let store = try XCTUnwrap(window.delegate as? IssueWindowController).page.store
        window.close()
        store.previewURL = file
        try await Task.sleep(for: .seconds(1))
        let panel = QLPreviewPanel.sharedPreviewPanelExists() && QLPreviewPanel.shared().isVisible
        XCTAssertFalse(window.isVisible)
        XCTAssertFalse(panel)
    }

    /// CON-507: in a window used again, a file stayed set as its Quick Look closed, and a second click did nothing.
    func testAFileOpensAgainInAWindowUsedAgain() async throws {
        let folder = DiskCache.previewFolder(state.account)
        let file = folder.appending(path: "7/a.txt")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("text".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: folder) }
        let attachment = Attachment(
            id: "7", filename: "a.txt", mimeType: "text/plain", size: 4,
            content: state.account.site.appending(path: "7"), thumbnail: nil, created: .now, author: nil)
        let first = try await shown("QA-1")
        let second = try await shown("QA-2")
        IssueWindows.open(first)
        let window = try XCTUnwrap(IssueWindows.window(for: first))
        await IssueWindows.opening?.value
        window.close()
        IssueWindows.open(second)
        await IssueWindows.opening?.value
        XCTAssertTrue(IssueWindows.window(for: second) === window)
        let store = try XCTUnwrap(window.delegate as? IssueWindowController).page.store
        func thread(_ v: NSView?) -> CommentThreadView? {
            v as? CommentThreadView ?? v?.subviews.lazy.compactMap { thread($0) }.first
        }
        await waitFor("no thread") { thread(window.contentView) != nil }
        let open = { QLPreviewPanel.sharedPreviewPanelExists() && QLPreviewPanel.shared().isVisible }
        for _ in 1...2 {
            try XCTUnwrap(thread(window.contentView)).onPreview(attachment)
            await waitFor("not open") { store.previewURL != nil && open() }
            await closeQuickLook()
            await waitFor("still set") { store.previewURL == nil }
        }
    }

    /// The Issue menu kept what the page could do as its window became key: nothing, for a page still loading then.
    func testTheMenuBarFollowsThePageOfTheKeyIssueWindow() async throws {
        let target = try await shown("QA-1")
        IssueWindows.open(target)
        let window = try XCTUnwrap(IssueWindows.window(for: target))
        await IssueWindows.opening?.value
        NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: window)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(session.keyIssue?.actions?.target, target)
        XCTAssertEqual(session.keyIssue?.actions?.watching, false)
        session.announce([target], change: { $0.fields.watches = Watches(watchCount: 1, isWatching: true) })
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(session.keyIssue?.actions?.watching, true)
        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window)
        XCTAssertNil(session.keyIssue)
    }

    /// CON-659: closed low on the screen, or saved shorter than its page's least height, a window was fitted lower than
    /// layout allows, and every issue window after it crashed the app.
    func testAWindowClosedTooLowOrTooShortIsCorrectedOnce() async throws {
        let target = try await shown("QA-1")
        IssueWindows.open(target)
        await IssueWindows.opening?.value
        let window = try XCTUnwrap(IssueWindows.window(for: target))
        let (controller, resizes) = (window.delegate, Resizes(window))
        let visible = try XCTUnwrap(window.screen).visibleFrame
        for toolbar in [true, false] {
            for (top, height) in [(300, 820), (-100, 820), (531, 531), (508, 508), (700, 200)] as [(CGFloat, CGFloat)] {
                window.close()
                window.toolbar?.isVisible = toolbar
                window.setFrame(
                    CGRect(x: visible.minX, y: visible.minY + top - height, width: 800, height: height), display: false)
                resizes.count = 0
                IssueWindows.open(target)
                await IssueWindows.opening?.value
                try await Task.sleep(for: .milliseconds(50))
                let label = "\(height) tall, its top \(top) above the Dock, toolbar \(toolbar): \(window.frame)"
                XCTAssertLessThanOrEqual(resizes.count, 2, label)
                XCTAssertTrue(visible.contains(window.frame), label)
                XCTAssertGreaterThanOrEqual(window.contentLayoutRect.height, 480, label)
                window.delegate = controller
            }
        }
    }

    /// CON-659: the same frame, given back by AppKit at launch, and in tabs, whose bar asks for more height.
    func testAWindowRestoredTooShortIsCorrectedOnceAlsoInTabs() async throws {
        session = Session(accounts: [state.account])
        session.attach(state)
        let first = try await shown("QA-1")
        let second = try await shown("QA-2")
        let coder = NSKeyedArchiver(requiringSecureCoding: true)
        coder.encode(try JSONEncoder().encode(first) as NSData, forKey: "issue")
        var restored: NSWindow?
        IssueWindowController.restoreWindow(
            withIdentifier: NSUserInterfaceItemIdentifier("issue-AppWindow-1"),
            state: try NSKeyedUnarchiver(forReadingFrom: coder.encodedData)
        ) { window, _ in restored = window }
        let window = try XCTUnwrap(restored)
        let resizes = Resizes(window)
        let visible = try XCTUnwrap(NSScreen.main).visibleFrame
        let short = CGRect(x: visible.minX, y: visible.minY, width: 800, height: 490)
        window.setFrame(short, display: false)
        window.orderFront(nil)
        await waitFor("still out of sight") { window.alphaValue == 1 }
        XCTAssertLessThan(resizes.count, 10)
        XCTAssertTrue(visible.contains(window.frame), "\(window.frame)")
        XCTAssertGreaterThanOrEqual(window.contentLayoutRect.height, 480)

        IssueWindows.open(second)
        await IssueWindows.opening?.value
        let tab = try XCTUnwrap(IssueWindows.window(for: second))
        let tabResizes = Resizes(tab)
        window.addTabbedWindow(tab, ordered: .above)
        try await Task.sleep(for: .milliseconds(200))
        (resizes.count, tabResizes.count) = (0, 0)
        tab.setFrame(short, display: true)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertLessThanOrEqual(resizes.count, 2)
        XCTAssertLessThanOrEqual(tabResizes.count, 2)
        XCTAssertTrue(visible.contains(tab.frame), "\(tab.frame)")
        XCTAssertGreaterThanOrEqual(tab.contentLayoutRect.height, 480)
    }

    func testOnlyTheLastClosedWindowIsKept() async throws {
        let a = try await shown("QA-1")
        let b = try await shown("QA-2")
        let c = try await shown("QA-3")
        for target in [a, b, c] {
            IssueWindows.open(target)
            await IssueWindows.opening?.value
        }
        let first = try XCTUnwrap(IssueWindows.window(for: a))
        let second = try XCTUnwrap(IssueWindows.window(for: b))
        let third = try XCTUnwrap(IssueWindows.window(for: c))
        first.close()
        second.close()
        IssueWindows.open(a)
        await IssueWindows.opening?.value
        XCTAssertTrue(IssueWindows.window(for: a) === second)
        XCTAssertTrue(IssueWindows.window(for: c) === third)
        XCTAssertNil(IssueWindows.window(for: b))
    }

    /// CON-350: a closed window's page was drawn again for every switch to the app and away from it.
    func testAClosedWindowsPageDoesNotFollowTheApp() async throws {
        let target = try await shown("QA-1")
        IssueWindows.open(target)
        let window = try XCTUnwrap(IssueWindows.window(for: target))
        await IssueWindows.opening?.value
        let page = try XCTUnwrap(window.delegate as? IssueWindowController).page
        let app = AppState()
        let host = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 50, height: 50), styleMask: .borderless, backing: .buffered,
            defer: false)
        host.isReleasedWhenClosed = false
        defer { host.close() }
        host.contentView = NSHostingView(rootView: Switched(app: app, page: page))
        func switched() async throws -> [Bool] {
            host.contentView?.layoutSubtreeIfNeeded()
            app.drawn = []
            for on in [true, false] {
                app.active = on
                try await Task.sleep(for: .milliseconds(50))
                host.contentView?.layoutSubtreeIfNeeded()
            }
            return app.drawn
        }
        XCTAssertFalse(page.store.paused)
        let open = try await switched()
        XCTAssertEqual(open, [true, false], "an open window's page follows the app")

        window.close()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertTrue(page.store.paused)
        let closed = try await switched()
        XCTAssertEqual(closed, [], "a closed window's page was drawn again")

        IssueWindows.open(target)
        await IssueWindows.opening?.value
        XCTAssertFalse(page.store.paused)
        let reopened = try await switched()
        XCTAssertEqual(reopened, [true, false], "a reused window must follow app activation immediately")
    }
}
