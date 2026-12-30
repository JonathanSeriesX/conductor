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

    func testARowReadsAsOneSentenceWithStatusAssigneePriorityTypeAndAccount() throws {
        let json = #"""
            {"id":"1","key":"QA-14","fields":{"summary":"Keyboard test",
            "status":{"id":"1","name":"To Do","statusCategory":{"key":"new","name":"To Do"}},
            "issuetype":{"id":"1","name":"Task"},"priority":{"id":"3","name":"Medium"}}}
            """#
        var issue = try JSONDecoder().decode(Issue.self, from: Data(json.utf8))
        XCTAssertEqual(
            issue.spokenLabel(site: "Personal"),
            "QA-14, Keyboard test, To Do, \(String(localized: "Unassigned")), Medium, Task, Personal")
        issue.fields.assignee = try JSONDecoder().decode(
            JiraUser.self, from: Data(#"{"accountId":"1","displayName":"QA Author"}"#.utf8))
        issue.fields.priority = nil
        XCTAssertEqual(issue.spokenLabel(), "QA-14, Keyboard test, To Do, QA Author, Task")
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
