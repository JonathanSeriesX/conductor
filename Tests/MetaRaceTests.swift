import XCTest

@testable import Conductor

/// Answers the Agile board endpoints of race.atlassian.net from memory, board N's configuration after N tenths of a
/// second, so a test decides which of two picks answers first.
final class BoardStub: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { request.url?.host() == "race.atlassian.net" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let url = request.url!
        let parts = url.pathComponents
        let id = parts.firstIndex(of: "board").flatMap { Int(parts[$0 + 1]) } ?? 0
        let body =
            switch parts.last {
            case "configuration":
                #"{"type":"kanban","columnConfig":{"columns":[{"name":"Board \#(id)","statuses":[{"id":"1"}]}]}}"#
            case "quickfilter": #"{"values":[]}"#
            default: #"{"issues":[],"total":0,"startAt":0,"maxResults":100}"#
            }
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
        nonisolated(unsafe) let me = self
        DispatchQueue.global().asyncAfter(deadline: .now() + (parts.last == "configuration" ? Double(id) / 10 : 0)) {
            me.client?.urlProtocol(me, didReceive: response, cacheStoragePolicy: .notAllowed)
            me.client?.urlProtocol(me, didLoad: Data(body.utf8))
            me.client?.urlProtocolDidFinishLoading(me)
        }
    }
}

final class MetaRaceTests: XCTestCase {
    private let client = JiraClient(
        account: Account(site: URL(string: "https://race.atlassian.net")!, email: "e", token: "t"))

    override func setUp() { URLProtocol.registerClass(BoardStub.self) }
    override func tearDown() { URLProtocol.unregisterClass(BoardStub.self) }

    /// Picks board `first`, then `second` while the first's configuration is still out, as the toolbar menu does.
    @MainActor private func pick(_ first: Int, then second: Int) async -> (
        BoardStore, Task<Void, Never>, Task<Void, Never>
    ) {
        let store = BoardStore()
        store.isLoading = false
        store.board = Board(id: first, name: "\(first)", type: "kanban")
        let a = Task { await store.loadBoard(client) }
        while !store.isLoading { await Task.yield() }
        store.board = Board(id: second, name: "\(second)", type: "kanban")
        let b = Task { await store.loadBoard(client) }
        return (store, a, b)
    }

    @MainActor func testALateAnswerForABoardPickedBeforeDoesNotLand() async {
        let (store, a, b) = await pick(5, then: 1)
        await b.value
        XCTAssertEqual(store.config?.columnConfig.columns.first?.name, "Board 1")
        XCTAssertFalse(store.isLoading)
        await a.value
        XCTAssertEqual(store.config?.columnConfig.columns.first?.name, "Board 1", "board 5's late configuration landed")
        XCTAssertNil(store.error)
    }

    @MainActor func testAnEarlierPickAnsweringFirstLeavesTheSpinnerToTheNewerOne() async {
        let (store, a, b) = await pick(1, then: 5)
        await a.value
        XCTAssertNil(store.config, "board 1's configuration landed under board 5")
        XCTAssertTrue(store.isLoading, "board 1's load cleared the spinner while board 5's was still out")
        await b.value
        XCTAssertEqual(store.config?.columnConfig.columns.first?.name, "Board 5")
        XCTAssertFalse(store.isLoading)
    }
}

/// CON-306 on the testers' 1512×982 screen: menu bar to y 949, Dock up to y 54 (AppKit's y, up).
final class WindowFitTests: XCTestCase {
    private let visible = CGRect(x: 0, y: 54, width: 1512, height: 895)

    func testAWindowInsideTheFreeAreaStaysAsItIs() {
        let f = CGRect(x: 300, y: 100, width: 640, height: 600)
        XCTAssertEqual(WindowFit.fitted(f, in: visible, minHeight: 600), f)
        XCTAssertEqual(WindowFit.cascaded(f, from: [], in: visible, step: 28, minHeight: 600), f)
    }

    /// Tester D: a New Issue window at (14, 322) from the top grew to 653 pt after a clone, its bottom at 975.
    func testANewIssueWindowGrownUnderTheDockMovesUpWhole() {
        let grown = CGRect(x: 14, y: 982 - 322 - 653, width: 640, height: 653)
        let f = WindowFit.fitted(grown, in: visible, minHeight: grown.height)
        XCTAssertEqual(f, CGRect(x: 14, y: 54, width: 640, height: 653))
    }

    /// Tester A: an issue window 820 tall cascaded to 135 from the top, 27 pt under the Dock.
    func testAnIssueWindowUnderTheDockShrinksKeepingItsCascadedTop() {
        let stepped = CGRect(x: 40, y: 982 - 135 - 820, width: 980, height: 820)
        let f = WindowFit.fitted(stepped, in: visible, minHeight: 508)
        XCTAssertEqual(f.maxY, stepped.maxY, "the cascade's offset was lost")
        XCTAssertEqual(f.minY, visible.minY)
        XCTAssertEqual(f.minX, 40)
    }

    func testAnIssueWindowAtItsLeastHeightMovesUpInstead() {
        let low = CGRect(x: 40, y: 0, width: 980, height: 540)  // 486 pt above the Dock
        XCTAssertEqual(WindowFit.fitted(low, in: visible, minHeight: 508), CGRect(x: 40, y: 54, width: 980, height: 508))
    }

    func testTallerThanTheFreeAreaKeepsTheTitleBarBelowTheMenuBar() {
        let tall = CGRect(x: 14, y: 0, width: 640, height: 960)
        let f = WindowFit.fitted(tall, in: visible, minHeight: tall.height)
        XCTAssertEqual(f.maxY, visible.maxY)
        XCTAssertEqual(f.height, 960)
    }

    func testOffTheRightEdgeComesBackLeftEdgeFirst() {
        let f = WindowFit.fitted(CGRect(x: 1200, y: 100, width: 640, height: 500), in: visible, minHeight: 500)
        XCTAssertEqual(f.maxX, visible.maxX)
        let wide = WindowFit.fitted(CGRect(x: 100, y: 100, width: 1600, height: 500), in: visible, minHeight: 500)
        XCTAssertEqual(wide.minX, visible.minX)
    }

    /// Tester D: every window of a ⌘N burst opened at the same spot under the Dock.
    func testANewIssueBurstCascadesInsideTheFreeAreaOnNoOtherWindow() {
        let spot = CGRect(x: 14, y: 982 - 322 - 653, width: 640, height: 653)
        var placed: [CGRect] = []
        for _ in 0..<5 {
            let f = WindowFit.cascaded(spot, from: placed, in: visible, step: 28, minHeight: spot.height)
            XCTAssertTrue(visible.contains(f), "\(f) leaves the free area")
            XCTAssertFalse(WindowFit.covers(f, placed), "\(f) lies on another window")
            XCTAssertEqual(f.size, spot.size)
            placed.append(f)
        }
    }

    func testACascadeWithEverySpotTakenEnds() {
        let f = CGRect(x: 0, y: 54, width: 1512, height: 895)
        XCTAssertEqual(WindowFit.cascaded(f, from: [f], in: visible, step: 28, minHeight: f.height), f)
    }
}
/// The Composer's per-keystroke work on a long text (CON-315): the mention query reads only the caret's last
/// characters and the sizing text stops once it is past the box's height, with the results the whole text gave.
final class ComposerLongTextTests: XCTestCase {
    /// The query as it was found before: the pattern over all the text before the caret.
    private func whole(_ head: Substring, _ known: [String]) -> String? {
        guard let m = head.firstMatch(of: /@([\p{L}\p{N}][\p{L}\p{N} .'-]{0,30})$/) else { return nil }
        let name = String(m.1)
        return known.contains(where: { name.hasPrefix($0 + " ") || name == $0 }) ? nil : name
    }

    func testTheMentionQueryMatchesTheWholeTextsAnswer() {
        let long = String(repeating: "Steps to reproduce, café 🙂 ünïcödé\r\n", count: 900)  // over 31 000 characters
        let tails = [
            "", "@", "@a", "@Ann", "@Ann Lee", "@Ann Lee ", "@Ann Lee x", "hi @Zoë O'Neil-Smith", "e-mail a@b.c",
            "@" + String(repeating: "a", count: 31), "@" + String(repeating: "a", count: 32),
            "@x " + String(repeating: "b", count: 29), "@x @y", "@😀", "@Ann\n", "@1 2 3", "@@Bob", "x@Bob",
        ]
        for tail in tails {
            for known in [[], ["Ann Lee"], ["Bob", "Zoë O'Neil-Smith"]] {
                for text in [tail, long + tail] {
                    let head = text[...]
                    XCTAssertEqual(Composer.mentionQuery(before: head, known: known), whole(head, known), "\(tail) \(known)")
                }
            }
        }
        XCTAssertEqual(Composer.mentionQuery(before: (long + "@Ann Le")[...], known: ["Ann Lee"]), "Ann Le")
        XCTAssertNil(Composer.mentionQuery(before: (long + "@Ann Lee ")[...], known: ["Ann Lee"]))
    }

    func testTheMentionQueryBeforeACaretMidText() {
        let text = String(repeating: "x\n", count: 16_000) + "@Ann" + String(repeating: " tail", count: 2_000)
        let caret = text.range(of: "@Ann")!.upperBound
        XCTAssertEqual(Composer.mentionQuery(before: text[..<caret], known: [String]()), "Ann")
    }

    func testTheSizingTextKeepsAShortOrUnbrokenTextWhole() {
        XCTAssertEqual(Composer.sizingText("", maxHeight: 420), "")
        XCTAssertEqual(Composer.sizingText("one\ntwo", maxHeight: 420), "one\ntwo")
        let lines = String(repeating: "line\n", count: 42)  // 42 breaks: the cut needs 43 for 420 pt
        XCTAssertEqual(Composer.sizingText(lines, maxHeight: 420), lines)
        let unbroken = String(repeating: "word ", count: 7_000)
        XCTAssertEqual(Composer.sizingText(unbroken, maxHeight: 420), unbroken)
    }

    func testTheSizingTextOfALongTextReachesPastTheMaxHeight() {
        let text = String(repeating: "Paragraph café 🙂\r\n\n", count: 1_800)  // over 31 000 characters
        for maxHeight: CGFloat in [260, 420] {
            let cut = Composer.sizingText(text, maxHeight: maxHeight)
            XCTAssertTrue(text.hasPrefix(cut))
            XCTAssertLessThan(cut.count, 1_000)
            // Each line at least 10 pt high: more than maxHeight in all.
            let lines = cut.utf8.filter { $0 == 0x0A }.count
            XCTAssertGreaterThan(CGFloat(lines) * 10, maxHeight)
            // Ends on a line feed, never half a "\r\n" (whose lone "\r" would fail hasPrefix above).
            XCTAssertEqual(cut.utf8.last, 0x0A)
        }
    }
}
