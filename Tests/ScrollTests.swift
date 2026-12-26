import XCTest

@testable import Conductor

final class ScrollTests: XCTestCase {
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
        for code: UInt16 in [36, 76, 49] { XCTAssertEqual(try travel(code), .again) }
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
}
