import SwiftUI
import XCTest

@testable import Conductor

/// An account dragged over a window, as AppKit tells its destination of one.
private final class AccountDrag: NSObject, NSDraggingInfo {
    let draggingDestinationWindow: NSWindow?
    let draggingPasteboard = NSPasteboard.withUniqueName()
    let draggingLocation: NSPoint
    let draggingSourceOperationMask = NSDragOperation.move
    let draggingSource: Any? = nil
    let draggingSequenceNumber = 1
    let draggedImage: NSImage? = nil
    var draggedImageLocation: NSPoint { draggingLocation }
    var draggingFormation = NSDraggingFormation.default
    var animatesToDestination = false
    var numberOfValidItemsForDrop = 1
    let springLoadingHighlight = NSSpringLoadingHighlight.none

    @MainActor init(_ id: UUID, at point: NSPoint, over window: NSWindow) {
        (draggingLocation, draggingDestinationWindow) = (point, window)
        super.init()
        draggingPasteboard.clearContents()
        draggingPasteboard.setString(id.uuidString, forType: .init("org.evgenii.conductor.account"))
    }
    func slideDraggedImage(to screenPoint: NSPoint) {}
    func resetSpringLoading() {}
    func enumerateDraggingItems(
        options: NSDraggingItemEnumerationOptions, for view: NSView?, classes: [AnyClass],
        searchOptions: [NSPasteboard.ReadingOptionKey: Any],
        using block: @escaping (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void
    ) {}
}

final class ScrollTests: XCTestCase {
    /// CON-509. The line of a dragged account sat the toolbar's height under the gap it stood for: the headers' frames
    /// were the window's, the line's the list's. At any zoom, and with the sidebar scrolled.
    @MainActor func testADraggedAccountsLineSitsInTheGapAboveAHeader() throws {
        struct Sidebar: View {
            let zoom: CGFloat
            @FocusState var focused: Bool
            var body: some View {
                NavigationSplitView {
                    SidebarView(filters: .constant(ListFilters()), focused: $focused).interfaceZoom(zoom)
                        .navigationSplitViewColumnWidth(300)
                } detail: {
                    Text("issues").toolbar { Button("New") {} }
                }
            }
        }
        let session = Session(accounts: [])
        for n in 1...3 {
            let site = try XCTUnwrap(URL(string: "https://drag-\(n).invalid"))
            session.attach(AccountState(account: Account(site: site, email: "e", token: "t")))
        }
        for (zoom, scrolled) in [(1, 0), (1, 60), (1.5, 0), (1.5, 60)] as [(CGFloat, CGFloat)] {
            let host = NSHostingView(rootView: Sidebar(zoom: zoom).environment(session))
            host.sceneBridgingOptions = .all
            let window = NSWindow(
                contentRect: NSRect(x: -30_000, y: -30_000, width: 1000, height: 500 * zoom),
                styleMask: [.titled, .fullSizeContentView], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.orderFrontRegardless()
            defer { window.close() }
            func settle() {
                host.layoutSubtreeIfNeeded()
                RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.3))
            }
            settle()
            let table = try XCTUnwrap(firstTable(in: host))
            let clip = try XCTUnwrap(table.enclosingScrollView?.contentView)
            clip.scroll(to: NSPoint(x: 0, y: clip.bounds.minY + scrolled))
            settle()
            // All Accounts, then the accounts in order: the second one's header.
            let headers = (0..<table.numberOfRows).filter {
                table.rowView(atRow: $0, makeIfNecessary: false)?.isGroupRowStyle == true
            }
            XCTAssertGreaterThan(headers.count, 2)
            let header = try XCTUnwrap(headers.dropFirst(2).first)
            let top = { window.frame.height - table.convert(table.rect(ofRow: header), to: nil).maxY }
            func views(_ v: NSView) -> [NSView] { [v] + v.subviews.flatMap(views) }
            let sidebar = try XCTUnwrap(
                views(host).first { "\(type(of: $0))" == "_PlatformDraggingDestinationView" })
            let drag = AccountDrag(
                session.states[2].id, at: NSPoint(x: 100, y: window.frame.height - top()), over: window)
            XCTAssertEqual(sidebar.draggingEntered(drag), .move)
            settle()
            XCTAssertEqual(sidebar.draggingUpdated(drag), .move)
            settle()
            // The line: a thin band of one opaque colour from side to side.
            let picture = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: picture)
            let pixels = CGFloat(picture.pixelsHigh) / host.bounds.height
            let colors = (0..<picture.pixelsHigh).map { y -> NSColor? in
                guard let c = picture.colorAt(x: Int(60 * pixels), y: y), c.alphaComponent == 1 else { return nil }
                return (61...270).allSatisfy { picture.colorAt(x: Int(CGFloat($0) * pixels), y: y) == c } ? c : nil
            }
            var bands: [Range<Int>] = []
            for y in colors.indices where colors[y] != nil {
                if let last = bands.last, last.upperBound == y, colors[y] == colors[y - 1] {
                    bands[bands.count - 1] = last.lowerBound..<(y + 1)
                } else {
                    bands.append(y..<(y + 1))
                }
            }
            let lines = bands.filter { CGFloat($0.count) <= 4 * pixels * zoom && $0.lowerBound > Int(60 * pixels) }
            XCTAssertEqual(lines.count, 1, "zoom \(zoom), scrolled \(scrolled): \(lines)")
            let line = try XCTUnwrap(lines.first)
            let above = top() - CGFloat(line.lowerBound + line.upperBound) / 2 / pixels
            XCTAssertTrue((0...(10 * zoom)).contains(above), "zoom \(zoom), scrolled \(scrolled): \(above)")
            sidebar.draggingExited(drag)
        }
    }

    /// While ↓ is held the page still shows the issue the hold began on: a key for the page must never reach it, or I
    /// assigned that issue, not the row reached (CON-335).
    @MainActor func testKeysForThePageAreUsedUpWhileAnArrowIsHeld() throws {
        func travel(_ code: UInt16, repeats: Bool = false) throws -> IssueListStore.Travel? {
            IssueListStore.keyWhileTravelling(
                try XCTUnwrap(
                    NSEvent.keyEvent(
                        with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
                        characters: "", charactersIgnoringModifiers: "", isARepeat: repeats, keyCode: code)))
        }
        XCTAssertNil(try travel(125, repeats: true), "the held arrow itself goes on")
        XCTAssertNil(try travel(126, repeats: true))
        XCTAssertEqual(try travel(126), .again, "the other arrow steps from the row reached")
        for code: UInt16 in [36, 76, 49, 123, 124] { XCTAssertEqual(try travel(code), .again) }
        XCTAssertEqual(try travel(53), .escape)
        // I, W, M, E, A, L, C, /, V, and one of them held down in turn.
        for code: UInt16 in [34, 13, 46, 14, 0, 37, 8, 44, 9] { XCTAssertEqual(try travel(code), .usedUp) }
        XCTAssertEqual(try travel(34, repeats: true), .usedUp)
    }

    /// Pressed as the arrow is let go, I waits until the page has the actions of the issue selected (CON-335).
    @MainActor func testALetterWaitsForThePageOfTheSelectedIssue() throws {
        let account = UUID()
        let (before, reached) = (
            IssueTarget(accountID: account, key: "QA-1"), IssueTarget(accountID: account, key: "QA-9")
        )
        func waits(
            _ key: String, shown: IssueTarget?, selected: IssueTarget?, _ flags: NSEvent.ModifierFlags = []
        ) throws -> Bool {
            let e = try XCTUnwrap(
                NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil,
                    characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: 0))
            return Shortcuts.waits(e, shown: shown, selected: selected)
        }
        for key in ["i", "w", "m", "e", "a", "l"] {
            XCTAssertTrue(try waits(key, shown: before, selected: reached))
            XCTAssertTrue(try waits(key, shown: nil, selected: reached), "a page not loaded yet has no actions")
            XCTAssertFalse(try waits(key, shown: reached, selected: reached))
            XCTAssertFalse(try waits(key, shown: nil, selected: nil), "nothing to wait for")
        }
        XCTAssertFalse(try waits("c", shown: before, selected: reached), "a new issue is no page's")
        XCTAssertFalse(try waits("i", shown: before, selected: reached, .command))
    }

    /// The keyboard goes to the issue list even when another list (macOS 15's sidebar) comes first in the window
    /// (CON-357); a window with no issue list keeps the first table.
    @MainActor func testTheIssueListIsFoundBehindTheSidebarsList() {
        let window = NSView()
        let sidebar = NSView()
        let content = NSView()
        let sidebarList = NSOutlineView()
        let issues = IssueOutline()
        sidebar.addSubview(sidebarList)
        content.addSubview(issues)
        window.addSubview(sidebar)
        XCTAssertTrue(firstTable(in: window) === sidebarList)
        window.addSubview(content)
        XCTAssertTrue(firstTable(in: window) === issues)
        XCTAssertNil(firstTable(in: NSView()))
    }

    /// A description follows the title that wraps above it only for a reader inside it. Right to left, SwiftUI gives a
    /// new page's text its width before its place, and the page opened that far down (CON-511).
    @MainActor func testADescriptionMovedByThePageTakesAlongOnlyItsReader() throws {
        final class Page: NSView { override var isFlipped: Bool { true } }
        let window = NSWindow(
            contentRect: NSRect(x: -30000, y: -30000, width: 400, height: 300), styleMask: .borderless,
            backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        let page = Page(frame: NSRect(x: 0, y: 0, width: 400, height: 1000))
        scroll.documentView = page
        window.contentView = scroll
        let text = DescriptionTextView()
        text.target = IssueTarget(accountID: UUID(), key: "QA-16")
        text.frame = NSRect(x: 0, y: 0, width: 300, height: 600)
        page.addSubview(text)
        text.setFrameOrigin(NSPoint(x: 50, y: 138))
        XCTAssertEqual(scroll.contentView.bounds.minY, 0)
        scroll.contentView.scroll(to: NSPoint(x: 0, y: 200))
        text.setFrameOrigin(NSPoint(x: 50, y: 160))
        XCTAssertEqual(scroll.contentView.bounds.minY, 222)
    }

    @MainActor func testLargeSidebarRowsWrapLongProjectNames() throws {
        let session = Session(accounts: [])
        let account = Account(site: try XCTUnwrap(URL(string: "https://sidebar.invalid")), email: "e", token: "t")
        let state = AccountState(account: account)
        state.projects = [
            Project(id: "1", key: "ONE", name: "One", projectTypeKey: nil, avatarUrls: nil, favourite: true),
            Project(
                id: "2", key: "QA", name: "A project with a long name", projectTypeKey: nil, avatarUrls: nil,
                favourite: true),
        ]
        state.starred = ["ONE", "QA"]
        session.attach(state)
        var filters = ListFilters()
        filters.account = state.id
        filters.project = "QA"
        struct Sidebar: View {
            let filters: ListFilters
            @FocusState var focused: Bool
            var body: some View { SidebarView(filters: .constant(filters), focused: $focused) }
        }
        let window = NSWindow(
            contentRect: NSRect(x: -30000, y: -30000, width: 200, height: 700),
            styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        for size in [SidebarRowSize.small, .medium, .large] {
            let host = NSHostingView(
                rootView: Sidebar(filters: filters).environment(session).environment(\.sidebarRowSize, size))
            window.contentView = host
            window.orderFrontRegardless()
            host.layoutSubtreeIfNeeded()
            let table = try XCTUnwrap(firstTable(in: host))
            let row = table.selectedRow
            guard row > 0 else { return XCTFail("Expected the long project after the short one") }
            let long = table.rect(ofRow: row).height
            let short = table.rect(ofRow: row - 1).height
            XCTAssertEqual(long > short, size == .large)
            // The short project and All Projects must match AppKit's offscreen estimate (CON-472).
            XCTAssertEqual(short, table.rowHeight)
            XCTAssertEqual(table.rect(ofRow: row + 1).height, table.rowHeight)
        }
    }

    @MainActor func testArrowsVisitSidebarAndEnterListWithVisibleSelection() throws {
        let previous = IssueWindows.session
        defer { IssueWindows.session = previous }
        let session = Session(accounts: [])
        let account = Account(site: try XCTUnwrap(URL(string: "https://sidebar.invalid")), email: "e", token: "t")
        let state = AccountState(account: account)
        // Open on a lower account, below the fold even before the user scrolls.
        for n in 1...4 {
            let other = Account(
                site: try XCTUnwrap(URL(string: "https://sidebar-\(n).invalid")), email: "e", token: "t")
            session.attach(AccountState(account: other))
        }
        session.attach(state)
        let presets = session.presets(account: state)
        // Host just the two columns so a test never saves a launch selection or touches scene storage.
        struct Columns: View {
            @Binding var filters: ListFilters
            @FocusState var sidebarFocused: Bool
            let store: IssueListStore
            @State var selected: Set<IssueTarget> = []
            var body: some View {
                NavigationSplitView {
                    SidebarView(filters: $filters, focused: $sidebarFocused)
                } detail: {
                    IssueListView(
                        filters: $filters, selection: $selected, titleWidth: .constant(0),
                        store: store, sidebarFocused: $sidebarFocused)
                }
            }
        }
        let filters = try XCTUnwrap(presets.first).filters
        let binding = Binding(get: { session.navigationRequest ?? filters }, set: { session.navigationRequest = $0 })
        let store = IssueListStore()
        let host = NSHostingView(rootView: Columns(filters: binding, store: store).environment(session))
        let window = NSWindow(
            contentRect: NSRect(x: -30000, y: -30000, width: 1400, height: 430),
            styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        func settle() {
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.2))
        }
        defer {
            window.close()
            settle()
        }
        func arrow(_ code: UInt16, _ key: Int) throws {
            let text = String(try XCTUnwrap(UnicodeScalar(key)))
            let event = try XCTUnwrap(
                NSEvent.keyEvent(
                    with: .keyDown, location: .zero,
                    modifierFlags: [.function, .numericPad], timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: window.windowNumber, context: nil, characters: text,
                    charactersIgnoringModifiers: text,
                    isARepeat: false, keyCode: code))
            NSApp.sendEvent(event)
            settle()
        }
        settle()
        let list = try XCTUnwrap(firstTable(in: host) as? IssueOutline)
        func sidebarTable(_ view: NSView) -> NSTableView? {
            if let table = view as? NSTableView, table !== list { return table }
            return view.subviews.lazy.compactMap(sidebarTable).first
        }
        let sidebar = try XCTUnwrap(sidebarTable(host))
        func checkVisible(line: UInt = #line) {
            let row = sidebar.selectedRow
            XCTAssertGreaterThanOrEqual(row, 0, line: line)
            guard row >= 0 else { return }
            let rect = sidebar.rect(ofRow: row)
            XCTAssertGreaterThanOrEqual(rect.minY, sidebar.visibleRect.minY, line: line)
            XCTAssertLessThanOrEqual(rect.maxY, sidebar.visibleRect.maxY, line: line)
        }
        checkVisible()
        let current = sidebar.selectedRow
        sidebar.scrollRowToVisible(0)
        settle()
        XCTAssertFalse(sidebar.visibleRect.intersects(sidebar.rect(ofRow: current)))
        window.makeFirstResponder(nil)
        try arrow(123, NSLeftArrowFunctionKey)
        XCTAssertTrue(window.firstResponder === sidebar)
        XCTAssertEqual(sidebar.selectedRow, current)
        checkVisible()
        try arrow(125, NSDownArrowFunctionKey)
        XCTAssertEqual(session.navigationRequest, presets.dropFirst().first?.filters)
        XCTAssertTrue(window.firstResponder === sidebar)
        try arrow(126, NSUpArrowFunctionKey)
        XCTAssertEqual(session.navigationRequest, filters)
        // The next row picked starts on the Hide Done default just set; the list on screen stays as it is (CON-506).
        defer { UserDefaults.conductor.removeObject(forKey: "hideDone") }
        UserDefaults.conductor.set(false, forKey: "hideDone")
        settle()
        XCTAssertEqual(session.navigationRequest, filters)
        try arrow(125, NSDownArrowFunctionKey)
        XCTAssertEqual(session.navigationRequest?.status, .any)
        UserDefaults.conductor.set(true, forKey: "hideDone")
        settle()
        try arrow(126, NSUpArrowFunctionKey)
        XCTAssertEqual(session.navigationRequest, filters)
        try arrow(124, NSRightArrowFunctionKey)
        XCTAssertTrue(window.firstResponder === list)
        XCTAssertEqual(sidebar.selectedRow, current)
        checkVisible()
        XCTAssertEqual(list.selectedRow, -1)
        try arrow(123, NSLeftArrowFunctionKey)
        store.rows = try (1...2).map { n in
            let json = issueJSON("QA-\(n)", id: "\(n)", summary: "row")
            return ListRow(issue: try JSONDecoder().decode(Issue.self, from: Data(json.utf8)), state: state)
        }
        settle()
        XCTAssertEqual(list.selectedRow, -1)
        try arrow(124, NSRightArrowFunctionKey)
        XCTAssertEqual(list.selectedRow, 0)
        try arrow(125, NSDownArrowFunctionKey)
        try arrow(123, NSLeftArrowFunctionKey)
        try arrow(124, NSRightArrowFunctionKey)
        XCTAssertEqual(list.selectedRow, 1)

        // A fresh view may still be loading when Right arrives.
        try arrow(123, NSLeftArrowFunctionKey)
        let rows = store.rows
        list.deselectAll(nil)
        store.rows = []
        store.isLoading = true
        settle()
        try arrow(124, NSRightArrowFunctionKey)
        XCTAssertEqual(list.selectedRow, -1)
        store.rows = rows
        store.isLoading = false
        settle()
        XCTAssertEqual(list.selectedRow, 0)

        // The last account's Watching must stay selected when focus returns to the issues.
        session.navigationRequest = Smart.watching.filters(account: state.id)
        settle()
        checkVisible()
        XCTAssertGreaterThan(sidebar.selectedRow, current)
        try arrow(123, NSLeftArrowFunctionKey)
        checkVisible()
        try arrow(124, NSRightArrowFunctionKey)
        checkVisible()

        // A named list narrowed to two sites gets a temporary row, even though its title is unchanged.
        let all = Smart.reported.filters(account: nil)
        session.navigationRequest = all
        settle()
        checkVisible()
        let reported = sidebar.selectedRow
        var subset = all
        subset.accounts = [state.id, session.states[0].id]
        session.navigationRequest = subset
        settle()
        checkVisible()
        try arrow(123, NSLeftArrowFunctionKey)
        XCTAssertTrue(window.firstResponder === sidebar)
        checkVisible()
        XCTAssertEqual(sidebar.selectedRow, 0)
        XCTAssertEqual(session.navigationRequest, subset)
        try arrow(124, NSRightArrowFunctionKey)
        XCTAssertEqual(session.navigationRequest, subset)
        session.navigationRequest = all
        settle()
        XCTAssertEqual(sidebar.selectedRow, reported)
        checkVisible()

        var unsaved = filters
        unsaved.reporter = .me
        session.navigationRequest = unsaved
        settle()
        try arrow(123, NSLeftArrowFunctionKey)
        XCTAssertEqual(sidebar.selectedRow, 0)
        XCTAssertEqual(session.navigationRequest, unsaved)
        try arrow(125, NSDownArrowFunctionKey)
        XCTAssertNotEqual(session.navigationRequest, unsaved)
        checkVisible()
    }

    /// CON-509. The rows of a shut account or All Projects: none but the one of the list on screen.
    @MainActor func testAShutAccountShowsOnlyTheCurrentRow() {
        let session = Session(accounts: [])
        let state = AccountState(
            account: Account(site: URL(string: "https://sidebar.invalid")!, email: "e", token: "t"))
        let presets = session.presets(account: state)
        func shown(_ current: ListFilters?, shut: Bool = true) -> [String] {
            SidebarView.shown(presets, shut: shut, current: current, by: \.filters).map(\.id)
        }
        XCTAssertEqual(shown(presets[1].filters), [presets[1].id])
        XCTAssertEqual(shown(Smart.assigned.filters(account: UUID())), [], "another account's list")
        XCTAssertEqual(shown(nil), [], "a folder, or a search no row stands for")
        XCTAssertEqual(shown(presets[1].filters, shut: false), presets.map(\.id))
        let projects = ["ONE", "TWO"].map {
            Project(id: $0, key: $0, name: $0, projectTypeKey: nil, avatarUrls: nil, favourite: false)
        }
        XCTAssertEqual(
            SidebarView.shown(projects, shut: true, current: "TWO", by: \.key).map(\.key), ["TWO"])
    }

    /// CON-509. With the list on screen in an account, a click on the account's header or on All Projects put a
    /// temporary row at the top, and everything moved down under the pointer: a second click hit another row.
    @MainActor func testAShutAccountKeepsTheRowOnScreenUnderItsHeader() throws {
        let previous = IssueWindows.session
        defer { IssueWindows.session = previous }
        let session = Session(accounts: [])
        for n in 1...2 {
            let site = try XCTUnwrap(URL(string: "https://kept-\(n).invalid"))
            let state = AccountState(account: Account(site: site, email: "e", token: "t"))
            state.projects = ["ONE", "TWO", "THREE", "FOUR"].map {
                Project(id: $0, key: $0, name: $0, projectTypeKey: nil, avatarUrls: nil, favourite: $0 == "ONE")
            }
            state.starred = ["ONE"]
            session.attach(state)
        }
        let (first, second) = (session.states[0], session.states[1])
        defer {
            for st in session.states { UserDefaults.conductor.removeObject(forKey: "allProjectsExpanded.\(st.id)") }
        }
        struct Sidebar: View {
            @Binding var filters: ListFilters
            @FocusState var focused: Bool
            var body: some View { SidebarView(filters: $filters, focused: $focused) }
        }
        var project = ListFilters()
        (project.account, project.project) = (first.id, "THREE")
        var starred = project
        starred.project = "ONE"
        let host = NSHostingView(
            rootView: Sidebar(
                filters: Binding(
                    get: { session.navigationRequest ?? project }, set: { session.navigationRequest = $0 })
            ).environment(session))
        let window = NSWindow(
            contentRect: NSRect(x: -30000, y: -30000, width: 240, height: 1200),
            styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFrontRegardless()
        defer { window.close() }
        func settle(_ wait: Double = 0.5) {
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date(timeIntervalSinceNow: wait))
        }
        func show(_ filters: ListFilters) {
            session.navigationRequest = filters
            settle()
        }
        settle()
        let table = try XCTUnwrap(firstTable(in: host) as? NSOutlineView)
        func views(_ v: NSView) -> [NSView] { [v] + v.subviews.flatMap(views) }
        /// Clicks the chevron of a row.
        func toggle(_ row: Int, wait: Double = 0.5) throws {
            let view = try XCTUnwrap(table.rowView(atRow: row, makeIfNecessary: true))
            try XCTUnwrap(views(view).lazy.compactMap { $0 as? NSButton }.first).performClick(nil)
            settle(wait)
        }
        func headers() -> [Int] {
            (0..<table.numberOfRows).filter { table.rowView(atRow: $0, makeIfNecessary: true)?.isGroupRowStyle == true }
        }
        func arrow(_ code: UInt16, _ key: Int) throws {
            let text = String(try XCTUnwrap(UnicodeScalar(key)))
            window.sendEvent(
                try XCTUnwrap(
                    NSEvent.keyEvent(
                        with: .keyDown, location: .zero, modifierFlags: [.function, .numericPad], timestamp: 0,
                        windowNumber: window.windowNumber, context: nil, characters: text,
                        charactersIgnoringModifiers: text, isARepeat: false, keyCode: code)))
            settle()
        }

        // All Projects is shut at first, with an unstarred project on screen: its row is under the group.
        let header = headers()[1]
        let presets = session.presets(account: first)
        let group = header + presets.count + 2
        XCTAssertTrue(table.isExpandable(table.item(atRow: group)))
        XCTAssertEqual(headers(), [0, header, group + 2], "one row between All Projects and the next account")
        XCTAssertEqual(table.selectedRow, group + 1)
        try toggle(group)
        XCTAssertEqual(headers(), [0, header, group + 4])
        XCTAssertEqual(table.selectedRow, group + 2)
        // It is in sight from the first frame on as the group shuts, not pushed down with the rows below.
        try toggle(group, wait: 0.05)
        let kept = try XCTUnwrap(table.rowView(atRow: group + 1, makeIfNecessary: false))
        XCTAssertTrue(kept.isSelected)
        XCTAssertNil(kept.layer?.animation(forKey: "position"))
        settle()
        try toggle(group)
        XCTAssertEqual(table.selectedRow, group + 2)
        let place = table.rect(ofRow: header)

        // The header, twice.
        try toggle(header)
        XCTAssertEqual(table.rect(ofRow: header), place, "the header stays under the pointer")
        XCTAssertEqual(headers(), [0, header, header + 2])
        XCTAssertEqual(table.selectedRow, header + 1)
        XCTAssertEqual(table.rect(ofRow: header + 1).minY, place.maxY)
        XCTAssertEqual(table.rect(ofRow: header + 1).height, table.rowHeight)
        XCTAssertFalse(table.isItemExpanded(table.item(atRow: header)))
        try toggle(header)
        XCTAssertEqual(headers(), [0, header, group + 4])
        XCTAssertEqual(table.selectedRow, group + 2)
        XCTAssertNil(session.navigationRequest, "folding picks no list")

        // Shut, it shows whichever of its lists is on screen, and nothing once another account's is.
        try toggle(header)
        for filters in [starred, presets[0].filters, project] {
            show(filters)
            XCTAssertEqual(headers(), [0, header, header + 2])
            XCTAssertEqual(table.selectedRow, header + 1)
        }
        window.makeFirstResponder(table)
        KeyWindow.stand(in: window)
        defer { KeyWindow.stand(in: nil) }
        try arrow(126, NSUpArrowFunctionKey)
        XCTAssertEqual(session.navigationRequest, session.presets(account: nil).last?.filters)
        XCTAssertEqual(table.selectedRow, header - 1)
        XCTAssertEqual(headers(), [0, header, header + 1])
        show(project)
        try arrow(125, NSDownArrowFunctionKey)
        XCTAssertEqual(session.navigationRequest, session.presets(account: second).first?.filters)
        XCTAssertEqual(table.selectedRow, header + 2)
        XCTAssertEqual(headers(), [0, header, header + 1])

        // A search no row stands for still has its temporary row at the top, and none in the account.
        var unsaved = presets[0].filters
        unsaved.reporter = .me
        show(unsaved)
        XCTAssertEqual(headers(), [1, header + 1, header + 2])
        XCTAssertEqual(table.selectedRow, 0)

        // Opened again with the row out of view, the account leaves the sidebar where it is. The first arrow shows the
        // row, the next goes on from it, not from the top of the sidebar.
        show(project)
        window.setContentSize(NSSize(width: 240, height: 250))
        table.scrollRowToVisible(0)
        settle()
        try toggle(header)
        XCTAssertEqual(table.visibleRect.minY, 0)
        XCTAssertFalse(table.visibleRect.intersects(table.rect(ofRow: group + 2)))
        try arrow(125, NSDownArrowFunctionKey)
        XCTAssertEqual(session.navigationRequest, project)
        XCTAssertEqual(table.selectedRow, group + 2)
        XCTAssertTrue(table.visibleRect.contains(table.rect(ofRow: group + 2)))
        try arrow(126, NSUpArrowFunctionKey)
        XCTAssertEqual(session.navigationRequest?.project, "TWO")
        XCTAssertEqual(table.selectedRow, group + 1)
    }
}
