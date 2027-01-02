import CryptoKit
import Synchronization
import XCTest

@testable import Conductor

/// Answers reload.atlassian.net: every search is the same three issues, summarised as `summary` says now.
final class ReloadStub: StubProtocol {
    static let summary = Mutex("s")
    /// How many searches were asked for.
    static let searches = Mutex(0)

    override class func canInit(with request: URLRequest) -> Bool { request.url?.host() == "reload.atlassian.net" }

    override func startLoading() {
        let s = Self.summary.withLock { $0 }
        if request.url!.lastPathComponent == "jql" { Self.searches.withLock { $0 += 1 } }
        let issues = (1...3).map {
            issueJSON("R-\($0)", id: "\($0)", summary: s, more: #","updated":"2026-10-05T09:00:0\#(9 - $0).000+0000""#)
        }
        let body =
            request.url!.lastPathComponent == "approximate-count"
            ? #"{"count":3}"# : #"{"issues":[\#(issues.joined(separator: ","))],"isLast":true}"#
        answer(body)
    }
}

final class PerfTests: XCTestCase {
    override func setUp() { URLProtocol.registerClass(ReloadStub.self) }
    override func tearDown() { URLProtocol.unregisterClass(ReloadStub.self) }

    /// Jira's dates read by hand are the formatters' dates to the bit, in every form Jira writes; anything else is
    /// left to the formatters.
    func testFastDateMatchesTheFormatters() throws {
        let jira = DateFormatter()
        jira.locale = Locale(identifier: "en_US_POSIX")
        jira.dateFormat = "yyyy-MM-dd'T'HH:mm:ss.SSSZ"
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        var g = SystemRandomNumberGenerator()
        var samples = [
            "2026-10-05T09:56:55.551+0300", "2026-10-05T09:56:55.551Z", "2024-02-29T23:59:59.999-1130",
            "2000-01-01T00:00:00.000+0000", "1970-01-01T00:00:00.000Z", "2099-12-31T23:59:59.001+1400",
        ]
        for _ in 0..<5000 {
            let offset = ["+0000", "+0300", "-0800", "+0530", "-0330", "+1245", "Z"].randomElement(using: &g)!
            samples.append(
                String(
                    format: "%04d-%02d-%02dT%02d:%02d:%02d.%03d%@", Int.random(in: 1971...2100, using: &g),
                    Int.random(in: 1...12, using: &g), Int.random(in: 1...28, using: &g),
                    Int.random(in: 0...23, using: &g), Int.random(in: 0...59, using: &g),
                    Int.random(in: 0...59, using: &g), Int.random(in: 0...999, using: &g), offset))
        }
        for s in samples {
            let want = try XCTUnwrap(jira.date(from: s) ?? iso.date(from: s), s)
            XCTAssertEqual(JiraClient.fastDate(s), want, s)
        }
        XCTAssertEqual(
            JiraClient.fastDate("2026-10-05T09:56:55.551+03:00"), JiraClient.fastDate("2026-10-05T09:56:55.551+0300"))
        for bad in [
            "", "2026-10-05", "2026-10-05T09:56:55+0300", "2026-13-05T09:56:55.551+0300",
            "2026-02-30T09:56:55.551+0300", "2026-10-05T24:00:00.000Z", "2026-10-05T09:56:60.000Z",
            "2026-10-05T09:56:55.551", "2026-10-05T09:56:55.551+03", "2026-10-05T09:56:55.55Z+0300",
            "2026-10-05 09:56:55.551+0300", "2026-1O-05T09:56:55.551Z", "2026-10-05T09:56:55.551Zé",
        ] {
            XCTAssertNil(JiraClient.fastDate(bad), bad)
        }
    }

    /// A person keeps the avatar the app draws, a project its 48x48 or none, as before; the other sizes are not kept.
    func testAvatarsKeepOnlyTheSizeDrawn() throws {
        let sizes = { (s: [String]) in
            "{" + s.map { #""\#($0)":"https://x.atlassian.net/a/\#($0)""# }.joined(separator: ",") + "}"
        }
        let user = { (s: [String]?) in
            try JSONDecoder().decode(
                JiraUser.self,
                from: Data(
                    #"{"accountId":"1","displayName":"A"\#(s.map { #","avatarUrls":"# + sizes($0) } ?? "")}"#.utf8))
        }
        let project = { (s: [String]) in
            try JSONDecoder().decode(
                Project.self, from: Data(#"{"id":"1","key":"P","name":"P","avatarUrls":\#(sizes(s))}"#.utf8))
        }
        let all = ["16x16", "24x24", "32x32", "48x48"]
        XCTAssertEqual(try user(all).avatar?.lastPathComponent, "48x48")
        XCTAssertEqual(try user(all).avatarUrls?.count, 1)
        XCTAssertEqual(try user(["24x24"]).avatar?.lastPathComponent, "24x24")
        XCTAssertNil(try user(nil).avatarUrls)
        XCTAssertNil(try user([]).avatar)
        XCTAssertEqual(try project(all).avatar?.lastPathComponent, "48x48")
        XCTAssertNil(try project(["24x24"]).avatar)
        let saved = try JSONDecoder().decode(JiraUser.self, from: JSONEncoder().encode(user(all)))
        XCTAssertEqual(saved, try user(all))
    }

    /// A text opens for editing and is saved in time that grows with its length, whether in many lines or in one: each
    /// mark once cost eight searches of the rest of its line (CON-482).
    func testMarkdownConvertsInTimeThatGrowsWithItsLength() {
        let lines =
            "## Notes\n\n**Note:** run `make` at 0 */4 * * *, see [docs](https://x.y/a_(b)) and snake_case.\n\n- a *b*\n  - c\n\n| a | b |\n| --- | --- |\n| **c** | `d` |\n\n"
        for text in [lines, "word **bold** and *it* a*b `c` [l](https://x.y) 2 * 3, "] {
            func time(_ copies: Int) -> Duration {
                let markdown = String(repeating: text, count: copies)
                return (0..<3).map { _ in
                    ContinuousClock().measure {
                        var mentions: [String: String] = [:]
                        _ = ADFNode.document(markdown: markdown).markdown(mentions: &mentions)
                    }
                }.min()!
            }
            let (short, long) = (time(100), time(1000))
            XCTAssertLessThan(long, short * 30, "ten times the text took \(long / short) times as long")
        }
    }

    /// The names of the files already on disk do not change.
    func testHashIsTheSameHex() {
        for s in ["", "a", "list-assignee = currentUser()", "https://x.atlassian.net/avatar/1?size=48"] {
            XCTAssertEqual(
                DiskCache.hash(s),
                SHA256.hash(data: Data(s.utf8)).prefix(10).map { String(format: "%02x", $0) }.joined())
        }
    }

    /// Accounts' rows merged in one pass are the stable sort of them all, ties in account order; an account out of
    /// order still comes out sorted.
    @MainActor func testMergeInOnePassMatchesTheStableSort() throws {
        let states = ["a", "b", "c"].map {
            AccountState(account: Account(site: URL(string: "https://\($0).atlassian.net")!, email: "e", token: "t"))
        }
        let decoder = states[0].client.decoder
        var g = SystemRandomNumberGenerator()
        func rows(_ st: AccountState, _ n: Int) throws -> [ListRow] {
            try (0..<n).map { i in
                let second = String(format: "%02d", Int.random(in: 0...9, using: &g))
                let issue = try decoder.decode(
                    Issue.self,
                    from: Data(
                        issueJSON(
                            "\(st.host)-\(i)", id: "\(i)", more: #","updated":"2026-10-05T09:00:\#(second).000Z""#
                        ).utf8))
                return ListRow(issue: issue, state: st)
            }
        }
        for descending in [true, false] {
            let sort = ListFilters.Sort(field: .updated, descending: descending)
            let first: ComparisonResult = descending ? .orderedDescending : .orderedAscending
            let before = { (a: ListRow, b: ListRow) in sort.compare(a.issue, b.issue) == first }
            let shuffled = try [rows(states[0], 60), rows(states[1], 0), rows(states[2], 45), rows(states[1], 30)]
            let ordered = shuffled.map { $0.sorted(by: before) }
            for parts in [ordered, shuffled] {
                XCTAssertEqual(
                    IssueListStore.merge(parts, bound: nil, sort: sort).map(\.id),
                    parts.flatMap { $0 }.sorted(by: before).map(\.id))
            }
            let bound = try XCTUnwrap(ordered[2].last)
            let held = ordered.map { own in
                own.first?.state === bound.state
                    ? own
                    : own.filter {
                        sort.compare($0.issue, bound.issue) != .orderedSame && sort.areInOrder($0.issue, bound.issue)
                    }
            }
            XCTAssertEqual(
                IssueListStore.merge(ordered, bound: bound, sort: sort).map(\.id),
                held.flatMap { $0 }.sorted(by: before).map(\.id))
        }
    }

    /// A reload that brings the same rows keeps the rows on screen, the same objects; one that brings a change shows it.
    @MainActor func testUnchangedReloadKeepsTheRowsAndAChangedOneShows() async {
        ReloadStub.summary.withLock { $0 = "s" }
        let state = AccountState(
            account: Account(site: URL(string: "https://reload.atlassian.net")!, email: "e", token: "t"))
        let store = IssueListStore()
        var filters = ListFilters()
        filters.text = "project = R"
        await store.load(filters, accounts: [state])
        let shown = store.rows
        XCTAssertEqual(shown.map(\.issue.key), ["R-1", "R-2", "R-3"])
        for _ in 0..<2 {
            await store.load(filters, accounts: [state])
            XCTAssertTrue(store.rows.count == 3 && zip(shown, store.rows).allSatisfy { $0 === $1 })
        }
        ReloadStub.summary.withLock { $0 = "changed" }
        await store.load(filters, accounts: [state])
        XCTAssertEqual(store.rows.map(\.issue.fields.summary), ["changed", "changed", "changed"])
        ReloadStub.summary.withLock { $0 = "s" }
        await store.load(filters, accounts: [state])
        XCTAssertEqual(store.rows.map(\.issue.fields.summary), ["s", "s", "s"])
    }

    /// The list's task started again with the same request while its load is under way (SwiftUI does at launch) is
    /// one load; once that has ended, or for another request, it loads again.
    @MainActor func testALoadAskedAgainWhileUnderWayIsOneLoad() async {
        let state = AccountState(
            account: Account(site: URL(string: "https://reload.atlassian.net")!, email: "e", token: "t"))
        let store = IssueListStore()
        var typed = ListFilters()
        typed.text = "project = R"
        let filters = typed
        ReloadStub.searches.withLock { $0 = 0 }
        async let first: () = store.load(filters, accounts: [state], request: 1)
        async let again: () = store.load(filters, accounts: [state], request: 1)
        _ = await (first, again)
        XCTAssertEqual(ReloadStub.searches.withLock { $0 }, 1)
        XCTAssertEqual(store.rows.count, 3)
        XCTAssertFalse(store.isLoading)
        await store.load(filters, accounts: [state], request: 1)
        XCTAssertEqual(ReloadStub.searches.withLock { $0 }, 2)
        async let one: () = store.load(filters, accounts: [state], request: 1)
        async let other: () = store.load(filters, accounts: [state], request: 2)
        _ = await (one, other)
        XCTAssertEqual(ReloadStub.searches.withLock { $0 }, 4)
        store.stopLoading()
        await store.load(filters, accounts: [state], request: 2)
        XCTAssertEqual(ReloadStub.searches.withLock { $0 }, 5)
    }

    /// The preview column's least size is measured once, answered from memory while the page changes, and measured
    /// again once the page has been still; a measurement asks for no further one.
    @MainActor func testTheColumnsLeastSizeIsMeasuredAgainOnlyOnceStill() async throws {
        let kept = KeptMinimum()
        var asked = 0
        let measure = {
            asked += 1
            return CGSize(width: 283, height: 0)
        }
        XCTAssertEqual(kept.least(measure).width, 283)
        XCTAssertEqual(kept.least(measure).width, 283)
        XCTAssertEqual(asked, 1)
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(kept.turn, 0, "the questions of the measuring pass ask for no other")
        XCTAssertEqual(kept.least(measure).width, 283)
        XCTAssertEqual(asked, 1, "a change is answered from memory")
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(kept.turn, 1, "and measured once the page is still")
        _ = kept.least(measure)
        XCTAssertEqual(asked, 2)
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(kept.turn, 1)
    }

    /// An arrow the list has no use for (no rows) ends at the window, as before the list took the arrows as key
    /// equivalents: answered as one again from inside its own key down, it went round until AppKit crashed.
    @MainActor func testAnArrowTheListCannotUseEndsAtTheWindow() throws {
        let window = NSWindow(
            contentRect: NSRect(x: -30_000, y: -30_000, width: 300, height: 200), styleMask: .borderless,
            backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let outline = IssueOutline(frame: NSRect(x: 0, y: 0, width: 300, height: 200))
        outline.addTableColumn(NSTableColumn(identifier: .init("c")))
        window.contentView = outline
        window.makeFirstResponder(outline)
        XCTAssertTrue(window.firstResponder === outline)
        let down = try XCTUnwrap(
            NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [.function, .numericPad], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, characters: "\u{F701}",
                charactersIgnoringModifiers: "\u{F701}", isARepeat: false, keyCode: 125))
        XCTAssertTrue(outline.performKeyEquivalent(with: down))
        let shifted = try XCTUnwrap(
            NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [.shift, .function, .numericPad], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, characters: "\u{F701}",
                charactersIgnoringModifiers: "\u{F701}", isARepeat: false, keyCode: 125))
        XCTAssertFalse(outline.performKeyEquivalent(with: shifted), "Shift and an arrow stay a plain key down")
    }
}
