import XCTest

@testable import Conductor

@MainActor private final class Log { var entries: [String] = [] }

/// Quit with writes still on their way: it left those queued behind one another unsent, without a word.
final class QuitTests: XCTestCase {
    private let owner = Account(site: URL(string: "https://qa.invalid")!, email: "tester", token: "").writeOwner
    private let suite = "QuitTests.\(UUID().uuidString)"
    private var defaults: UserDefaults { UserDefaults(suiteName: suite)! }
    override func tearDown() { UserDefaults.standard.removePersistentDomain(forName: suite) }

    /// Quits and returns once the app may go; `limit` as short as the test needs.
    @MainActor private func quit(_ writes: OutgoingWrites, within limit: Duration = .seconds(5)) async -> Duration {
        let start = ContinuousClock.now
        await withCheckedContinuation { c in if writes.mayQuit(within: limit, reply: { c.resume() }) { c.resume() } }
        return .now - start
    }

    @MainActor func testWithNothingOnItsWayTheAppGoesAtOnce() async {
        let out = OutgoingWrites(defaults: defaults)
        XCTAssertTrue(out.mayQuit { XCTFail("a reply nobody waits for") })
        await IssueWrites(outgoing: out, owner: owner).enqueue(["QA-1"]) {}.value
        try? await Task.sleep(for: .milliseconds(20))
        XCTAssertTrue(out.mayQuit { XCTFail("a reply nobody waits for") })
        XCTAssertFalse(out.quitting)
        XCTAssertNil(out.takeUnsent())
    }

    /// W, W: the second waits for the first in the queue, and the quit for both; another account's write too. What
    /// follows an answer (a sent comment's draft cleared) is done as well, or the box offers it again at the launch.
    @MainActor func testQuitWaitsForQueuedWritesOfEveryAccountAndWhatFollowsThem() async {
        let out = OutgoingWrites(defaults: defaults)
        let other = Account(site: URL(string: "https://qa.invalid")!, email: "other", token: "").writeOwner
        let (one, two) = (IssueWrites(outgoing: out, owner: owner), IssueWrites(outgoing: out, owner: other))
        let log = Log()
        func write(_ name: String, _ queue: IssueWrites, _ key: String) -> Task<Void, Never> {
            queue.enqueue([key]) {
                try? await Task.sleep(for: .milliseconds(80))
                log.entries.append(name)
            }
        }
        _ = write("watch", one, "QA-1")
        let second = write("unwatch", one, "QA-1")
        _ = write("other", two, "FW-1")
        Task {
            await second.value
            log.entries.append("draft")
        }
        let took = await quit(out)
        XCTAssertEqual(log.entries.filter { $0 != "other" }, ["watch", "unwatch", "draft"])
        XCTAssertTrue(log.entries.contains("other"))
        XCTAssertLessThan(took, .seconds(1))
        XCTAssertNil(out.takeUnsent())
    }

    /// Jira asked for a longer wait than the limit: the write waiting and the one behind it fail as if refused, so
    /// their text finds its draft, and the next launch names the issues, once.
    @MainActor func testPastTheLimitTheRestIsNamedAtTheNextLaunch() async {
        let out = OutgoingWrites(defaults: defaults)
        let writes = IssueWrites(outgoing: out, owner: owner)
        let failed = Log()
        for key in ["QA-1", "QA-1", "QA-2"] {
            _ = writes.enqueue([key]) {
                do {
                    try Task.checkCancellation()
                    try await Task.sleep(for: .seconds(30))
                } catch { failed.entries.append(key) }
            }
        }
        _ = writes.enqueue(["QA-3"]) {}  // lands in time
        let took = await quit(out, within: .milliseconds(200))
        XCTAssertLessThan(took, .seconds(1))
        XCTAssertEqual(failed.entries.sorted(), ["QA-1", "QA-1", "QA-2"])
        let next = OutgoingWrites(defaults: defaults)
        let said = next.takeUnsent() ?? ""
        XCTAssertTrue(said.contains("QA-1, QA-2"), said)
        XCTAssertFalse(said.contains("QA-3"), said)
        XCTAssertNil(next.takeUnsent())
    }

    /// A logout can end the app before the limit: the note is there from the start. And a write that never gives up
    /// does not keep the app.
    @MainActor func testTheNoteIsWrittenAtOnceAndNothingHoldsTheAppForLong() async {
        let out = OutgoingWrites(defaults: defaults)
        let id = out.begin(["QA-9"], owner: owner)
        XCTAssertFalse(out.mayQuit(within: .milliseconds(50)) {})
        XCTAssertTrue(out.takeUnsent()?.contains("QA-9") == true)
        out.end(id)
        _ = out.begin(["QA-9"], owner: owner)
        let took = await quit(out, within: .milliseconds(50))
        XCTAssertLessThan(took, .seconds(2))
    }

    /// Quit from inside a block of the main queue: AppKit's loop keeps that queue still, so no write lands and only the
    /// timer lets the app go. The note stays for the next launch.
    @MainActor func testAQuitThatStopsTheMainQueueStillEnds() async {
        let out = OutgoingWrites(defaults: defaults)
        _ = out.track(["QA-5"], owner: owner) { try? await Task.sleep(for: .milliseconds(10)) }
        await withCheckedContinuation { c in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    var gone = false
                    XCTAssertFalse(out.mayQuit(within: .zero) { gone = true })
                    let end = Date.now + 5
                    while !gone, Date.now < end { RunLoop.main.run(mode: .modalPanel, before: .now + 0.1) }
                    XCTAssertTrue(gone)
                    XCTAssertTrue(out.takeUnsent()?.contains("QA-5") == true)
                }
                c.resume()
            }
        }
    }

    /// Its alert would go with the app: named at the next launch. Refused in an app that stays, the alert says it.
    @MainActor func testAWriteRefusedDuringTheQuitIsNamedToo() async {
        let out = OutgoingWrites(defaults: defaults)
        out.refused(["QA-7"], CancellationError(), owner: owner)
        _ = out.track(["QA-8"], owner: owner) {
            try? await Task.sleep(for: .milliseconds(50))
            out.refused(["QA-8"], CancellationError(), owner: self.owner)
        }
        _ = await quit(out)
        let said = out.takeUnsent() ?? ""
        XCTAssertTrue(said.contains("QA-8"), said)
        XCTAssertFalse(said.contains("QA-7"), said)
    }
}
