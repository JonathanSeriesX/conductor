import AppKit
import XCTest

@testable import Conductor

@MainActor final class AccessibilityTests: XCTestCase {
    private var said: [String] = []
    private var sink: ((String) -> Void)?

    override func setUp() async throws {
        sink = Speech.sink
        Speech.sink = { [unowned self] in said.append($0) }
    }

    override func tearDown() async throws {
        if let sink { Speech.sink = sink }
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

    func testARefusedWriteSaysTheIssueAndJirasReasonAndACancelledOneNothing() throws {
        let writes = OutgoingWrites(defaults: try XCTUnwrap(UserDefaults(suiteName: "AccessibilityTests")))
        writes.refused(["QA-14"], Refusal(), owner: nil)
        writes.refused(["QA-15"], CancellationError(), owner: nil)
        writes.refused(["QA-16"], URLError(.cancelled), owner: nil)
        XCTAssertEqual(said, ["QA-14 — Field 'priority' cannot be set."])
    }
}
