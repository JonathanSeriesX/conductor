import SwiftUI
import XCTest

@testable import Conductor

@MainActor final class IssueCompletionTests: XCTestCase {
    private let done = Status(id: "3", name: "Shipped", statusCategory: .init(key: "done", name: "Done"))

    private func issue(_ number: Int = 1) throws -> Issue {
        try JSONDecoder().decode(Issue.self, from: Data(issueJSON("QA-\(number)", id: String(number)).utf8))
    }

    func testOnlyEnteringTheDoneCategoryPlaysAndOnlyAfterConfirmation() throws {
        for (name, category) in [("To Do", "new"), ("In Progress", "indeterminate"), ("Blocked", "custom")] {
            let writes = IssueWrites()
            var ticks = 0
            writes.completionHaptic = { ticks += 1 }
            var row = try issue()
            let old = Status(id: "2", name: name, statusCategory: .init(key: category, name: name))
            row.fields.status = old
            let finish = writes.stage(row, \.fields.status, done)
            let cue = try XCTUnwrap(writes.closing[row.key])
            XCTAssertEqual(cue.previous, old)
            XCTAssertNil(cue.start)
            XCTAssertNil(IssueWrites().closing[row.key])
            writes.overlay(&row)
            XCTAssertEqual(row.fields.status, done)
            XCTAssertEqual(ticks, 0)
            XCTAssertNil(finish(true))
            XCTAssertEqual(ticks, 1)
            if !Motion.reduced { XCTAssertNotNil(cue.start) }
            writes.rebase(row)
            writes.overlay(&row)
            let other = Status(id: "4", name: "Archived", statusCategory: done.statusCategory)
            XCTAssertNil(writes.stage(row, \.fields.status, other)(true))
            XCTAssertTrue(cue.ended)
            XCTAssertNil(writes.closing[row.key])
            XCTAssertEqual(ticks, 1)
        }
    }

    func testFailedOrSupersededCompletionDoesNotPlay() throws {
        let writes = IssueWrites()
        writes.completionHaptic = { XCTFail("No confirmation for a failed or superseded edit") }
        var row = try issue()
        let old = row.fields.status
        let rejected = writes.stage(row, \.fields.status, done)
        writes.overlay(&row)
        rejected(false)?(&row)
        XCTAssertEqual(row.fields.status, old)
        XCTAssertNil(writes.closing[row.key])
        let first = writes.stage(row, \.fields.status, done)
        writes.overlay(&row)
        let reopen = writes.stage(row, \.fields.status, old)
        XCTAssertNil(first(true))
        XCTAssertNil(reopen(true))
        XCTAssertNil(writes.closing[row.key])
    }

    func testBatchGivesOneTickAndReduceMotionLeavesNoAnimation() async throws {
        let was = Motion.forced
        defer { Motion.forced = was }
        Motion.forced = true
        let writes = IssueWrites()
        var ticks = 0
        writes.completionHaptic = { ticks += 1 }
        let rows = try [issue(), issue(2), issue(3)]
        let job = writes.batch(
            rows, \.fields.status, to: { _ in done }, publish: { _, _ in },
            send: { key, _ in
                if key == "QA-2" { throw URLError(.timedOut) }
            })
        XCTAssertEqual(ticks, 0)
        do {
            try await job()
            XCTFail("Expected the second transition to fail")
        } catch { XCTAssertEqual((error as? URLError)?.code, .timedOut) }
        XCTAssertEqual(ticks, 1)
        XCTAssertTrue(writes.closing.isEmpty)
    }

    func testBoardDropUsesTheStatusJiraConfirmed() async throws {
        let board = BoardStore()
        let state = AccountState(account: Account(site: URL(string: "https://moves.invalid")!, email: "e", token: "t"))
        let row = try issue()
        let column = BoardConfiguration.Column(name: "Released", statuses: [.init(id: done.id)], min: nil, max: nil)
        var ticks = 0
        state.writes.completionHaptic = { ticks += 1 }
        for accepted in [false, true] {
            board.issues = [row]
            let move = board.move(
                row, to: column, state: state, publish: { _ in }, finish: {},
                transfer: { _ in
                    if !accepted { throw CancellationError() }
                    return self.done
                })
            await move?.value
            XCTAssertEqual(ticks, accepted ? 1 : 0)
        }
    }
}
