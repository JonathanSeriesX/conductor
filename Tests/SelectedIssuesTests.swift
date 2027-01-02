import XCTest

@testable import Conductor

@MainActor
final class SelectedIssuesTests: XCTestCase {
    private func account(_ site: String) -> AccountState {
        AccountState(account: Account(site: URL(string: "https://\(site).invalid")!, email: "e", token: "t"))
    }

    private func row(_ n: Int, in state: AccountState, summary: String = "row") throws -> ListRow {
        let json = issueJSON("QA-\(n)", id: "\(n)", summary: summary)
        return ListRow(issue: try JSONDecoder().decode(Issue.self, from: Data(json.utf8)), state: state)
    }

    func testSameKeyOnTwoSitesKeepsPickOrderAndBothDestinations() throws {
        let a = account("one")
        let b = account("two")
        let first = try row(14, in: a, summary: "First")
        let second = try row(14, in: b, summary: "Second")
        let store = IssueListStore()
        store.rows = [second, first]
        store.keep([first.target])
        let ids: Set = [first.target, second.target]
        let preview = try XCTUnwrap(SelectedIssues(store: store, selection: ids, accounts: [b, a]))
        XCTAssertEqual(preview.tickets.map(\.summary), ["First", "Second"])
        XCTAssertEqual(
            preview.links.map(\.absoluteString),
            ["https://one.invalid/browse/QA-14", "https://two.invalid/browse/QA-14"])
        store.keep(ids)
        store.keep([second.target])
        XCTAssertEqual(store.orderedSelection(ids), [second.target, first.target])
    }

    func testRangeUsesOutlineOrderAndKeepsAllLinksBeyondArtworkCap() throws {
        let site = account("one")
        let store = IssueListStore()
        store.rows = try (1...22).map { try row($0, in: site) }
        let outline = store.displayRows(toggled: store.toggled).map(\.row.target)
        let ids = Set(outline)
        store.keep(ids)
        store.rows.reverse()
        let preview = try XCTUnwrap(SelectedIssues(store: store, selection: ids, accounts: [site]))
        XCTAssertEqual(preview.tickets.map(\.id), outline)
        XCTAssertEqual(preview.links.count, 22)
        XCTAssertEqual(preview.links.map(\.lastPathComponent), outline.map(\.key))
    }

    func testRestoredSelectionUsesCacheAndNeverOffersPartialCopy() throws {
        let a = account("one")
        let b = account("two")
        let store = IssueListStore()
        let cached = try row(14, in: a, summary: "Remembered")
        a.peek["QA-14"] = cached.issue
        let absent = IssueTarget(accountID: b.id, key: "QA-17")
        let ids: Set = [cached.target, absent]
        let restored = try XCTUnwrap(SelectedIssues(store: store, selection: ids, accounts: [b, a]))
        XCTAssertEqual(restored.tickets.map(\.summary), ["Remembered", ""])
        XCTAssertEqual(restored.links.count, 2)
        XCTAssertNil(SelectedIssues(store: store, selection: ids, accounts: [a]))
    }
}
