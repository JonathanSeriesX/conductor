import AppKit
import CoreSpotlight
import Synchronization
import UserNotifications
import XCTest

@testable import Conductor

private final class IssueLinkStub: StubProtocol {
    private static let delayed = Mutex<(hold: Bool, requests: [Unchecked<IssueLinkStub>])>((false, []))

    static func holdDelayedAccount() {
        delayed.withLock { $0.hold = true }
    }

    static func releaseDelayedAccount() {
        let requests = delayed.withLock {
            let requests = $0.requests
            $0 = (false, [])
            return requests
        }
        for request in requests { request.value.answer(#"{"name":"test","displayName":"Test"}"#) }
    }

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host()?.hasSuffix(".link-test.invalid") == true
    }
    override func startLoading() {
        let host = request.url?.host()
        guard host != "slow.link-test.invalid" else { return }
        if host == "delayed.link-test.invalid" || host == "ready.link-test.invalid" {
            if request.url?.lastPathComponent == "myself" {
                let held =
                    host == "delayed.link-test.invalid"
                    && Self.delayed.withLock {
                        if $0.hold { $0.requests.append(Unchecked(value: self)) }
                        return $0.hold
                    }
                if !held { answer(#"{"name":"test","displayName":"Test"}"#) }
                return
            }
            if request.url?.lastPathComponent == "project" {
                let key = host == "delayed.link-test.invalid" ? "OTHER" : "QA"
                answer(#"[{"id":"1","key":"\#(key)","name":"\#(key)"}]"#)
                return
            }
        }
        let failure: URLError.Code = host == "refused.link-test.invalid" ? .userAuthenticationRequired : .cancelled
        client?.urlProtocol(self, didFailWithError: URLError(failure))
    }

}

@MainActor final class IssueLinkTests: XCTestCase {
    private var hint: Data?

    override func setUp() async throws {
        hint = UserDefaults.conductor.data(forKey: "lastIssueWindows")
        URLProtocol.registerClass(IssueLinkStub.self)
    }

    override func tearDown() async throws {
        await IssueWindows.opening?.value
        let windows = NSApp.windows.filter { $0.delegate is IssueWindowController && $0.isVisible }
        for window in windows { window.close() }
        try await Task.sleep(for: .milliseconds(50))
        UserDefaults.conductor.set(hint, forKey: "lastIssueWindows")
        URLProtocol.unregisterClass(IssueLinkStub.self)
    }

    private func account(_ name: String) -> Account {
        Account(site: URL(string: "https://\(name).link-test.invalid")!, email: UUID().uuidString, token: "")
    }

    private func attach(_ account: Account, to session: Session, project: String = "QA") {
        let state = AccountState(account: account)
        state.colorName = "blue"
        state.projects = [
            .init(id: project, key: project, name: project, projectTypeKey: nil, avatarUrls: nil, favourite: nil)
        ]
        session.attach(state)
    }

    private func restoredWindows() {
        NotificationCenter.default.post(name: NSApplication.didFinishRestoringWindowsNotification, object: NSApp)
    }

    func testLinksWaitForAnUncachedAccountEvenAfterWindowRestoration() async throws {
        let first = account("other")
        let second = account("right")
        let session = Session(accounts: [first, second])
        XCTAssertTrue(session.isRestoring)
        XCTAssertTrue(session.states.isEmpty)
        let before = IssueTarget(accountID: second.id, key: "QA-26")
        let after = IssueTarget(accountID: second.id, key: "QA-27")
        session.open(url: URL(string: "conductor://issue/qa-26")!)
        restoredWindows()
        session.open(url: second.site.appending(path: "browse/QA-27"))
        attach(first, to: session, project: "OTHER")
        XCTAssertNil(IssueWindows.window(for: .init(accountID: first.id, key: before.key)))
        XCTAssertNil(IssueWindows.window(for: .init(accountID: first.id, key: after.key)))
        attach(second, to: session)
        await IssueWindows.opening?.value
        XCTAssertTrue(try XCTUnwrap(IssueWindows.window(for: before)).isVisible)
        XCTAssertTrue(try XCTUnwrap(IssueWindows.window(for: after)).isVisible)
        XCTAssertEqual(session.windowOpened?.target, after)
    }

    /// macOS makes the objects of a click only by decoding them.
    private final class ClickCoder: NSKeyedArchiver {
        override func decodeObject(forKey key: String) -> Any? { nil }
        override func decodeInt64(forKey key: String) -> Int64 { 0 }
    }
    private func click(_ info: [String: String]) throws -> UNNotificationResponse {
        let content = UNMutableNotificationContent()
        content.userInfo = info
        let request = UNNotificationRequest(identifier: "click", content: content, trigger: nil)
        let coder = ClickCoder(requiringSecureCoding: false)
        defer { coder.finishEncoding() }
        let notification = try XCTUnwrap(UNNotification(coder: coder))
        notification.setValue(request, forKey: "request")
        let response = try XCTUnwrap(UNNotificationResponse(coder: coder))
        response.setValue(notification, forKey: "notification")
        return response
    }

    /// The click that launched the app comes while its accounts are still being checked and its windows restored.
    func testAReminderClickedWhileConductorIsClosedOpensItsIssue() async throws {
        let account = account("reminder")
        let session = Session(accounts: [account])
        attach(account, to: session)
        let new = IssueTarget(accountID: account.id, key: "QA-26")
        let old = IssueTarget(accountID: account.id, key: "QA-27")
        for (target, info) in [
            (new, ["accountID": account.id.uuidString, "issueKey": new.key]), (old, [:]),
        ] {
            let url = JiraClient(account: account).browseURL(target.key).absoluteString
            nonisolated(unsafe) let response = try click(info.merging(["url": url]) { $1 })
            await Notifier.shared.userNotificationCenter(.current(), didReceive: response)
        }
        XCTAssertNil(IssueWindows.window(for: new))
        restoredWindows()
        await IssueWindows.opening?.value
        XCTAssertTrue(try XCTUnwrap(IssueWindows.window(for: new)).isVisible)
        XCTAssertTrue(try XCTUnwrap(IssueWindows.window(for: old)).isVisible)
    }

    /// As macOS hands over a result, which names no target: SwiftUI gave it to no window, and the app came to the front
    /// without the issue (CON-525). The result that launched the app comes before its windows are back.
    func testASpotlightResultOpensItsIssue() async throws {
        let account = account("spotlight")
        let session = Session(accounts: [account])
        attach(account, to: session)
        let target = IssueTarget(accountID: account.id, key: "QA-26")
        let activity = NSUserActivity(activityType: CSSearchableItemActionType)
        activity.userInfo = [CSSearchableItemActivityIdentifier: Spotlight.identifier(target.key, account: account)]
        XCTAssertEqual(NSApp.delegate?.application?(NSApp, continue: activity) { _ in }, true)
        XCTAssertNil(IssueWindows.window(for: target))
        restoredWindows()
        await IssueWindows.opening?.value
        XCTAssertTrue(try XCTUnwrap(IssueWindows.window(for: target)).isVisible)
    }

    func testSpotlightWaitsForItsHostEvenWhenAnotherSiteHasTheSameKey() async throws {
        let other = account("other")
        let right = account("right")
        let session = Session(accounts: [other, right])
        restoredWindows()
        attach(other, to: session)
        session.open(spotlightID: "right.link-test.invalid|QA-26")
        XCTAssertNil(IssueWindows.window(for: .init(accountID: other.id, key: "QA-26")))
        attach(right, to: session)
        await IssueWindows.opening?.value
        let target = IssueTarget(accountID: right.id, key: "QA-26")
        XCTAssertTrue(try XCTUnwrap(IssueWindows.window(for: target)).isVisible)
        XCTAssertEqual(session.windowOpened?.target, target)
    }

    func testSpotlightOpensOnlyItsOwnAccountAndSignOutClosesOnlyItsWindows() async throws {
        let first = account("shared")
        let other = account("shared")
        let session = Session(accounts: [first, other])
        restoredWindows()
        attach(first, to: session)
        attach(other, to: session)
        let mine = IssueTarget(accountID: first.id, key: "QA-26")
        let theirs = IssueTarget(accountID: other.id, key: mine.key)
        let oldLink = Spotlight.identifier(mine.key, account: first)
        session.open(spotlightID: Spotlight.identifier(theirs.key, account: other))
        await IssueWindows.opening?.value
        let kept = try XCTUnwrap(IssueWindows.window(for: theirs))
        XCTAssertNil(IssueWindows.window(for: mine))
        session.open(spotlightID: oldLink)
        await IssueWindows.opening?.value
        let closed = try XCTUnwrap(IssueWindows.window(for: mine))
        XCTAssertTrue(closed.isVisible)
        XCTAssertTrue(session.remove(first) { $0 == [other] })
        session.open(spotlightID: oldLink)
        await IssueWindows.opening?.value
        XCTAssertFalse(closed.isVisible)
        XCTAssertNil(IssueWindows.window(for: mine))
        XCTAssertTrue(kept.isVisible)
        XCTAssertTrue(IssueWindows.window(for: theirs) === kept)
        XCTAssertNil(session.windowOpened)
    }

    func testBareLinkWaitsForItsProjectWhenAnotherAccountIsCached() async throws {
        let other = account("cached")
        let right = account("uncached")
        let user = try JSONDecoder().decode(JiraUser.self, from: Data(#"{"name":"test","displayName":"Test"}"#.utf8))
        DiskCache.save(user, account: other, name: "me")
        let colorKey = "accountColor.\(other.id)"
        defer { UserDefaults.conductor.removeObject(forKey: colorKey) }
        let session = Session(accounts: [other, right])
        XCTAssertFalse(session.isRestoring)
        XCTAssertEqual(session.states.map(\.id), [other.id])
        restoredWindows()
        session.open(url: URL(string: "conductor://issue/QA-26")!)
        XCTAssertNil(IssueWindows.window(for: .init(accountID: other.id, key: "QA-26")))
        attach(right, to: session)
        await IssueWindows.opening?.value
        let target = IssueTarget(accountID: right.id, key: "QA-26")
        XCTAssertTrue(try XCTUnwrap(IssueWindows.window(for: target)).isVisible)
        XCTAssertEqual(session.windowOpened?.target, target)
    }

    func testKeySearchUsesOnlySelectedAccounts() {
        let first = account("first")
        let second = account("second")
        let third = account("third")
        let session = Session(accounts: [])
        attach(first, to: session)
        attach(second, to: session, project: "OTHER")
        attach(third, to: session)
        var filters = ListFilters()
        filters.text = " qa-14 "
        XCTAssertNil(filters.targetForKey(in: session.states), "two sites have QA")
        filters.accounts = [second.id, third.id]
        XCTAssertEqual(filters.targetForKey(in: session.states), IssueTarget(accountID: third.id, key: "QA-14"))
        filters.text = "UNKNOWN-1"
        XCTAssertEqual(filters.targetForKey(in: session.states)?.accountID, second.id)
    }

    func testBareLinkUsesSavedOrderWhenTwoSitesHaveItsProject() async throws {
        let first = account("first")
        let second = account("second")
        let session = Session(accounts: [first, second])
        restoredWindows()
        session.open(url: URL(string: "conductor://issue/QA-26")!)
        attach(second, to: session)
        XCTAssertNil(IssueWindows.window(for: .init(accountID: second.id, key: "QA-26")))
        attach(first, to: session)
        let target = IssueTarget(accountID: first.id, key: "QA-26")
        await IssueWindows.opening?.value
        XCTAssertTrue(try XCTUnwrap(IssueWindows.window(for: target)).isVisible)
        XCTAssertEqual(session.windowOpened?.target, target)
    }

    func testBareLinkWithoutKnownProjectUsesItsOnlyAccount() async throws {
        let account = account("only")
        let session = Session(accounts: [account])
        restoredWindows()
        session.open(url: URL(string: "conductor://issue/QA-26")!)
        attach(account, to: session, project: "OTHER")
        await IssueWindows.opening?.value
        let target = IssueTarget(accountID: account.id, key: "QA-26")
        XCTAssertTrue(try XCTUnwrap(IssueWindows.window(for: target)).isVisible)
        XCTAssertEqual(session.windowOpened?.target, target)
    }

    func testHostLinkOpensWhileAnEarlierAccountIsChecking() async throws {
        let delayed = account("delayed")
        let ready = account("ready")
        let session = Session(accounts: [delayed, ready])
        defer {
            for account in [delayed, ready] {
                UserDefaults.conductor.removeObject(forKey: "accountColor.\(account.id)")
            }
        }
        restoredWindows()
        session.open(url: ready.site.appending(path: "browse/QA-26"))
        session.open(url: URL(string: "conductor://issue/QA-27")!)
        IssueLinkStub.holdDelayedAccount()
        let restore = Task { await session.restore() }
        await waitFor { session.state(ready.id) != nil }
        let explicit = IssueTarget(accountID: ready.id, key: "QA-26")
        let bare = IssueTarget(accountID: ready.id, key: "QA-27")
        let earlyOrder = session.states.map(\.id)
        let earlyExplicit = IssueWindows.window(for: explicit)
        let earlyBare = IssueWindows.window(for: bare)
        IssueLinkStub.releaseDelayedAccount()
        await restore.value
        await IssueWindows.opening?.value
        XCTAssertEqual(earlyOrder, [ready.id])
        XCTAssertNotNil(earlyExplicit)
        XCTAssertNil(earlyBare)
        XCTAssertTrue(try XCTUnwrap(IssueWindows.window(for: explicit)).isVisible)
        XCTAssertTrue(try XCTUnwrap(IssueWindows.window(for: bare)).isVisible)
        XCTAssertEqual(session.states.map(\.id), [delayed.id, ready.id])
    }

    func testFailedStartupDiscardsItsPendingLink() async {
        let account = account("refused")
        let session = Session(accounts: [account])
        restoredWindows()
        session.open(url: account.site.appending(path: "browse/QA-26"))
        await session.restore()
        XCTAssertNotNil(session.unreachable[account.id])
        attach(account, to: session)
        XCTAssertNil(IssueWindows.window(for: .init(accountID: account.id, key: "QA-26")))
    }

    func testSigningOutDiscardsTheAccountPendingLink() {
        let other = account("remaining")
        let account = account("removed")
        let session = Session(accounts: [account, other])
        restoredWindows()
        session.open(url: account.site.appending(path: "browse/QA-26"))
        session.remove(account)
        attach(account, to: session)
        XCTAssertNil(IssueWindows.window(for: .init(accountID: account.id, key: "QA-26")))
    }

    func testAClosedOpeningCannotPresentItsReusedWindow() async throws {
        let account = account("reuse")
        let session = Session(accounts: [])
        attach(account, to: session)
        let a = IssueTarget(accountID: account.id, key: "QA-26")
        let b = IssueTarget(accountID: account.id, key: "QA-27")
        IssueWindows.open(a)
        let window = try XCTUnwrap(IssueWindows.window(for: a))
        window.close()
        IssueWindows.open(b)
        XCTAssertTrue(IssueWindows.window(for: b) === window)
        await IssueWindows.opening?.value
        XCTAssertTrue(window.isVisible)
        XCTAssertEqual(session.windowOpened?.target, b)
        XCTAssertEqual(session.windowOpened?.count, 1)
    }

    func testBurstOfLinksDoesNotWaitForJiraAgainOnEachRaise() async throws {
        let account = account("slow")
        let session = Session(accounts: [])
        attach(account, to: session)
        restoredWindows()
        let url = URL(string: "conductor://issue/QA-26")!
        for _ in 0..<12 { session.open(url: url) }
        let started = ContinuousClock.now
        await IssueWindows.opening?.value
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(1))
        let target = IssueTarget(accountID: account.id, key: "QA-26")
        let window = try XCTUnwrap(IssueWindows.window(for: target))
        XCTAssertTrue(window.isVisible)
        XCTAssertEqual(session.windowOpened?.count, 1)
    }
}
