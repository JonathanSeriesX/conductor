import AppKit
import SwiftUI
import Synchronization
import XCTest

@testable import Conductor

final class RefreshRegressionTests: XCTestCase {
    @MainActor func testBoardKeepsVisibleCardAcrossAnInsertion() async throws {
        let session = Session(accounts: [])
        let column = BoardConfiguration.Column(name: "To Do", statuses: [.init(id: "1")], min: nil, max: nil)
        let cards = try (1...40).map { n in
            try JSONDecoder().decode(
                Issue.self, from: Data(issueJSON("QA-\(n)", id: "\(n)", summary: "Sample card \(n)").utf8))
        }
        func content(_ issues: [Issue]) -> some View {
            BoardColumn(
                column: column, issues: issues, lane: issues, selection: [], selected: [], select: { _ in },
                onDrop: { _, _ in }, write: { _, _ in }
            )
            .frame(width: 280, height: 525)
            .environment(session)
        }
        let window = NSWindow(
            contentRect: NSRect(x: -30_000, y: -30_000, width: 280, height: 525), styleMask: [.titled],
            backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: content(Array(cards.dropFirst())))
        window.contentView = host
        window.orderFrontRegardless()
        defer { window.close() }
        func settle() async throws {
            for _ in 0..<12 {
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(20))
            }
        }
        func scroller(_ v: NSView) -> NSScrollView? {
            (v as? NSScrollView) ?? v.subviews.lazy.compactMap { scroller($0) }.first
        }
        try await settle()
        let scroll = try XCTUnwrap(scroller(host))
        let clip = scroll.contentView
        clip.scroll(to: NSPoint(x: 0, y: 1217))
        scroll.reflectScrolledClipView(clip)
        try await settle()
        // LazyVStack estimates the document height. Measure the viewport's compensation instead.
        let before = clip.bounds.minY
        XCTAssertGreaterThan(before, 500)
        host.rootView = content(cards)
        try await settle()
        let step = clip.bounds.minY - before
        XCTAssertGreaterThan(step, 40)
        host.rootView = content(Array(cards.dropFirst(3)))
        try await settle()
        XCTAssertEqual(clip.bounds.minY, before - 2 * step, accuracy: 0.5)
        host.rootView = content(Array(cards.dropFirst()))
        try await settle()
        XCTAssertEqual(clip.bounds.minY, before, accuracy: 0.5)
    }

    @MainActor func testOAuthCooldownBelongsToEachWindowAndOnlyRunsInFront() {
        let now = ContinuousClock.now
        var page = WindowRefresh.Schedule()
        var board = WindowRefresh.Schedule()
        XCTAssertEqual(WindowRefresh.Surface.issue.tick, .seconds(60))
        XCTAssertEqual(WindowRefresh.Surface.list.tick, .seconds(60))
        XCTAssertEqual(WindowRefresh.Surface.board.tick, .seconds(900))
        let hour = 1...60
        let issues = hour.map { WindowRefresh.Surface.issue.scheduled(at: $0) }
        XCTAssertEqual(issues.filter(\.oauth).count, 30)
        XCTAssertEqual(issues.filter(\.other).count, 60)
        let lists = hour.map { WindowRefresh.Surface.list.scheduled(at: $0) }
        XCTAssertEqual(lists.filter(\.oauth).count, 6)
        XCTAssertEqual(lists.filter(\.other).count, 20)
        XCTAssertEqual(lists.filter { $0.oauth && $0.other }.count, 2)
        XCTAssertEqual(lists[9], .init(oauth: true, other: false))
        XCTAssertEqual(lists[29], .init(oauth: true, other: true))
        XCTAssertFalse(page.request(at: now, active: true, visible: false, activation: true))
        XCTAssertNil(page.last)
        XCTAssertEqual(WindowRefresh.Surface.board.scheduled(at: 1), .init(oauth: true, other: false))
        XCTAssertFalse(page.request(at: now, active: false, visible: true, activation: false))
        XCTAssertTrue(page.request(at: now, active: true, visible: true, activation: true))
        XCTAssertTrue(board.request(at: now, active: true, visible: true, activation: true))
        for seconds in 1...14 {
            XCTAssertFalse(page.request(at: now + .seconds(seconds), active: true, visible: true, activation: true))
            XCTAssertEqual(page.pending, now + .seconds(15))
        }
        XCTAssertFalse(board.request(at: now + .seconds(3), active: true, visible: false, activation: true))
        XCTAssertNil(board.pending)
        XCTAssertFalse(board.request(at: now + .seconds(30), active: true, visible: false, activation: false))
        XCTAssertEqual(board.last, now)
        XCTAssertFalse(page.request(at: now + .seconds(15), active: false, visible: true, activation: true))
        XCTAssertTrue(page.request(at: now + .seconds(15), active: true, visible: true, activation: true))
        XCTAssertNil(page.pending)
        XCTAssertFalse(board.request(at: now + .seconds(900), active: false, visible: true, activation: false))
        XCTAssertTrue(board.request(at: now + .seconds(901), active: true, visible: true, activation: true))
    }

    @MainActor func testCoveredOAuthWindowsCatchUpIndependentlyWhenRevealed() async throws {
        let session = Session(accounts: [])
        let frame = try XCTUnwrap(NSScreen.main?.visibleFrame)
        func window(_ x: CGFloat, _ width: CGFloat) -> NSWindow {
            let rect = NSRect(x: frame.midX + x, y: frame.midY, width: width, height: 100)
            let w = NSWindow(
                contentRect: rect, styleMask: .borderless, backing: .buffered, defer: false)
            w.isReleasedWhenClosed = false
            w.isOpaque = true
            w.hasShadow = false
            w.animationBehavior = .none
            w.backgroundColor = .white
            return w
        }
        let cover = window(-230, 460)
        let control = window(-245, 30)
        let surfaces: [WindowRefresh.Surface] = [.list, .issue, .board]
        var refreshes = [0, 0, 0]
        var windows: [NSWindow] = []
        defer {
            for w in windows { w.close() }
            control.close()
            cover.close()
        }
        // XCTest can run behind Finder. Keep app activation deterministic and use real AppKit occlusion.
        cover.setFrame(cover.frame.insetBy(dx: -20, dy: -45), display: false)
        control.orderFrontRegardless()
        for (index, surface) in surfaces.enumerated() {
            let w = window(CGFloat(index * 150 - 200), 100)
            let view = Color.clear.modifier(
                WindowRefresh(surface: surface, hasOAuth: true, isActive: { true }) { scope in
                    if scope.oauth { refreshes[index] += 1 }
                }
            ).environment(session)
            w.contentView = NSHostingView(rootView: view)
            w.orderFrontRegardless()
            windows.append(w)
        }
        try await Task.sleep(for: .milliseconds(450))
        let covered = windows + [control]
        XCTAssertTrue(covered.allSatisfy { $0.occlusionState.contains(.visible) && cover.frame.contains($0.frame) })
        cover.orderFrontRegardless()
        try await Task.sleep(for: .milliseconds(500))
        // Some virtual displays report even a plain AppKit window behind an opaque cover as visible.
        // Verify the stacking order first, then exercise the same hide and reveal events there.
        let order = try XCTUnwrap(NSWindow.windowNumbers(options: []))
        let front = try XCTUnwrap(order.firstIndex(of: NSNumber(value: cover.windowNumber)))
        for w in covered {
            XCTAssertGreaterThan(try XCTUnwrap(order.firstIndex(of: NSNumber(value: w.windowNumber))), front)
        }
        if control.occlusionState.contains(.visible) {
            print("AppKit reports the covered control as visible. Hiding windows with orderOut.")
            for w in windows { w.orderOut(nil) }
            try await Task.sleep(for: .milliseconds(250))
        }
        XCTAssertTrue(windows.allSatisfy { !$0.occlusionState.contains(.visible) })
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(refreshes, [0, 0, 0])
        for (index, w) in windows.enumerated() {
            w.orderFrontRegardless()
            await waitFor { refreshes[index] > 0 }
            XCTAssertEqual(refreshes, surfaces.indices.map { $0 <= index ? 1 : 0 })
        }
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(refreshes, [1, 1, 1])
    }

    @MainActor func testMixedListReloadsOnlyDueAccountsAndKeepsTheOtherRows() async throws {
        URLProtocol.registerClass(OutsideStub.self)
        defer { URLProtocol.unregisterClass(OutsideStub.self) }
        OutsideStub.jira.withLock { $0 = .init() }
        let token = Account(site: URL(string: "https://outside.atlassian.net")!, email: "token", token: "t")
        var oauth = Account(site: token.site, email: "oauth", token: "")
        oauth.oauth = OAuthGrant(
            cloudID: OutsideStub.cloud, tokens: .init(access: "test", refresh: "test", expires: .distantFuture))
        let server = Account(site: URL(string: "https://jira.invalid")!, email: "", token: "t")
        for account in [token, server, oauth] {
            XCTAssertEqual(Notifier.minutes(account, setting: 0), account.oauth == nil ? 3 : 5)
            for minutes in [1, 3, 5, 15, 30] { XCTAssertEqual(Notifier.minutes(account, setting: minutes), minutes) }
        }

        let states = [token, oauth].map { AccountState(account: $0) }
        let list = IssueListStore()
        let filters = ListFilters(project: "QA", text: "mixed")
        func check(_ scope: WindowRefresh.Scope?, _ expected: [String]) async throws {
            await list.load(filters, accounts: states, automatic: scope)
            await waitFor { OutsideStub.jira.withLock { $0.counts.count } >= expected.count }
            let requests = OutsideStub.jira.withLock { j in
                defer {
                    j.counts = []
                    j.lists = []
                }
                return (j.counts.sorted(), j.lists.sorted())
            }
            XCTAssertEqual(requests.0, expected)
            XCTAssertEqual(requests.1, expected)
            XCTAssertEqual(list.rows.map(\.issue.key).sorted(), ["QA-8", "QA-9"])
        }
        try await check(nil, ["oauth", "token"])
        OutsideStub.jira.withLock { $0.summary = "changed" }
        try await check(.init(oauth: false, other: true), ["token"])
        XCTAssertEqual(list.rows.first { $0.state.id == oauth.id }?.issue.fields.summary, "first")
        try await check(.init(oauth: true, other: false), ["oauth"])
        XCTAssertTrue(list.rows.allSatisfy { $0.issue.fields.summary == "changed" })
        try await check(.init(oauth: false, other: false), [])
        try await check(nil, ["oauth", "token"])

        let large = ListFilters(account: oauth.id, project: "QA", text: "large")
        await list.load(large, accounts: states)
        XCTAssertEqual(list.rows.count, 60)
        OutsideStub.jira.withLock { $0.lists = [] }
        await list.load(large, accounts: states, automatic: .init(oauth: true, other: false))
        XCTAssertEqual(OutsideStub.jira.withLock { $0.lists.sorted() }, ["delta", "keys"])
        XCTAssertEqual(list.rows.count, 60)
        XCTAssertEqual(list.rows.first { $0.issue.key == "QA-21" }?.issue.fields.summary, "edited")

        OutsideStub.jira.withLock { $0.lists = [] }
        let session = Session(accounts: [])
        let other = IssueListStore()
        let command = RefreshCommand.list(list, preview: false)
        XCTAssertEqual(command.title, "Refresh List")
        XCTAssertNotEqual(command, .list(other, preview: false))
        command.run(in: session)
        XCTAssertEqual(list.refreshesAsked, 1)
        XCTAssertEqual(other.refreshesAsked, 0)
        XCTAssertEqual(session.reloadTick, 0)
        XCTAssertEqual(session.listTick, 0)
        await list.load(large, accounts: states, refresh: list.refreshesAsked)
        XCTAssertEqual(OutsideStub.jira.withLock { $0.lists.sorted() }, ["delta", "keys"])
        XCTAssertEqual(list.rows.count, 60)
    }

    @MainActor func testManualRefreshUpdatesOnlyItsListAndPreviewOrTheStandaloneIssue() async throws {
        URLProtocol.registerClass(OutsideStub.self)
        defer { URLProtocol.unregisterClass(OutsideStub.self) }
        OutsideStub.jira.withLock { $0 = .init() }
        let account = Account(site: URL(string: "https://outside.atlassian.net")!, email: "e", token: "t")
        defer { DiskCache.remove(account) }
        let session = Session(accounts: [])
        let state = AccountState(account: account)
        session.attach(state)
        let target = IssueTarget(accountID: account.id, key: "QA-1")
        let list = IssueListStore()
        let preview = IssueDetailStore()
        let standalone = IssueDetailStore()
        let window = columns(list, preview, of: state, in: session)
        defer { window.close() }
        await waitFor { !list.isLoading && preview.displayed == target && preview.asking == nil }
        await standalone.load(state, key: target.key)
        XCTAssertEqual(standalone.issue?.fields.summary, "first")
        OutsideStub.jira.withLock {
            $0.lists = []
            $0.summary = "second"
            $0.updated = "2026-12-30T12:00:00.000+0000"
        }
        let main = RefreshCommand.list(list, preview: true)
        XCTAssertEqual(main.title, "Refresh List and Issue")
        main.run(in: session)
        await waitFor {
            list.rows.first?.issue.fields.summary == "second" && preview.issue?.fields.summary == "second"
                && preview.refreshing == nil
        }
        XCTAssertEqual(standalone.issue?.fields.summary, "first")
        let issue = RefreshCommand.issue(standalone, target)
        XCTAssertEqual(issue.title, "Refresh Issue")
        issue.run(in: session)
        issue.run(in: session)
        await waitFor { standalone.issue?.fields.summary == "second" && standalone.refreshing == nil }
        XCTAssertEqual(OutsideStub.jira.withLock { $0.lists }, ["token"])
        XCTAssertEqual(OutsideStub.jira.withLock { $0.stamps }, 2)
        XCTAssertEqual(standalone.manualRefreshes, 1)
        XCTAssertEqual(preview.manualRefreshes, 1)
        XCTAssertEqual(session.reloadTick, 0)
        XCTAssertEqual(session.listTick, 0)
        let before = OutsideStub.jira.withLock { $0.loads }
        OutsideStub.jira.withLock { $0.children = ["QA-5"] }
        list.isLoading = true
        main.run(in: session)
        await waitFor { preview.children.map(\.key) == ["QA-5"] && preview.refreshing == nil }
        XCTAssertEqual(list.refreshesAsked, 1)
        XCTAssertEqual(OutsideStub.jira.withLock { $0.lists }, ["token"])
        await standalone.refreshIssue(state, key: target.key)
        XCTAssertEqual(standalone.children.map(\.key), ["QA-5"])
        XCTAssertEqual(OutsideStub.jira.withLock { $0.loads }, before)
        OutsideStub.jira.withLock { $0.refused = true }
        await standalone.refreshIssue(state, key: target.key)
        XCTAssertNotNil(standalone.error)
        XCTAssertNil(standalone.refreshing)
        XCTAssertEqual(standalone.issue?.fields.summary, "second")
    }

    /// A list and the preview of QA-1 side by side, as the main window has them.
    @MainActor private func columns(
        _ list: IssueListStore, _ preview: IssueDetailStore, of state: AccountState, in session: Session
    ) -> NSWindow {
        struct Columns: View {
            @FocusState var sidebarFocused: Bool
            let list: IssueListStore
            let filters: ListFilters
            let page: IssueDetailView
            var body: some View {
                HStack {
                    IssueListView(
                        filters: .constant(filters), selection: .constant([]), titleWidth: .constant(0), store: list,
                        sidebarFocused: $sidebarFocused)
                    page.environment(list)
                }
            }
        }
        let window = NSWindow(
            contentRect: NSRect(x: -30_000, y: -30_000, width: 1100, height: 700), styleMask: .titled,
            backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let page = IssueDetailView(
            target: IssueTarget(accountID: state.id, key: "QA-1"), writes: state.writes, open: { _ in }, embedded: true,
            store: preview)
        let filters = ListFilters(account: state.id, project: "QA", text: "mixed")
        let view = Columns(list: list, filters: filters, page: page)
        window.contentView = NSHostingView(rootView: view.environment(session).environment(\.jira, state))
        window.orderFrontRegardless()
        return window
    }

    /// Files dropped or pasted together asked Jira for the issue and the list again after each of them (CON-553).
    @MainActor func testFilesAttachedTogetherRefreshTheIssueAndTheListOnce() async throws {
        URLProtocol.registerClass(OutsideStub.self)
        defer { URLProtocol.unregisterClass(OutsideStub.self) }
        OutsideStub.jira.withLock { $0 = .init() }
        let account = Account(site: URL(string: "https://outside.atlassian.net")!, email: "files", token: "t")
        defer { DiskCache.remove(account) }
        let session = Session(accounts: [])
        let state = AccountState(account: account)
        session.attach(state)
        let (list, preview) = (IssueListStore(), IssueDetailStore())
        let window = columns(list, preview, of: state, in: session)
        defer { window.close() }
        await waitFor { !list.isLoading && preview.displayed?.key == "QA-1" && preview.asking == nil }
        func boxes(_ v: NSView) -> [WindowEventMonitor.MonitorView] {
            ((v as? WindowEventMonitor.MonitorView).map { [$0] } ?? []) + v.subviews.flatMap(boxes)
        }
        func names() -> [String] { (preview.issue?.fields.attachment ?? []).map(\.filename) }
        func asked() -> [Int] { OutsideStub.jira.withLock { [$0.loads, $0.lists.count] } }
        // The list and the page also ask as the app comes to the front, where another test or the Mac may bring it.
        var (activations, ticks) = (0, 0)
        let front = NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
            .sink { _ in activations += 1 }
        defer { front.cancel() }
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        func attach(_ files: [String]) throws {
            let urls = files.map { folder.appending(path: $0) }
            for url in urls { try Data("text".utf8).write(to: url) }
            OutsideStub.jira.withLock { ($0.loads, $0.lists) = (0, []) }
            (activations, ticks) = (0, session.listTick)
            let before = names()
            XCTAssertTrue(paste(in: boxes(window.contentView!), of: window) { $0.writeObjects(urls as [NSURL]) })
            XCTAssertEqual(names(), before + files.sorted(), "a tile each, at once, by name as Jira lists them")
        }

        for (files, refused) in [
            (["c", "b", "a"], []), (["one"], []), (["d", "e", "f"], ["e"]), (["g", "h"], ["h"]),
            (["i", "j"], ["i", "j"]),
        ] as [([String], Set<String>)] {
            OutsideStub.jira.withLock { $0.refusedFiles = refused }
            let expected = names() + files.sorted().filter { !refused.contains($0) }
            try attach(files)
            await waitFor("\(files) not settled") { !state.writes.hasEdits("QA-1") }
            let once = refused.count == files.count ? 0 : 1
            await waitFor("\(files) not refreshed") { asked().allSatisfy { $0 >= once } && !list.isLoading }
            try await Task.sleep(for: .milliseconds(300))  // time for more
            XCTAssertEqual(session.listTick - ticks, once, "\(files), refused \(refused)")
            if activations == 0 { XCTAssertEqual(asked(), [once, once], "\(files), refused \(refused)") }
            XCTAssertEqual(names(), expected)
            XCTAssertEqual(OutsideStub.jira.withLock { $0.files }, expected)
            XCTAssertEqual(preview.error != nil, !refused.isEmpty)
            preview.error = nil
            let updated = try XCTUnwrap(preview.issue?.fields.updated)
            XCTAssertEqual(list.rows.first?.issue.fields.updated, updated, "the list has the last file's time")
            XCTAssertEqual(OutsideStub.jira.withLock { $0.updated }, OutsideStub.time(of: expected.count))
        }

        // While the rest of them go up, one Jira has is in its place, and a load is neither lost nor shuffles them.
        OutsideStub.jira.withLock { ($0.holdFiles, $0.refusedFiles) = (true, []) }
        let expected = names() + ["k", "l", "m", "n"]
        try attach(["k", "l", "m", "n"])
        await waitFor { OutsideStub.waiting }
        OutsideStub.release()
        await waitFor { OutsideStub.waiting }
        XCTAssertEqual(session.listTick, ticks)
        if activations == 0 { XCTAssertEqual(asked(), [0, 0]) }
        XCTAssertEqual(names(), expected)
        XCTAssertEqual(
            preview.issue?.fields.attachment?.suffix(4).map { PendingID.holds($0.id) }, [false, true, true, true])
        let upload = OutsideStub.take()
        OutsideStub.jira.withLock { ($0.summary, $0.holdIssue) = ("edited in Jira", true) }
        let load = Task { await preview.load(state, key: "QA-1", full: false) }
        await waitFor { OutsideStub.waiting }
        let issue = OutsideStub.take()
        upload?.send()
        await waitFor { OutsideStub.waiting }  // the third is going up
        issue?.send()
        await load.value
        XCTAssertEqual(preview.issue?.fields.summary, "edited in Jira")
        XCTAssertEqual(names(), expected)
        OutsideStub.jira.withLock { $0.holdFiles = false }
        OutsideStub.release()
        await waitFor { !state.writes.hasEdits("QA-1") && asked()[1] >= 1 && !list.isLoading }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(session.listTick - ticks, 1)
        if activations == 0 {
            XCTAssertEqual(asked(), [2, 1], "the one asked for here and the one after the last")
        }
        XCTAssertEqual(names(), expected)
    }

    @MainActor func testGeneratedSortKeepsJirasKeyOrderWhenThePreviousSortDisagrees() async throws {
        URLProtocol.registerClass(RefreshStub.self)
        defer { URLProtocol.unregisterClass(RefreshStub.self) }

        for host in RefreshStub.hosts {
            let state = AccountState(account: Account(site: URL(string: "https://\(host)")!, email: "e", token: "t"))
            func row(_ number: Int, id: Int) throws -> ListRow {
                let issue = try state.client.decoder.decode(
                    Issue.self,
                    from: Data(
                        issueJSON("QA-\(number)", id: "\(id)", more: #","priority":{"id":"3","name":"Medium"}"#).utf8))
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
        await waitFor {
            hosted.layoutSubtreeIfNeeded()
            return first(CommentRowView.self, in: hosted) != nil
        }
        let existing = try XCTUnwrap(first(CommentRowView.self, in: hosted))
        let label = try XCTUnwrap(
            existing.subviews.compactMap { $0 as? NSTextField }.first { $0.toolTip == created.formatted() })
        let age = relativeTime(created)
        XCTAssertEqual(label.stringValue, age)
        // Put a stale age into the live label instead of waiting for the clock to reach its next displayed unit.
        label.stringValue = "stale age"
        store.shown += 1
        await waitFor { label.stringValue == age }
        XCTAssertTrue(existing === first(CommentRowView.self, in: hosted))
    }

    /// An issue changed outside the app went unseen until Refresh (CON-452). The page asks Jira for the issue's stamp,
    /// one small request, and loads again only when it moved.
    @MainActor func testAPageLoadsAgainOnlyWhenTheIssueChangedOutsideTheApp() async throws {
        URLProtocol.registerClass(OutsideStub.self)
        defer { URLProtocol.unregisterClass(OutsideStub.self) }
        OutsideStub.jira.withLock { $0 = .init() }
        func asked() -> [Int] { OutsideStub.jira.withLock { [$0.loads, $0.stamps, $0.childSearches] } }
        let state = AccountState(
            account: Account(site: URL(string: "https://outside.atlassian.net")!, email: "e", token: "t"))
        let store = IssueDetailStore()
        await store.load(state, key: "QA-1")
        XCTAssertEqual(store.issue?.fields.summary, "first")
        XCTAssertEqual(asked(), [1, 0, 1])

        // Nothing changed: the stamp alone, and the page keeps the very issue it shows.
        let shown = store.shown
        await store.check(state, key: "QA-1", children: false)
        XCTAssertEqual(asked(), [1, 1, 1])
        XCTAssertEqual(store.shown, shown)

        // An edit, a comment or a watcher moves `updated`.
        OutsideStub.jira.withLock { ($0.updated, $0.summary) = ("2026-12-30T11:00:00.000+0000", "second") }
        await store.check(state, key: "QA-1", children: false)
        XCTAssertEqual(asked(), [2, 2, 2])
        XCTAssertEqual(store.issue?.fields.summary, "second")

        // A subtask renamed moves only its ref.
        OutsideStub.jira.withLock { $0.subtask = "renamed" }
        await store.check(state, key: "QA-1", children: false)
        XCTAssertEqual(asked(), [3, 3, 3])
        XCTAssertEqual(store.issue?.fields.subtasks?.first?.fields.summary, "renamed")

        // An epic's children move nothing of the epic: they are asked for as the app comes back, without a load.
        OutsideStub.jira.withLock { $0.children = ["QA-3"] }
        await store.check(state, key: "QA-1", children: false)
        XCTAssertEqual(asked(), [3, 4, 3])
        XCTAssertEqual(store.children.map(\.key), [])
        await store.check(state, key: "QA-1", children: true)
        XCTAssertEqual(asked(), [3, 5, 4])
        XCTAssertEqual(store.children.map(\.key), ["QA-3"])

        // Deleted in Jira: the page says so, as a load does.
        OutsideStub.jira.withLock { $0.gone = true }
        await store.check(state, key: "QA-1", children: false)
        XCTAssertTrue(store.gone)
    }

    /// I or W while a page first loads: its answer is from before the write, and dropped. The reload after the write
    /// brought the issue alone, so the page went without its children, link types and More Fields (CON-487).
    @MainActor func testAWriteDuringTheFirstLoadStillBringsTheWholePage() async throws {
        URLProtocol.registerClass(OutsideStub.self)
        defer { URLProtocol.unregisterClass(OutsideStub.self) }
        OutsideStub.jira.withLock { $0 = .init() }
        let state = AccountState(
            account: Account(site: URL(string: "https://outside.atlassian.net")!, email: "e", token: "t"))
        let store = IssueDetailStore()
        /// As the page once Jira has taken a write.
        func written() async -> [String] {
            OutsideStub.jira.withLock { $0.requests = [] }
            state.writes.committed("QA-1", id: nil)
            await store.load(state, key: "QA-1", full: false)
            return OutsideStub.jira.withLock { $0.requests.sorted() }
        }
        let light = ["comment", "editmeta", "issue", "transitions"]
        OutsideStub.jira.withLock { $0.children = ["QA-3"] }

        let first = Task { await store.load(state, key: "QA-1") }
        while store.asking == nil { await Task.yield() }  // on its way, and nothing of it here before the write
        _ = await written()
        await first.value
        XCTAssertEqual(store.children.map(\.key), ["QA-3"])
        XCTAssertTrue(OutsideStub.jira.withLock { $0.requests.contains("more") })
        let second = await written()
        XCTAssertEqual(second, light, "the page has the rest already")

        // As during a load that is not the first, or after one that failed.
        OutsideStub.jira.withLock { ($0.children, $0.refused) = (["QA-3", "QA-4"], true) }
        await store.load(state, key: "QA-1")
        XCTAssertEqual(store.children.map(\.key), ["QA-3"])
        OutsideStub.jira.withLock { $0.refused = false }
        _ = await written()
        XCTAssertEqual(store.children.map(\.key), ["QA-3", "QA-4"])
        let last = await written()
        XCTAssertEqual(last, light)
    }

    /// A deleted issue came back as it was, from memory or the disk, each time its page was opened. Cloud answers a
    /// token it rejects with the same 404: those copies stay (CON-487).
    @MainActor func testADeletedIssueLeavesNoCopyOfItsPage() async throws {
        URLProtocol.registerClass(OutsideStub.self)
        defer { URLProtocol.unregisterClass(OutsideStub.self) }
        let state = AccountState(
            account: Account(site: URL(string: "https://outside.atlassian.net")!, email: "e", token: "t"))
        let target = IssueTarget(accountID: state.id, key: "QA-1")
        defer { try? FileManager.default.removeItem(at: DiskCache.folder(state.account)) }
        func copies() async -> [Bool] {
            await DiskCache.drained()
            return [
                IssueDetailStore.recentSeed(target, writes: state.writes) != nil,
                DiskCache.load(Issue.self, account: state.account, name: "issue-QA-1") != nil,
                state.peek["QA-1"] != nil,
                DiskCache.load([Issue].self, account: state.account, name: "children-QA-1") != nil,
            ]
        }
        let store = IssueDetailStore()
        for signedIn in [false, true] {
            OutsideStub.jira.withLock { j in
                j = .init()
                j.signedIn = signedIn
            }
            await store.load(state, key: "QA-1")
            state.rememberRow(try XCTUnwrap(store.issue))
            DiskCache.saveAsync([Issue](), account: state.account, name: "children-QA-1")
            let before = await copies()
            XCTAssertEqual(before, [true, true, true, true])
            OutsideStub.jira.withLock { $0.gone = true }
            await store.load(state, key: "QA-1")
            XCTAssertTrue(store.gone)
            await waitFor { OutsideStub.jira.withLock { $0.requests.contains("myself") } }
            if signedIn {
                await waitFor { IssueDetailStore.recentSeed(target, writes: state.writes) == nil }
            } else {
                try await Task.sleep(for: .milliseconds(200))  // time for the answer to take them too
            }
            let after = await copies()
            XCTAssertEqual(after, Array(repeating: !signedIn, count: 4), "signed in \(signedIn)")
        }
    }

    @MainActor func testOverlappingChecksShareOnlyTheSameIssueRefresh() async throws {
        URLProtocol.registerClass(OutsideStub.self)
        defer { URLProtocol.unregisterClass(OutsideStub.self) }
        OutsideStub.jira.withLock { $0 = .init() }
        var account = Account(site: URL(string: "https://outside.atlassian.net")!, email: "e", token: "")
        account.oauth = OAuthGrant(
            cloudID: OutsideStub.cloud, tokens: .init(access: "test", refresh: "test", expires: .distantFuture))
        let state = AccountState(account: account)
        let preview = IssueDetailStore()
        let window = IssueDetailStore()
        await preview.load(state, key: "QA-1")
        await window.load(state, key: "QA-1")

        func check(_ previewChildren: Bool, _ windowChildren: Bool, _ expected: [String]) async {
            OutsideStub.jira.withLock { $0.requests = [] }
            let a = Task { await preview.check(state, key: "QA-1", children: previewChildren) }
            let b = Task { await window.check(state, key: "QA-1", children: windowChildren) }
            await a.value
            await b.value
            let requests = OutsideStub.jira.withLock { $0.requests.sorted() }
            XCTAssertEqual(requests, expected.sorted())
        }
        await check(false, false, ["stamp"])
        OutsideStub.jira.withLock { $0.children = ["QA-3"] }
        await check(false, true, ["stamp", "children"])
        XCTAssertTrue(preview.children.isEmpty)
        XCTAssertEqual(window.children.map(\.key), ["QA-3"])
        await check(true, true, ["stamp", "children"])
        XCTAssertEqual(preview.children.map(\.key), ["QA-3"])

        OutsideStub.jira.withLock { j in
            (j.summary, j.comments, j.subtask) = ("changed", 2, "edited")
            j.children = ["QA-7"]
        }
        await check(true, true, ["stamp", "issue", "comment", "children", "transitions", "editmeta", "more"])
        await waitFor { preview.related["QA-7"] != nil && window.related["QA-7"] != nil }
        XCTAssertEqual(OutsideStub.jira.withLock { $0.relatedSearches }, 1)
        for store in [preview, window] {
            XCTAssertEqual(store.related["QA-7"]?.fields.summary, "related")
            XCTAssertEqual(store.issue?.fields.summary, "changed")
            XCTAssertEqual(store.issue?.fields.comment?.comments.count, 2)
            XCTAssertEqual(store.issue?.fields.subtasks?.first?.fields.summary, "edited")
        }
        await check(false, false, ["stamp"])

        // Only the preview has already seen the next edit. The window still needs all the details.
        OutsideStub.jira.withLock { ($0.summary, $0.subtask) = ("newer", "again") }
        await preview.load(state, key: "QA-1")
        let shown = preview.shown
        await check(true, true, ["stamp", "issue", "comment", "children", "transitions", "editmeta", "more"])
        XCTAssertEqual(preview.shown, shown)
        XCTAssertEqual(window.issue?.fields.summary, "newer")

        // A failed check is forgotten too. Both pages must see the next change.
        OutsideStub.jira.withLock { $0.refused = true }
        await check(false, false, ["stamp"])
        OutsideStub.jira.withLock { ($0.refused, $0.subtask) = (false, "retry") }
        await check(false, false, ["stamp", "issue", "comment", "children", "transitions", "editmeta", "more"])
        XCTAssertEqual(preview.issue?.fields.subtasks?.first?.fields.summary, "retry")
        XCTAssertEqual(window.issue?.fields.subtasks?.first?.fields.summary, "retry")
    }

    @MainActor func testSharedChecksSurviveCancellationAndDiscardStaleAnswers() async throws {
        URLProtocol.registerClass(OutsideStub.self)
        defer { URLProtocol.unregisterClass(OutsideStub.self) }
        OutsideStub.jira.withLock { $0 = .init() }
        let state = AccountState(
            account: Account(site: URL(string: "https://outside.atlassian.net")!, email: "e", token: "t"))
        let preview = IssueDetailStore()
        let window = IssueDetailStore()
        await preview.load(state, key: "QA-1")
        await window.load(state, key: "QA-1")
        func hold(_ store: IssueDetailStore) async throws -> Task<Void, Never> {
            OutsideStub.jira.withLock { $0.holdStamp = true }
            let task = Task { await store.check(state, key: "QA-1", children: false) }
            await waitFor { OutsideStub.waiting }
            return task
        }

        OutsideStub.jira.withLock { ($0.summary, $0.subtask) = ("changed", "edited") }
        let first = try await hold(preview)
        first.cancel()
        // The second page joins on the main actor before it yields to the release.
        Task { @MainActor in OutsideStub.release() }
        await window.check(state, key: "QA-1", children: false)
        await first.value
        XCTAssertEqual(OutsideStub.jira.withLock { $0.stamps }, 1)
        XCTAssertEqual(preview.issue?.fields.summary, "first")
        XCTAssertEqual(window.issue?.fields.summary, "changed")

        // Same issue on another account, another key on this account, and a manual reload all read independently.
        let other = AccountState(
            account: Account(site: state.account.site, email: "other", token: "other"))
        let pending = try await hold(window)
        let sameKey = other.issueCheck("QA-1").stamp
        let missing = state.issueCheck("QA-4").stamp
        await preview.load(state, key: "QA-1")
        OutsideStub.release()
        await pending.value
        _ = try await sameKey.value
        if case .failure(let error) = await missing.result {
            XCTAssertEqual((error as? JiraError)?.status, 404)
        } else {
            XCTFail("Another issue used QA-1's stamp")
        }
        XCTAssertEqual(OutsideStub.jira.withLock { $0.stamps }, 3)
        XCTAssertEqual(OutsideStub.jira.withLock { $0.loads }, 4)
        XCTAssertEqual(preview.issue?.fields.summary, "changed")

        // An old 404 must neither start a load nor absorb a new check after a write or a new sign-in.
        for update in [true, false] {
            OutsideStub.jira.withLock { $0.gone = true }
            let stale = try await hold(window)
            if update { state.writes.committed("QA-1", id: "1") } else { state.client.account.token = "new" }
            let before = OutsideStub.jira.withLock { j in
                j.gone = false
                return (j.loads, j.stamps)
            }
            let fresh = Task { await window.check(state, key: "QA-1", children: false) }
            await waitFor { OutsideStub.jira.withLock { $0.stamps } > before.1 }
            OutsideStub.release()
            await stale.value
            await fresh.value
            XCTAssertEqual(OutsideStub.jira.withLock { $0.stamps }, before.1 + 1)
            XCTAssertEqual(OutsideStub.jira.withLock { $0.loads }, before.0)
            XCTAssertFalse(window.gone)
        }
    }

    /// A comment written elsewhere lands above the one being read, newest first. The page takes it as the app comes
    /// back, and the row being read stays where it is (CON-452).
    @MainActor func testACommentFromOutsideLeavesTheRowBeingReadInPlace() async throws {
        try await checkReadingPosition(embedded: true, newest: true, oauth: false)
    }

    @MainActor func testOAuthRefreshKeepsPositionInPreviewNewestFirst() async throws {
        try await checkReadingPosition(embedded: true, newest: true, oauth: true)
    }
    @MainActor func testOAuthRefreshKeepsPositionInPreviewOldestFirst() async throws {
        try await checkReadingPosition(embedded: true, newest: false, oauth: true)
    }
    @MainActor func testOAuthRefreshKeepsPositionInIssueWindowNewestFirst() async throws {
        try await checkReadingPosition(embedded: false, newest: true, oauth: true)
    }
    @MainActor func testOAuthRefreshKeepsPositionInIssueWindowOldestFirst() async throws {
        try await checkReadingPosition(embedded: false, newest: false, oauth: true)
    }

    @MainActor private func checkReadingPosition(embedded: Bool, newest: Bool, oauth: Bool) async throws {
        URLProtocol.registerClass(OutsideStub.self)
        defer { URLProtocol.unregisterClass(OutsideStub.self) }
        OutsideStub.jira.withLock {
            $0 = .init()
            $0.comments = 40
        }
        let order = UserDefaults.conductor.object(forKey: "commentsNewestFirst")
        UserDefaults.conductor.set(newest, forKey: "commentsNewestFirst")
        defer { UserDefaults.conductor.set(order, forKey: "commentsNewestFirst") }
        var account = Account(site: URL(string: "https://outside.atlassian.net")!, email: "e", token: "t")
        if oauth {
            account.oauth = OAuthGrant(
                cloudID: OutsideStub.cloud, tokens: .init(access: "test", refresh: "test", expires: .distantFuture))
        }
        let state = AccountState(account: account)
        let store = IssueDetailStore()
        let page = IssueDetailView(
            target: IssueTarget(accountID: state.id, key: "QA-1"), writes: state.writes, open: { _ in },
            embedded: embedded, store: store)
        // A window parked offscreen can yield between resizing its document and moving the thread.
        // Measure the position as AppKit lays out a visible window.
        let screen = try XCTUnwrap(NSScreen.main).visibleFrame
        let window = NSWindow(
            contentRect: NSRect(x: screen.minX + 40, y: screen.minY + 40, width: embedded ? 610 : 980, height: 770),
            styleMask: [.titled],
            backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: page.environment(Session(accounts: [])).environment(\.jira, state))
        window.contentView = host
        window.orderFrontRegardless()
        defer { window.close() }
        func views<V: NSView>(_ v: NSView, _: V.Type) -> [V] {
            ((v as? V).map { [$0] } ?? []) + v.subviews.flatMap { views($0, V.self) }
        }
        func settle(_ done: () -> Bool) async throws {
            for _ in 0..<200 where !done() {
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(25))
            }
            XCTAssertTrue(done())
            // The thread's height reaches the page a turn after its rows are measured.
            for _ in 0..<8 {
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(25))
            }
        }
        func count() -> Int { store.issue?.fields.comment?.comments.count ?? 0 }
        try await settle { count() == 40 && views(host, CommentThreadView.self).first?.unmeasured == 0 }
        XCTAssertTrue(window.occlusionState.contains(.visible))
        let thread = try XCTUnwrap(views(host, CommentThreadView.self).first)
        let scroll = try XCTUnwrap(thread.enclosingScrollView)
        let clip = scroll.contentView
        func top() -> CGFloat { thread.convert(clip.bounds, from: clip).minY }

        // Into the middle of the thread, and the first whole row there.
        clip.setBoundsOrigin(NSPoint(x: clip.bounds.minX, y: clip.bounds.minY + thread.bounds.midY - top()))
        scroll.reflectScrolledClipView(clip)
        try await settle { thread.unmeasured == 0 }
        XCTAssertEqual(top(), thread.bounds.midY, accuracy: 1)
        func rows() -> [CommentRowView] { views(thread, CommentRowView.self).filter { !$0.isHidden } }
        let read = try XCTUnwrap(rows().filter { $0.frame.minY >= top() }.min { $0.frame.minY < $1.frame.minY })
        var id = try XCTUnwrap(read.key?.id)
        var place = read.frame.minY - top()

        // Where the row is at the end of every pass of the run loop, after AppKit's layout and drawing: it must not
        // be seen anywhere else on the way, not only end up in place.
        var readingBody: DescriptionTextView?
        func position() -> CGFloat {
            if let readingBody { return -readingBody.convert(clip.bounds, from: clip).minY }
            return rows().first { $0.key?.id == id }.map { $0.frame.minY - top() } ?? .infinity
        }
        // A pass can end with the page already shorter and the clip clamped to its new end, but the thread not yet
        // moved: SwiftUI leaves that to its next layout, and AppKit sends nothing to the screen in between. Count
        // a pass only when the layers on screen, the presentation layers, have the row where the views have it
        // (CON-477).
        func onScreen() -> Bool {
            let view: NSView? = readingBody ?? rows().first { $0.key?.id == id }
            guard let row = view?.layer, let page = clip.layer, let shownRow = row.presentation(),
                let shownPage = page.presentation()
            else { return true }
            let laid = row.convert(row.bounds, to: page).minY - page.bounds.minY
            let shown = shownRow.convert(shownRow.bounds, to: shownPage).minY - shownPage.bounds.minY
            return abs(laid - shown) < 0.5
        }
        var seen: [CGFloat] = []
        let watch = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue, true, .max) {
            _, _ in
            MainActor.assumeIsolated {
                if onScreen() { seen.append(position()) }
            }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), watch, .commonModes)
        defer { CFRunLoopRemoveObserver(CFRunLoopGetMain(), watch, .commonModes) }
        func verify(_ name: String, manual: Bool = false, _ change: (inout OutsideStub.Jira) -> Void) async throws {
            seen = []
            let before = store.shown
            OutsideStub.jira.withLock { j in
                change(&j)
                j.updated = "2026-12-30T11:00:\(10 + before).000+0000"
            }
            if manual {
                await store.refreshIssue(state, key: "QA-1")
            } else if oauth {
                await store.check(state, key: "QA-1", children: true)
            } else {
                NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
            }
            try await settle { store.shown > before && thread.unmeasured == 0 }
            let scenario = "\(name), preview=\(embedded), newest=\(newest)"
            XCTAssertEqual(thread.frame.height, thread.height, accuracy: 0.5, scenario)
            XCTAssertGreaterThan(seen.count, 5, scenario)
            XCTAssertEqual(seen.min() ?? -1, place, accuracy: 0.5, scenario)
            XCTAssertEqual(seen.max() ?? -1, place, accuracy: 0.5, scenario)
            XCTAssertEqual(position(), place, accuracy: 0.5, scenario)
        }
        try await verify("arrival") { $0.comments = 41 }
        XCTAssertEqual(thread.comments.first?.id, newest ? "41" : "1")
        guard oauth else { return }
        try await verify("arrival on manual refresh", manual: true) { $0.comments = 42 }
        try await verify("description grows") { $0.paragraphs = 90 }
        XCTAssertNotNil(store.issue?.fields.description)
        try await verify("description shrinks and comments arrive") {
            $0.paragraphs = 1
            $0.comments = 44
        }
        try await verify("edit above") { $0.long = newest ? 43 : 2 }
        try await verify("delete above") { $0.removed = $0.long }
        try await verify("remove description and add children") {
            $0.paragraphs = 0
            $0.children = (3...302).map { "QA-\($0)" }  // more than the window holds: their rows are lazy (CON-503)
        }
        try await verify("multiline title") { $0.summary = String(repeating: "A longer title ", count: 15) }
        // Remove the partially visible comment itself. The first whole row must stay at its own offset.
        let currentY = try XCTUnwrap(rows().first { $0.key?.id == id }).frame.minY
        let earlier = try XCTUnwrap(rows().filter { $0.frame.minY < currentY }.max { $0.frame.minY < $1.frame.minY })
        let removed = try XCTUnwrap(earlier.key.flatMap { Int($0.id) })
        clip.setBoundsOrigin(NSPoint(x: clip.bounds.minX, y: clip.bounds.minY + earlier.frame.minY + 12 - top()))
        scroll.reflectScrolledClipView(clip)
        try await settle { thread.unmeasured == 0 }
        place = try XCTUnwrap(rows().first { $0.key?.id == id }).frame.minY - top()
        XCTAssertGreaterThan(place, 0)
        try await verify("delete partially visible comment") { $0.removed = removed }

        // AppKit would normally pin the viewport to the document end. Hold the text instead.
        clip.scroll(
            to: NSPoint(
                x: clip.bounds.minX,
                y: try XCTUnwrap(scroll.documentView).frame.height - clip.bounds.height + scroll.contentInsets.bottom))
        scroll.reflectScrolledClipView(clip)
        try await settle { thread.unmeasured == 0 }
        let last = try XCTUnwrap(rows().filter { $0.frame.minY >= top() }.min { $0.frame.minY < $1.frame.minY })
        id = try XCTUnwrap(last.key?.id)
        place = last.frame.minY - top()
        try await verify("arrival at the end") { $0.comments = 45 }
        try await verify("grow above the end") { $0.paragraphs = 90 }
        try await verify("shrink above the end") { $0.paragraphs = 0 }
        // SwiftUI can scroll again after AppKit has already kept the row in place (CON-462).
        if newest {
            try await verify("description grows and comments arrive at the end") {
                $0.paragraphs = 90
                $0.comments = 59
            }
            try await verify("description shrinks and comments disappear at the end") {
                $0.paragraphs = 0
                $0.comments = 49
            }
        }

        // A refresh at the very top must leave the page there even if the first comment is visible.
        clip.scroll(to: NSPoint(x: clip.bounds.minX, y: -scroll.contentInsets.top))
        scroll.reflectScrolledClipView(clip)
        let start = clip.bounds.minY
        for paragraphs in [12, 90] {
            let before = store.shown
            OutsideStub.jira.withLock {
                $0.paragraphs = paragraphs
                $0.summary = "first"
                $0.comments = 46
                $0.updated = "2026-12-30T11:00:\(10 + before).000+0000"
            }
            await store.check(state, key: "QA-1", children: true)
            try await settle { store.shown > before }
            XCTAssertEqual(clip.bounds.minY, start, accuracy: 0.5)
        }

        // While reading the description, changes to the title above and comments below must leave the text still.
        readingBody = try XCTUnwrap(views(host, DescriptionTextView.self).first { $0.frame.height > 1200 })
        clip.setBoundsOrigin(NSPoint(x: clip.bounds.minX, y: clip.bounds.minY + 650 + position()))
        scroll.reflectScrolledClipView(clip)
        try await settle { thread.unmeasured == 0 }
        place = -650
        try await verify("new comment below description") { $0.comments = 47 }
        try await verify("title wraps above description") {
            $0.summary = String(repeating: "A longer title ", count: 15)
        }
        try await verify("title shrinks above description") { $0.summary = "first" }
    }
}

/// A Cloud site whose one epic, QA-1, changes between requests.
private final class OutsideStub: StubProtocol {
    struct Jira {
        var (updated, summary, subtask) = ("2026-12-30T10:00:00.000+0000", "first", "sub")
        var children: [String] = []
        var comments = 0
        var paragraphs = 0
        var long = 0
        var removed = 0
        var counts: [String] = []
        var lists: [String] = []
        var requests: [String] = []
        var relatedSearches = 0
        var holdStamp = false
        var reply: Reply?
        var refused = false
        var gone = false
        var signedIn = true
        var (files, refusedFiles) = ([String](), Set<String>())
        /// The answer to the next upload, or to the next request for the full record, waits for the test.
        var (holdFiles, holdIssue) = (false, false)
        /// Requests for the full record, for the stamp and for the children.
        var (loads, stamps, childSearches) = (0, 0, 0)
    }
    // One suspended URLProtocol response, handed to the test exactly once under the lock.
    struct Reply: @unchecked Sendable {
        let send: () -> Void
    }
    static var waiting: Bool { jira.withLock { $0.reply != nil } }
    static func take() -> Reply? {
        jira.withLock { j in
            defer { j.reply = nil }
            return j.reply
        }
    }
    static func release() { take()?.send() }
    /// When the issue changed last, with so many files.
    static func time(of files: Int) -> String { "2026-12-30T10:00:\(files < 10 ? "0" : "")\(files).000+0000" }
    static let jira = Mutex(Jira())
    static let cloud = UUID()
    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host() == "outside.atlassian.net"
            || request.url?.path().hasPrefix("/ex/jira/\(cloud.uuidString.lowercased())/") == true
    }

    override func startLoading() {
        let url = request.url!
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let fields = query.first { $0.name == "fields" }?.value ?? ""
        let stamp = fields == "updated,watches,subtasks,issuelinks"
        let (status, body): (Int, String) = Self.jira.withLock { j in
            let type =
                #""status":{"id":"1","name":"To Do","statusCategory":{"key":"new","name":"To Do"}},"issuetype":{"id":"2","name":"Epic","hierarchyLevel":1}"#
            let oauth = url.host() == "api.atlassian.com"
            func file(_ name: String) -> String {
                #"{"id":"file-\#(name)","filename":"\#(name)","size":4,"created":"\#(j.updated)","content":"https://outside.atlassian.net/file/\#(name)"}"#
            }
            if request.httpMethod == "POST", url.path().hasSuffix("/issue/QA-1/attachments") {
                let name = String(decoding: sent, as: UTF8.self).firstMatch(of: /filename="(.*?)"/).map { String($0.1) }
                guard let name, !j.refusedFiles.contains(name) else {
                    return (413, #"{"errorMessages":["Too large"]}"#)
                }
                j.files.append(name)
                j.updated = Self.time(of: j.files.count)
                return (200, "[\(file(name))]")
            }
            if url.path().contains("/issue/QA-1") {
                let name = fields.hasPrefix("summary,") ? "issue" : "more"
                j.requests.append(stamp ? "stamp" : url.lastPathComponent == "QA-1" ? name : url.lastPathComponent)
            }
            if url.path().hasSuffix("/myself") {
                j.requests.append("myself")
                return j.signedIn ? (200, #"{"accountId":"me","displayName":"Me"}"#) : (401, "{}")
            }
            if url.path().hasSuffix("/approximate-count") {
                j.counts.append(oauth ? "oauth" : "token")
                return (200, #"{"count":1}"#)
            }
            if url.path().hasSuffix("/issue/QA-1"), stamp || fields.hasPrefix("summary,") {
                if stamp { j.stamps += 1 } else { j.loads += 1 }
                if j.refused { return (403, "{}") }
                guard !j.gone else { return (404, "{}") }
                let moved =
                    #""updated":"\#(j.updated)","subtasks":[{"id":"2","key":"QA-2","fields":{"summary":"\#(j.subtask)"}}]"#
                let paragraph =
                    #"{"type":"paragraph","content":[{"type":"text","text":"A paragraph above the comments."}]}"#
                let body = Array(repeating: paragraph, count: j.paragraphs).joined(separator: ",")
                let description = j.paragraphs == 0 ? "null" : #"{"type":"doc","version":1,"content":[\#(body)]}"#
                let rest =
                    stamp
                    ? ""
                    : #","description":\#(description),"summary":"\#(j.summary)",\#(type),"attachment":[\#(j.files.map(file).joined(separator: ","))],"comment":{"comments":[],"total":\#(j.comments - (j.removed == 0 ? 0 : 1))}"#
                return (200, #"{"id":"1","key":"QA-1","fields":{\#(moved)\#(rest)}}"#)
            }
            if url.path().hasSuffix("/issue/QA-1/comment") {
                let rows = (1...max(1, j.comments)).prefix(j.comments).filter { $0 != j.removed }.map { n in
                    let at = "2026-12-01T10:\(n < 10 ? "0" : "")\(n):00.000+0000"
                    let text = String(repeating: "Comment \(n) says a few words. ", count: n == j.long ? 35 : 1 + n % 5)
                    return
                        #"{"id":"\#(n)","created":"\#(at)","updated":"\#(at)","body":{"type":"doc","version":1,"content":[{"type":"paragraph","content":[{"type":"text","text":"\#(text)"}]}]}}"#
                }
                return (
                    200,
                    #"{"comments":[\#(rows.joined(separator: ","))],"total":\#(j.comments - (j.removed == 0 ? 0 : 1))}"#
                )
            }
            if url.path().hasSuffix("/search/jql") {
                let jql = query.first { $0.name == "jql" }?.value ?? ""
                if jql.contains("large") {
                    if fields == "key" {
                        j.lists.append("keys")
                        let keys = (1...60).map { #"{"key":"QA-\#($0)"}"# }
                        return (200, #"{"issues":[\#(keys.joined(separator: ","))],"isLast":true}"#)
                    }
                    let delta = jql.contains("lastViewed")
                    let next = query.contains { $0.name == "nextPageToken" }
                    j.lists.append(delta ? "delta" : "page")
                    let rows = (delta ? 21...21 : next ? 51...60 : 1...50).map { n in
                        #"{"id":"\#(n)","key":"QA-\#(n)","fields":{"summary":"\#(delta ? "edited" : "old")",\#(type)}}"#
                    }
                    let end = delta || next ? #""isLast":true"# : #""nextPageToken":"more","isLast":false"#
                    return (200, #"{"issues":[\#(rows.joined(separator: ","))],\#(end)}"#)
                }
                if jql.contains("mixed") {
                    j.lists.append(oauth ? "oauth" : "token")
                    let id = oauth ? "8" : "9"
                    let row =
                        #"{"id":"\#(id)","key":"QA-\#(id)","fields":{"summary":"\#(j.summary)","updated":"\#(j.updated)",\#(type)}}"#
                    return (200, #"{"issues":[\#(row)],"isLast":true}"#)
                }
                if jql.hasPrefix("issuekey in"), jql.contains("QA-7") {
                    j.relatedSearches += 1
                    return (
                        200,
                        #"{"issues":[{"id":"7","key":"QA-7","fields":{"summary":"related",\#(type)}}],"isLast":true}"#
                    )
                }
                guard jql.hasPrefix("parent in") else { return (200, #"{"issues":[],"isLast":true}"#) }
                j.requests.append("children")
                j.childSearches += 1
                let rows = j.children.map { #"{"id":"\#($0)","key":"\#($0)","fields":{"summary":"child",\#(type)}}"# }
                return (200, #"{"issues":[\#(rows.joined(separator: ","))],"isLast":true}"#)
            }
            return (404, "{}")
        }
        let (upload, issue) = (url.path().hasSuffix("/attachments"), fields.hasPrefix("summary,"))
        if stamp || upload || issue,
            Self.jira.withLock({ j in
                guard stamp ? j.holdStamp : upload ? j.holdFiles : j.holdIssue else { return false }
                if stamp { j.holdStamp = false }
                if issue { j.holdIssue = false }
                j.reply = Reply { [self] in answer(body, status: status) }
                return true
            })
        {
            return
        }
        answer(body, status: status)
    }
}

private final class RefreshStub: StubProtocol {
    static let hosts = ["refresh.atlassian.net", "refresh.invalid"]
    override class func canInit(with request: URLRequest) -> Bool { hosts.contains(request.url?.host() ?? "") }

    override func startLoading() {
        let url = request.url!
        let cloud = url.host() == Self.hosts.first
        let path = url.path()
        if path.contains("/issue/") {
            let key = url.lastPathComponent
            let pagination =
                key == "QA-11" ? #","comment":{"comments":[],"total":1}"# : #","worklog":{"worklogs":[],"total":1}"#
            switch key {
            case "QA-11", "QA-12":
                return answer(issueJSON(key, more: pagination))
            default:
                return answer(#"{"errorMessages":["Missing \#(key)"]}"#, status: 404)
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
            #"{"issues":[{"key":"QA-11"},{"key":"QA-10"},{"key":"QA-9"}],"isLast":true,"total":3}"#,
            status: valid ? 200 : 400)
    }
}
