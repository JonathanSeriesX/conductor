import Foundation
import SwiftUI
import Synchronization
import XCTest

@testable import Conductor

private final class AccountLifecycleStub: StubProtocol {
    struct Route: Hashable {
        let host: String
        let token: String
        let endpoint: String

        init(_ account: Account, _ endpoint: String) {
            host = account.site.host()!
            token = account.token
            self.endpoint = endpoint
        }

        init(_ request: URLRequest) {
            host = request.url!.host()!
            token = String((request.value(forHTTPHeaderField: "Authorization") ?? "").dropFirst("Bearer ".count))
            endpoint = request.url!.lastPathComponent
        }
    }

    /// What answers in Jira's place: a page of its own, there or where it redirected to.
    struct Portal {
        let status: Int
        let url: URL?
    }

    private struct Fixture {
        var requests: [Route: Int] = [:]
        var holds: Set<Route> = []
        var waiting: [Route: Unchecked<AccountLifecycleStub>] = [:]
        var lists: [String] = []
        var down: Set<String> = []
        var lost: [Route: Double] = [:]
        var refused: Set<Route> = []
        var portals: [String: Portal] = [:]
    }
    private static let fixture = Mutex(Fixture())

    static func hold(_ route: Route) { fixture.withLock { _ = $0.holds.insert(route) } }
    static func saw(_ route: Route) -> Bool { count(route) > 0 }
    static func count(_ route: Route) -> Int { fixture.withLock { $0.requests[route] ?? 0 } }
    /// Whether it was asked for since the last call.
    static func takeSeen(_ route: Route) -> Bool { fixture.withLock { $0.requests.removeValue(forKey: route) != nil } }
    static func isWaiting(_ route: Route) -> Bool { fixture.withLock { $0.waiting[route] != nil } }
    /// Whose first page of project LATE's list was asked for since the last call, by token.
    static func takeLists() -> [String] {
        fixture.withLock {
            defer { $0.lists = [] }
            return $0.lists.sorted()
        }
    }

    static func release(_ route: Route, displayName: String? = nil) {
        guard let waiting = take(route) else { return }
        if !waiting.answerAsPortal() { waiting.answer(route, displayName: displayName) }
    }

    static func scheme(_ route: Route) -> String? {
        fixture.withLock { $0.waiting[route]?.value.request.url?.scheme }
    }

    static func fail(_ route: Route, _ code: URLError.Code = .notConnectedToInternet) {
        if let waiting = take(route) {
            waiting.client?.urlProtocol(waiting, didFailWithError: URLError(code))
        }
    }

    /// Nothing at the account's site answers while it is down.
    static func setDown(_ account: Account, _ down: Bool) {
        let host = account.site.host()!
        fixture.withLock { if down { $0.down.insert(host) } else { $0.down.remove(host) } }
    }

    /// This does not get through, as it turns out `after` so long; nil lets it again. The rest of its site answers, as
    /// far away as a real one.
    static func lose(_ route: Route, after delay: Double?) { fixture.withLock { $0.lost[route] = delay } }

    /// Jira refuses the token here, or everywhere at the site for the endpoint "*".
    static func refuse(_ route: Route, _ refused: Bool = true) {
        fixture.withLock { if refused { $0.refused.insert(route) } else { $0.refused.remove(route) } }
    }

    /// Something else than the stub's Jira answers.
    static func answer(_ route: Route, _ body: String, status: Int, headers: [String: String] = [:]) {
        take(route)?.answer(body, status: status, headers: headers)
    }

    static func setPortal(_ account: Account, _ portal: Portal?) {
        fixture.withLock { $0.portals[account.site.host()!] = portal }
    }

    private static func take(_ route: Route) -> AccountLifecycleStub? {
        fixture.withLock {
            $0.holds.remove(route)
            return $0.waiting.removeValue(forKey: route)
        }?.value
    }

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host()?.hasSuffix(".account-test.invalid") == true
    }

    override func startLoading() {
        let route = Route(request)
        let late = Unchecked(value: self)
        let lost = Self.fixture.withLock {
            $0.requests[route, default: 0] += 1
            return $0.down.contains(route.host) ? 0 : $0.lost[route]
        }
        if let lost {
            DispatchQueue.global().asyncAfter(deadline: .now() + lost) {
                late.value.client?.urlProtocol(late.value, didFailWithError: URLError(.cannotConnectToHost))
            }
            return
        }
        let held = Self.fixture.withLock {
            if let query = request.url!.query(), query.contains("LATE"), query.contains("maxResults=50") {
                $0.lists.append(route.token)
            }
            guard $0.holds.remove(route) != nil else { return false }
            $0.waiting[route] = Unchecked(value: self)
            return true
        }
        guard !held, !answerAsPortal() else { return }
        let (refused, far) = Self.fixture.withLock { f in
            (
                [route.endpoint, "*"].contains { e in
                    f.refused.contains { $0.host == route.host && $0.token == route.token && $0.endpoint == e }
                }, f.lost.keys.contains { $0.host == route.host }
            )
        }
        if refused {
            answer("{}", status: 401)
        } else if far {
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.2) { late.value.answer(route) }
        } else {
            answer(route)
        }
    }

    override func stopLoading() {
        let route = Route(request)
        Self.fixture.withLock { if $0.waiting[route]?.value === self { $0.waiting[route] = nil } }
    }

    private func answerAsPortal() -> Bool {
        guard let portal = Self.fixture.withLock({ $0.portals[request.url!.host()!] }) else { return false }
        let response = HTTPURLResponse(
            url: portal.url ?? request.url!, statusCode: portal.status, httpVersion: nil,
            headerFields: ["Content-Type": "text/html; charset=utf-8"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data("<html>Sign in to this Wi-Fi</html>".utf8))
        client?.urlProtocolDidFinishLoading(self)
        return true
    }

    private func answer(_ route: Route, displayName: String? = nil) {
        let status: Int
        let body: String
        switch route.endpoint {
        case "myself" where route.token == "invalid":
            (status, body) = (401, "{}")
        case "myself":
            (status, body) = (200, #"{"name":"tester","displayName":"\#(displayName ?? route.token)"}"#)
        case "project":
            (status, body) = (200, #"[{"id":"1","key":"QA","name":"\#(route.token)"}]"#)
        case "serverInfo":
            (status, body) = (200, #"{"baseUrl":"https://\#(route.host)"}"#)
        case "field", "favourite", "issuetype":
            (status, body) = (200, "[]")
        case "autocompletedata":
            (status, body) = (200, #"{"visibleFieldNames":[],"visibleFunctionNames":[]}"#)
        case "board" where route.token == "board-request":
            (status, body) = (200, #"{"values":[{"id":1,"name":"Old board","type":"kanban"}]}"#)
        case "search" where route.token == "list-request":
            (status, body) = (200, #"{"issues":[],"total":0}"#)
        case "search" where route.token.hasPrefix("late-"):
            (status, body) = (200, #"{"issues":[\#(issueJSON("LATE-1"))],"total":1}"#)
        case "search" where route.token.hasPrefix("long-"):
            let issues = (1...40).map { issueJSON("LATE-\($0)", id: "\($0)") }.joined(separator: ",")
            (status, body) = (200, #"{"issues":[\#(issues)],"total":40}"#)
        case "LATE-9":
            (status, body) = (200, issueJSON("LATE-9"))
        case "preview":
            (status, body) = (200, route.token)
        case "icon":
            (status, body) = (
                200, #"<svg xmlns="http://www.w3.org/2000/svg" width="\#(route.token)" height="\#(route.token)"/>"#
            )
        default:
            (status, body) = (403, "{}")
        }
        // Jira names the user whose token it took.
        answer(body, status: status, headers: route.token == "invalid" ? nil : ["X-AUSERNAME": "tester"])
    }
}

@MainActor final class AccountLifecycleTests: XCTestCase {
    private var fixtures: [Account] = []

    override func setUp() async throws {
        XCTAssertNotNil(ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"])
        URLProtocol.registerClass(AccountLifecycleStub.self)
    }

    override func tearDown() async throws {
        await DiskCache.drained()
        for account in fixtures {
            UserDefaults.conductor.removeObject(forKey: "accountTitle.\(account.id)")
            UserDefaults.conductor.removeObject(forKey: "accountColor.\(account.id)")
            try? FileManager.default.removeItem(at: DiskCache.folder(account))
        }
        URLProtocol.unregisterClass(AccountLifecycleStub.self)
    }

    /// Patient with a busy Mac, and still short of the 20 seconds after which the app tries again by itself.
    private func waitFor(
        _ what: String = "Timed out", file: StaticString = #filePath, line: UInt = #line, _ ready: () -> Bool
    ) async {
        await ConductorTests.waitFor(what, within: .seconds(15), file: file, line: line, ready)
    }

    private func account(_ token: String) -> Account {
        let host = UUID().uuidString.lowercased().prefix(12) + ".account-test.invalid"
        let account = Account(site: URL(string: "https://\(host)")!, email: "tester", token: token)
        fixtures.append(account)
        return account
    }

    func testOnlyTheFirstSuccessfulSignInWelcomesOneWindow() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let session = Session(accounts: [], defaults: defaults)
        do {
            try await session.add(account("invalid"))
            XCTFail("Jira rejected the first sign-in")
        } catch { XCTAssertTrue(error.isRejectedSignIn) }
        XCTAssertFalse(session.takeWelcome())
        let first = try await session.add(account("valid"))
        XCTAssertTrue(session.takeWelcome())
        XCTAssertFalse(session.takeWelcome(), "A second window must not present another welcome")
        let second = try await session.add(account("other"))
        XCTAssertFalse(session.takeWelcome())
        session.remove(first.account)
        session.remove(second.account)

        let relaunch = Session(accounts: [], defaults: defaults)
        let again = try await relaunch.add(first.account)
        defer { relaunch.remove(again.account) }
        XCTAssertFalse(relaunch.takeWelcome())
    }

    func testExistingAccountBeforeItsFirstRefreshSkipsWelcomeEvenAfterSignOut() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let saved = account("existing")
        let session = Session(accounts: [saved], defaults: defaults)
        XCTAssertFalse(session.takeWelcome())
        session.remove(saved)
        let again = try await session.add(saved)
        defer { session.remove(again.account) }
        XCTAssertFalse(session.takeWelcome())
    }

    func testUnlockRestoresCacheWithoutAWindowOrWaitingForJira() async {
        let saved = account("updated")
        DiskCache.save(["name": "tester", "displayName": "Cached"], account: saved, name: "me")
        let route = AccountLifecycleStub.Route(saved, "myself")
        AccountLifecycleStub.hold(route)
        defer { AccountLifecycleStub.release(route) }
        let session = Session(accounts: [])
        var reads = 0
        session.waitForUnlock {
            reads += 1
            return reads == 1 ? nil : [saved]
        }
        XCTAssertTrue(session.isRestoring)
        XCTAssertFalse(session.needsSignIn)
        await waitFor { reads > 0 }

        let unlock = ContinuousClock.now
        NotificationCenter.default.post(name: .NSApplicationProtectedDataDidBecomeAvailable, object: NSApp)
        await waitFor { session.isSignedIn }
        XCTAssertLessThan(unlock.duration(to: .now), .milliseconds(500))
        XCTAssertFalse(session.isRestoring)
        XCTAssertFalse(session.needsSignIn)
        XCTAssertEqual(session.state(saved.id)?.me?.displayName, "Cached")
        await waitFor { AccountLifecycleStub.isWaiting(route) }
        let count = reads
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
        AccountLifecycleStub.release(route)
        await waitFor { session.state(saved.id)?.me?.displayName == "updated" }
        XCTAssertEqual(reads, count)
        XCTAssertEqual(session.states.map(\.id), [saved.id])
    }

    func testActivationRetriesLockedReadAndOnlyAnEmptyKeychainShowsSignIn() async {
        let session = Session(accounts: [])
        XCTAssertTrue(session.needsSignIn)
        var reads = 0
        session.waitForUnlock {
            reads += 1
            return reads == 1 ? nil : []
        }
        let window = Task { await session.restore() }
        await waitFor { reads > 0 }
        XCTAssertFalse(session.needsSignIn)
        let click = ContinuousClock.now
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
        await window.value
        XCTAssertLessThan(click.duration(to: .now), .milliseconds(500))
        XCTAssertTrue(session.needsSignIn)
        XCTAssertFalse(session.isRestoring)
    }

    func testSavedAccountWithoutCacheStaysInMainWindowAfterOfflineLaunch() async {
        let saved = account("offline")
        let route = AccountLifecycleStub.Route(saved, "myself")
        AccountLifecycleStub.hold(route)
        let session = Session(accounts: [saved])
        let restore = Task { await session.restore() }
        await waitFor { AccountLifecycleStub.isWaiting(route) }
        XCTAssertFalse(session.needsSignIn)
        AccountLifecycleStub.fail(route)
        await restore.value
        XCTAssertFalse(session.isRestoring)
        XCTAssertFalse(session.needsSignIn)
        XCTAssertNotNil(session.unreachable[saved.id])
        await session.retry(saved)
        XCTAssertTrue(session.isSignedIn)
        XCTAssertFalse(session.needsSignIn)
        session.remove(saved)
        XCTAssertTrue(session.needsSignIn)
    }

    func testSavedListKeepsItsAccountWhileAnotherAccountIsReady() async throws {
        let work = account("slow-list")
        let personal = account("ready-list")
        let route = AccountLifecycleStub.Route(work, "myself")
        AccountLifecycleStub.hold(route)
        defer { AccountLifecycleStub.release(route) }
        let session = Session(accounts: [work, personal])
        let previous = ListFilters(account: work.id, project: "QA", text: "release notes")
        let other = ListFilters(account: personal.id, project: "QA")
        session.lastFilters = other
        let savedWindow = String(decoding: try JSONEncoder().encode(previous), as: UTF8.self)

        let restore = Task { await session.restore() }
        await waitFor { AccountLifecycleStub.isWaiting(route) && session.state(personal.id) != nil }
        XCTAssertNil(session.state(work.id))
        XCTAssertEqual(RootView.opening(session, stored: savedWindow), previous)

        AccountLifecycleStub.fail(route)
        await restore.value
        XCTAssertNotNil(session.unreachable[work.id])
        XCTAssertEqual(RootView.opening(session, stored: savedWindow), previous)
        session.lastFilters = previous
        XCTAssertEqual(RootView.opening(session), previous)

        await session.reconnect(automatic: true)
        XCTAssertNotNil(session.state(work.id))
        XCTAssertEqual(RootView.opening(session, stored: savedWindow), previous)

        session.lastFilters = other
        XCTAssertTrue(session.remove(work) { $0 == [personal] })
        XCTAssertEqual(RootView.opening(session, stored: savedWindow), other)
    }

    func testRestoreShowsReadySiteWhileOtherAccountWaitsAndKeepsSavedOrder() async {
        let slow = account("slow")
        let rejected = account("invalid")
        let fast = account("fast")
        let route = AccountLifecycleStub.Route(slow, "myself")
        AccountLifecycleStub.hold(route)
        let session = Session(accounts: [slow, rejected, fast])
        XCTAssertTrue(session.isRestoring)
        let restore = Task { await session.restore() }
        await waitFor { AccountLifecycleStub.isWaiting(route) && session.state(fast.id) != nil }
        XCTAssertFalse(session.isRestoring)
        XCTAssertEqual(session.states.map(\.id), [fast.id])
        AccountLifecycleStub.release(route)
        await restore.value
        XCTAssertEqual(session.states.map(\.id), [slow.id, fast.id])
        XCTAssertTrue(session.unreachable[rejected.id]?.isRejectedSignIn == true)

        session.moveAccounts(fromOffsets: [0], toOffset: 2)
        XCTAssertEqual(session.states.map(\.id), [fast.id, slow.id])
        XCTAssertEqual(session.accounts, [fast, rejected, slow])
        session.remove(rejected)
        session.remove(fast)
        XCTAssertEqual(session.accounts, [slow])
        XCTAssertEqual(session.states.map(\.id), [slow.id])
        XCTAssertTrue(session.unreachable.isEmpty)
    }

    func testRejectedUpdateKeepsExistingClientAndCatalog() async throws {
        let old = account("original")
        let session = Session(accounts: [])
        let st = try await session.add(old)
        st.rename("Personal QA")
        let palette = st.colorName
        var rejected = old
        rejected.token = "invalid"
        let route = AccountLifecycleStub.Route(rejected, "myself")
        AccountLifecycleStub.hold(route)
        let update = Task { try await session.add(rejected) }
        await waitFor { AccountLifecycleStub.isWaiting(route) }

        XCTAssertEqual(st.account, old, "Open windows can still use the established credentials")
        AccountLifecycleStub.release(route)
        do {
            _ = try await update.value
            XCTFail("Jira rejected the replacement token")
        } catch { XCTAssertTrue(error.isRejectedSignIn) }
        XCTAssertEqual(st.projects.map(\.name), ["original"])
        XCTAssertEqual(session.accounts, [old])
        XCTAssertTrue(session.state(old.id) === st)
        XCTAssertEqual(st.title, "Personal QA")
        XCTAssertEqual(st.colorName, palette)
    }

    /// The field stays editable while the site answers: the try over http goes to the site that was submitted.
    func testTheTokenGoesOnlyToTheSubmittedSiteWhenTheFieldChangesMeanwhile() async throws {
        let submitted = account("invalid")
        let other = account("invalid")
        let session = Session(accounts: [submitted])
        let window = NSWindow(
            contentViewController: NSHostingController(
                rootView: LoginView(isSheet: true, updating: submitted).environment(session)))
        window.isReleasedWhenClosed = false
        defer { window.close() }
        func fields(in view: NSView) -> [NSTextField] {
            view.subviews.flatMap { ($0 as? NSTextField).map { $0.isEditable ? [$0] : [] } ?? fields(in: $0) }
        }
        func type(_ text: String, secure: Bool) throws {
            let field = try XCTUnwrap(
                fields(in: try XCTUnwrap(window.contentView)).first { ($0 is NSSecureTextField) == secure })
            window.makeFirstResponder(field)
            let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
            editor.selectAll(nil)
            editor.insertText(text, replacementRange: editor.selectedRange())
        }
        window.layoutIfNeeded()
        await waitFor("no form") { window.contentView.map { fields(in: $0).count == 2 } == true }
        try type(submitted.token, secure: true)
        try type(submitted.site.host()!, secure: false)
        let route = AccountLifecycleStub.Route(submitted, "myself")
        let elsewhere = AccountLifecycleStub.Route(other, "myself")
        AccountLifecycleStub.hold(route)
        // Once: a second press before the button greys out would send a second request.
        await waitFor("Update stayed off") { press("\r", 36, [], in: window) }
        await waitFor("nothing was sent") { AccountLifecycleStub.isWaiting(route) }
        XCTAssertEqual(AccountLifecycleStub.scheme(route), "https")

        try type(other.site.host()!, secure: false)
        AccountLifecycleStub.fail(route, .secureConnectionFailed)
        AccountLifecycleStub.hold(route)
        await waitFor("no try over http") {
            AccountLifecycleStub.isWaiting(route) || AccountLifecycleStub.saw(elsewhere)
        }
        XCTAssertFalse(AccountLifecycleStub.saw(elsewhere), "the token went to a site nobody submitted")
        XCTAssertEqual(AccountLifecycleStub.scheme(route), "http")
        AccountLifecycleStub.release(route)
    }

    func testLateRestoreCannotReplaceProfileOrCatalogAfterUpdatingCredentials() async throws {
        let old = account("old")
        let cached = try JSONDecoder().decode(
            JiraUser.self, from: Data(#"{"name":"tester","displayName":"Cached"}"#.utf8))
        DiskCache.save(cached, account: old, name: "me")
        let session = Session(accounts: [old])
        let st = try XCTUnwrap(session.state(old.id))
        let user = AccountLifecycleStub.Route(old, "myself")
        let project = AccountLifecycleStub.Route(old, "project")
        AccountLifecycleStub.hold(user)
        AccountLifecycleStub.hold(project)
        defer {
            AccountLifecycleStub.release(project)
            AccountLifecycleStub.release(user)
        }
        let restore = Task { await session.restore() }
        await waitFor { AccountLifecycleStub.isWaiting(user) && AccountLifecycleStub.isWaiting(project) }
        var fresh = old
        fresh.token = "fresh"
        let updated = try await session.add(fresh)
        XCTAssertTrue(updated === st)
        XCTAssertEqual(st.me?.displayName, "fresh")
        XCTAssertEqual(st.projects.map(\.name), ["fresh"])

        AccountLifecycleStub.release(project)
        AccountLifecycleStub.release(user)
        await restore.value
        XCTAssertEqual(session.accounts, [fresh])
        XCTAssertEqual(st.me?.displayName, "fresh")
        XCTAssertEqual(st.projects.map(\.name), ["fresh"])
    }

    func testSigningOutDuringTokenUpdateDoesNotResurrectAccount() async throws {
        let old = account("old")
        let session = Session(accounts: [])
        let originalState = try await session.add(old)
        var stale = old
        stale.token = "stale"
        let route = AccountLifecycleStub.Route(stale, "myself")
        AccountLifecycleStub.hold(route)
        let update = Task { try await session.add(stale) }
        await waitFor { AccountLifecycleStub.isWaiting(route) }
        session.remove(originalState.account)
        XCTAssertTrue(session.states.isEmpty)
        XCTAssertTrue(session.accounts.isEmpty)

        AccountLifecycleStub.release(route)
        do {
            _ = try await update.value
            XCTFail("A pending update must end when its account was signed out")
        } catch { XCTAssertTrue(error.isCancelled) }
        XCTAssertTrue(session.states.isEmpty)
        XCTAssertTrue(session.accounts.isEmpty)

        var fresh = old
        fresh.token = "fresh"
        let replacementState = try await session.add(fresh)
        XCTAssertFalse(replacementState === originalState)
        XCTAssertEqual(session.accounts, [fresh])
        XCTAssertEqual(session.states.map(\.id), [old.id])
    }

    func testRemovalDeletesOnlyThatUsersCacheEvenWithPendingWrites() async {
        let removed = account("removed")
        let other = Account(site: removed.site, email: "other", token: "remaining")
        fixtures.append(other)
        let session = Session(accounts: [removed, other])
        let target = IssueTarget(accountID: removed.id, key: "QA-1")
        let twin = IssueTarget(accountID: other.id, key: target.key)
        IssueDetailStore.prepare([target, twin])
        defer { IssueDetailStore.skipSeed([target, twin]) }
        let folder = DiskCache.folder(removed)
        for user in [removed, other] {
            DiskCache.save(user.email, account: user, name: "me")
            DiskCache.saveAsync([user.email], account: user, name: "people")
            DiskCache.saveAsync(user.email, account: user, name: "issue-QA-1")
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.path))
        session.remove(removed)
        XCTAssertFalse(IssueDetailStore.isSeeding(target))
        XCTAssertTrue(IssueDetailStore.isSeeding(twin))
        await DiskCache.drained()
        XCTAssertNil(DiskCache.load(String.self, account: removed, name: "me"))
        XCTAssertNil(DiskCache.load([String].self, account: removed, name: "people"))
        XCTAssertNil(DiskCache.load(String.self, account: removed, name: "issue-QA-1"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
        XCTAssertEqual(DiskCache.load(String.self, account: other, name: "me"), "other")
        XCTAssertEqual(DiskCache.load(String.self, account: other, name: "issue-QA-1"), "other")
        XCTAssertEqual(session.accounts, [other])
    }

    private func attachment(_ user: Account) -> Attachment {
        Attachment(
            id: "123", filename: "preview.txt", mimeType: "text/plain", size: 10,
            content: user.site.appending(path: "preview"), created: .now, author: nil)
    }

    func testSameURLAndAttachmentBelongToTheirSignIn() async throws {
        let first = account("first")
        let other = Account(site: first.site, email: "other", token: "second")
        fixtures.append(other)
        let session = Session(accounts: [first, other])
        defer { session.remove(other) }
        let file = attachment(first)
        let url = file.content
        let target = IssueTarget(accountID: first.id, key: "QA-1")
        let kept = IssueTarget(accountID: other.id, key: target.key)
        Drafts.shared.keep(target) { $0.comment = "unsent" }
        Drafts.shared.keep(kept) { $0.comment = "other" }
        defer { Drafts.shared.keep(target) { $0 = IssueDraft() } }

        func icon(_ size: Int) -> Data {
            Data(
                #"<svg xmlns="http://www.w3.org/2000/svg" width="\#(size)" height="\#(size)"><rect width="8" height="8"/></svg>"#
                    .utf8)
        }
        DiskCache.saveImage(icon(16), for: url, account: first)
        await DiskCache.drained()
        XCTAssertFalse(DiskCache.hasImage(for: url, account: other))
        XCTAssertNil(ImageCache.cached(url, account: other))
        ImageCache.warm([url], account: first)
        XCTAssertEqual(first.images.image(for: url)?.size.width, 16)
        DiskCache.saveImage(icon(22), for: url, account: other)
        await DiskCache.drained()
        XCTAssertEqual(ImageCache.cached(url, account: other)?.size.width, 22)
        let a = await AttachmentOpener.download(file, client: JiraClient(account: first))
        let b = await AttachmentOpener.download(file, client: JiraClient(account: other))
        let preview = try XCTUnwrap(a)
        let remaining = try XCTUnwrap(b)
        XCTAssertEqual(try Data(contentsOf: preview), icon(16))
        let export = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.copyItem(at: preview, to: export)
        defer { try? FileManager.default.removeItem(at: export) }

        session.remove(first)
        XCTAssertFalse(FileManager.default.fileExists(atPath: preview.path))
        XCTAssertNil(first.images.image(for: url))
        let restored = Account(site: first.site, email: first.email, token: "new")
        XCTAssertFalse(DiskCache.hasImage(for: url, account: restored))
        XCTAssertEqual(other.images.image(for: url)?.size.width, 22)
        XCTAssertEqual(DiskCache.imageDataNow(for: url, account: other), icon(22))
        XCTAssertEqual(try Data(contentsOf: remaining), icon(22))
        XCTAssertEqual(try Data(contentsOf: export), icon(16))
        XCTAssertNil(Drafts.shared.issues[target])
        XCTAssertTrue(Drafts.shared[target].isEmpty)
        XCTAssertEqual(Drafts.shared[kept].comment, "other")
    }

    func testLegacyMediaCleanupKeepsCurrentAccountsAndUnrelatedFiles() async throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? fm.removeItem(at: base) }
        let images = base.appending(path: "images")
        let previews = base.appending(path: "attachments")
        let active = UUID()
        let old = [
            images.appending(path: DiskCache.hash("legacy")), previews.appending(path: "123/file"),
            previews.appending(path: "\(UUID())/123/file"),
        ]
        let keep = [
            images.appending(path: "\(active)/icon"), previews.appending(path: "\(active)/123/file"),
            base.appending(path: "export"), previews.appending(path: "unrelated"),
        ]
        for file in old + keep {
            try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data().write(to: file)
        }
        DiskCache.removeLegacyMedia(keeping: [active], images: images, previews: previews)
        await DiskCache.drained()
        for file in old { XCTAssertFalse(fm.fileExists(atPath: file.path)) }
        for file in keep { XCTAssertTrue(fm.fileExists(atPath: file.path)) }
    }

    private func mediaSession(_ user: Account) -> URLSession {
        let config = JiraClient(account: user).mediaSession.configuration
        XCTAssertNil(config.urlCache)
        config.protocolClasses = [AccountLifecycleStub.self]
        return URLSession(configuration: config)
    }

    func testRemoteImageChangesOwnerEvenWhenURLStaysTheSame() async throws {
        let first = account("16")
        let second = Account(site: first.site, email: "other", token: "22")
        let media = mediaSession(first)
        defer { media.invalidateAndCancel() }
        let session = Session(accounts: [first, second])
        defer {
            session.remove(first)
            session.remove(second)
        }
        let url = first.site.appending(path: "icon")
        func row(_ account: Account) -> some View {
            let state = AccountState(account: account)
            state.client.mediaSession = media
            return RemoteImage(url: url).environment(\.jira, state).frame(width: 20, height: 20)
        }
        let host = NSHostingView(rootView: row(first))
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 20, height: 20), styleMask: [.borderless], backing: .buffered,
            defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        await waitFor { first.images.image(for: url)?.size.width == 16 }
        host.rootView = row(second)
        host.layoutSubtreeIfNeeded()
        await waitFor { second.images.image(for: url)?.size.width == 22 }
        XCTAssertEqual(first.images.image(for: url)?.size.width, 16)
    }

    func testLatePreviewCannotReplaceNewSignInsFile() async throws {
        let user = account("old")
        let session = Session(accounts: [user])
        let file = attachment(user)
        let route = AccountLifecycleStub.Route(user, "preview")
        AccountLifecycleStub.hold(route)
        let media = mediaSession(user)
        defer { media.invalidateAndCancel() }
        let old = JiraClient(account: user, mediaSession: media)
        let pending = Task { await AttachmentOpener.download(file, client: old) }
        await waitFor { AccountLifecycleStub.isWaiting(route) }
        session.remove(user)
        var next = user
        next.token = "new"
        let fresh = try await session.add(next)
        defer { session.remove(fresh.account) }
        fresh.client.mediaSession = media
        let downloaded = await AttachmentOpener.download(file, client: fresh.client)
        let url = try XCTUnwrap(downloaded)
        AccountLifecycleStub.release(route)
        let late = await pending.value
        XCTAssertNil(late)
        XCTAssertEqual(try Data(contentsOf: url), Data("new".utf8))
        let stale = await AttachmentOpener.download(file, client: old)
        XCTAssertNil(stale)
        XCTAssertNil(AttachmentOpener.dragItem(file, client: old))
    }

    func testLateWritesCannotRefillCacheAfterSigningBackIn() async throws {
        let user = account("valid")
        let session = Session(accounts: [])
        let old = try await session.add(user)
        let beforeUpdate = old.account
        var updated = user
        updated.token = "updated"
        try await session.add(updated)
        session.remove(user)
        let fresh = try await session.add(user)
        defer { session.remove(fresh.account) }
        let url = user.site.appending(path: "avatar")
        DiskCache.saveImage(Data("fresh".utf8), for: url, account: fresh.account)
        DiskCache.saveImage(Data("stale".utf8), for: url, account: beforeUpdate)
        let image = try XCTUnwrap(
            ImageCache.svg(Data(#"<svg xmlns="http://www.w3.org/2000/svg" width="16" height="16"/>"#.utf8)))
        beforeUpdate.images.store(image, for: url)
        XCTAssertNil(beforeUpdate.images.image(for: url))
        DiskCache.saveAsync("fresh", account: fresh.account, name: "issue-QA-1")
        DiskCache.saveAsync("old", account: old.account, name: "issue-QA-1")
        DiskCache.saveAsync("before update", account: beforeUpdate, name: "issue-QA-1")
        DiskCache.ListSnapshot(rows: [], date: .now).saveAsync(
            account: old.account, name: "listfull-old", replacing: nil)
        await DiskCache.drained()
        XCTAssertEqual(DiskCache.load(String.self, account: fresh.account, name: "issue-QA-1"), "fresh")
        XCTAssertEqual(DiskCache.imageDataNow(for: url, account: fresh.account), Data("fresh".utf8))
        XCTAssertNil(DiskCache.imageDataNow(for: url, account: beforeUpdate))
        XCTAssertNil(DiskCache.modified(account: fresh.account, name: "listfull-old"))
    }

    func testRemovingBeforeRestoreDoesNotSendStoredCredentials() async {
        let old = account("old")
        let session = Session(accounts: [old])
        session.remove(old)
        await session.restore()
        XCTAssertFalse(AccountLifecycleStub.saw(.init(old, "myself")))
        XCTAssertTrue(session.accounts.isEmpty)
        XCTAssertTrue(session.states.isEmpty)
        XCTAssertFalse(session.isRestoring)
    }

    func testSigningOutStopsQueuedBackgroundSync() async throws {
        let removed = account("removed")
        let remaining = account("remaining")
        let session = Session(accounts: [])
        _ = try await session.add(removed)
        session.remove(removed)
        _ = try await session.add(remaining)

        await waitFor { AccountLifecycleStub.saw(.init(remaining, "list")) }
        XCTAssertFalse(AccountLifecycleStub.saw(.init(removed, "list")))
        XCTAssertFalse(AccountLifecycleStub.saw(.init(removed, "search")))
        XCTAssertEqual(session.accounts, [remaining])
    }

    func testSigningOutWhileLoadingABoardDiscardsItsReply() async {
        let old = account("board-request")
        let session = Session(accounts: [old])
        let st = AccountState(account: old)
        session.attach(st)
        let route = AccountLifecycleStub.Route(old, "board")
        AccountLifecycleStub.hold(route)
        let store = BoardStore()
        let pending = Task { await store.load(st, project: "QA") }
        await waitFor { AccountLifecycleStub.isWaiting(route) }
        session.remove(old)
        AccountLifecycleStub.release(route)
        await pending.value
        XCTAssertTrue(store.boards.isEmpty)
        XCTAssertFalse(AccountLifecycleStub.saw(.init(old, "configuration")))
        XCTAssertFalse(store.isLoading)
    }

    func testSigningOutWhileLoadingAListDoesNotReplaceTheSavedPage() async throws {
        let old = account("list-request")
        let session = Session(accounts: [old])
        let st = AccountState(account: old)
        session.attach(st)
        let query = "project = QA"
        let route = AccountLifecycleStub.Route(old, "search")
        AccountLifecycleStub.hold(route)
        let pending = Task { try await IssueListStore.fetch(jql: query, state: st, cache: true) }
        await waitFor { AccountLifecycleStub.isWaiting(route) }
        session.remove(old)
        AccountLifecycleStub.release(route)
        do {
            _ = try await pending.value
            XCTFail("The page belongs to a previous sign-in")
        } catch { XCTAssertTrue(error.isCancelled) }
        await DiskCache.drained()
        let name = "list-" + DiskCache.hash(query)
        XCTAssertNil(st.lists[name])
        XCTAssertNil(DiskCache.load([Issue].self, account: old, name: name))
    }

    func testCollidingLoginNamesStaySeparateThroughRelaunchTokenChangeAndRemoval() async throws {
        let site = account("seed").site
        let a = Account(site: site, email: "qa+team@example.invalid", token: "first")
        let b = Account(site: site, email: "qa_team@example.invalid", token: "second")
        fixtures += [a, b]
        let name = "issue-QA-14"
        DiskCache.save("A", account: a, name: name)
        XCTAssertNil(DiskCache.load(String.self, account: b, name: name))
        DiskCache.save("B", account: b, name: name)
        let saved = try JSONDecoder().decode([Account].self, from: JSONEncoder().encode([a, b]))
        let session = Session(accounts: saved)
        XCTAssertEqual(DiskCache.load(String.self, account: saved[0], name: name), "A")
        XCTAssertEqual(DiskCache.load(String.self, account: saved[1], name: name), "B")

        let updated = Account(site: site, email: a.email, token: "replacement")
        let state = try await session.add(updated, replacing: saved[0])
        XCTAssertEqual(DiskCache.load(String.self, account: state.account, name: name), "A")
        DiskCache.saveAsync("queued", account: saved[0], name: name)
        XCTAssertTrue(session.remove(state.account) { $0 == [b] })
        DiskCache.saveAsync("late", account: saved[0], name: name)
        await DiskCache.drained()
        XCTAssertNil(DiskCache.load(String.self, account: a, name: name))
        XCTAssertEqual(DiskCache.load(String.self, account: b, name: name), "B")
        XCTAssertEqual(session.accounts, [b])
    }

    func testUpdatingSiteKeepsSidebarSlotAndCacheAfterValidation() async throws {
        let old = account("original")
        let other = account("other")
        let destination = account("invalid")
        let session = Session(accounts: [])
        let st = try await session.add(old)
        _ = try await session.add(other)
        st.rename("Personal QA")
        let color = st.colorName
        DiskCache.save("keep", account: old, name: "fixture")
        DiskCache.save("destination copy", account: destination, name: "fixture")

        var proposed = destination
        proposed.id = old.id
        do {
            _ = try await session.add(proposed)
            XCTFail("Jira rejected the replacement token")
        } catch { XCTAssertTrue(error.isRejectedSignIn) }
        XCTAssertEqual(session.accounts, [old, other])
        XCTAssertEqual(DiskCache.load(String.self, account: old, name: "fixture"), "keep")
        XCTAssertEqual(DiskCache.load(String.self, account: destination, name: "fixture"), "destination copy")

        proposed.token = "new"
        let updated = try await session.add(proposed)
        // A window can read the cache as soon as the new site is published.
        XCTAssertEqual(DiskCache.load(String.self, account: proposed, name: "fixture"), "keep")
        XCTAssertTrue(updated === st)
        XCTAssertEqual(st.title, "Personal QA")
        XCTAssertEqual(st.colorName, color)
        XCTAssertEqual(st.baseURL, proposed.site)
        XCTAssertEqual(session.accounts, [proposed, other])
        XCTAssertEqual(session.states.map(\.id), [old.id, other.id])
        XCTAssertEqual(DiskCache.folder(old), DiskCache.folder(proposed))
        XCTAssertEqual(DiskCache.load(String.self, account: destination, name: "fixture"), "destination copy")
    }

    func testRetryAfterConnectionFailureRestoresSavedSlot() async {
        let slow = account("slow")
        let fast = account("fast")
        let route = AccountLifecycleStub.Route(slow, "myself")
        AccountLifecycleStub.hold(route)
        let session = Session(accounts: [slow, fast])
        let restore = Task { await session.restore() }
        await waitFor { AccountLifecycleStub.isWaiting(route) && session.state(fast.id) != nil }
        AccountLifecycleStub.fail(route)
        await restore.value
        XCTAssertNotNil(session.unreachable[slow.id])
        XCTAssertEqual(session.states.map(\.id), [fast.id])

        AccountLifecycleStub.hold(route)
        let earlier = Task { await session.retry(slow) }
        await waitFor { AccountLifecycleStub.isWaiting(route) }
        await session.retry(slow)
        AccountLifecycleStub.fail(route)
        await earlier.value
        XCTAssertNil(session.unreachable[slow.id])
        XCTAssertEqual(session.accounts, [slow, fast])
        XCTAssertEqual(session.states.map(\.id), [slow.id, fast.id])
    }

    /// CON-493: the reload for an account back from an outage covers every list and page, and came twice.
    func testAnAccountBackFromAnOutageReloadsOnce() async {
        // Sites that other tests left offline would hold this one's recovery.
        for host in Connectivity.shared.offlineHosts { Connectivity.shared.reportSuccess(host: host) }
        let (lost, shown) = (account("lost"), account("shown"))
        let session = Session(accounts: [lost, shown])
        let route = AccountLifecycleStub.Route(lost, "myself")
        /// The site of `lost` does not answer `work`.
        func outage(_ work: @escaping @MainActor () async -> Void) async {
            AccountLifecycleStub.hold(route)
            let task = Task { await work() }
            await waitFor { AccountLifecycleStub.isWaiting(route) }
            AccountLifecycleStub.fail(route)
            await task.value
        }
        await outage { await session.restore() }
        XCTAssertNotNil(session.unreachable[lost.id])
        await outage { await session.reconnect() }
        XCTAssertEqual(session.reloadTick, 0, "nothing came back")

        // With one that was on screen all along.
        session.state(shown.id)?.error = URLError(.badServerResponse)
        Connectivity.shared.report(URLError(.notConnectedToInternet), host: lost.site.host()!)
        XCTAssertTrue(Connectivity.shared.isOffline)
        await session.reconnect()
        XCTAssertFalse(Connectivity.shared.isOffline)
        XCTAssertEqual(session.states.map(\.id), [lost.id, shown.id])
        XCTAssertTrue(session.states.allSatisfy { $0.error == nil })
        XCTAssertEqual(session.reloadTick, 1)

        // That one alone, then none.
        session.state(shown.id)?.error = URLError(.badServerResponse)
        await session.reconnect()
        XCTAssertEqual(session.reloadTick, 2)
        await session.reconnect()
        XCTAssertEqual(session.reloadTick, 2)
    }

    /// A launch with both accounts attached from their caches, `lost` with `answer` to its first check.
    private func launched(_ accounts: [Account], held lost: Account, _ answer: (AccountLifecycleStub.Route) -> Void)
        async -> Session
    {
        // Sites that other tests left offline would count here.
        for host in Connectivity.shared.offlineHosts { Connectivity.shared.reportSuccess(host: host) }
        for a in accounts { DiskCache.save(["name": "tester", "displayName": "Cached"], account: a, name: "me") }
        let route = AccountLifecycleStub.Route(lost, "myself")
        AccountLifecycleStub.hold(route)
        let session = Session(accounts: accounts)
        XCTAssertEqual(session.states.count, accounts.count)
        let restore = Task { await session.restore() }
        await waitFor { AccountLifecycleStub.isWaiting(route) }
        answer(route)
        await restore.value
        return session
    }

    /// CON-552: an account attached from its cache went on signing in every 20 s with a token Jira had refused.
    func testOnlyRetryOrANewTokenFollowsARejectedOne() async throws {
        let (rejected, down) = (account("invalid"), account("down"))
        let session = await launched([rejected, down], held: down) {
            AccountLifecycleStub.answer($0, "{}", status: 503, headers: ["Retry-After": "60"])
        }
        let asked = AccountLifecycleStub.Route(rejected, "myself")
        let state = try XCTUnwrap(session.state(rejected.id))
        XCTAssertEqual(state.mark?.isRejectedSignIn, true)
        XCTAssertEqual((session.state(down.id)?.error as? JiraError)?.status, 503)
        XCTAssertTrue(AccountLifecycleStub.takeSeen(asked))

        // Two rounds of the loop: the site that was down comes back with the first. Jira answers some requests whoever
        // asks, and that is no word on the token.
        for _ in 0..<2 {
            _ = try await state.client.issue("LATE-9")
            await session.reconnect(automatic: true)
        }
        XCTAssertFalse(AccountLifecycleStub.takeSeen(asked), "the refused token went out again")
        XCTAssertEqual(state.mark?.isRejectedSignIn, true)
        XCTAssertNil(session.state(down.id)?.error)
        XCTAssertEqual(session.reloadTick, 1)

        await session.reconnect()  // Retry in an empty list
        XCTAssertTrue(AccountLifecycleStub.takeSeen(asked))
        await session.retry(rejected)  // and in the sidebar's menu
        XCTAssertTrue(AccountLifecycleStub.takeSeen(asked))

        // Its site stops answering: only an answer ends Working Offline, so it is asked until there is one.
        let host = try XCTUnwrap(rejected.site.host())
        Connectivity.shared.report(URLError(.timedOut), host: host)
        await session.reconnect(automatic: true)
        XCTAssertTrue(AccountLifecycleStub.takeSeen(asked))
        XCTAssertFalse(Connectivity.shared.offlineHosts.contains(host))
        await session.reconnect(automatic: true)
        XCTAssertFalse(AccountLifecycleStub.takeSeen(asked))

        var fresh = rejected
        fresh.token = "valid"
        let repaired = try await session.add(fresh)
        XCTAssertTrue(repaired === state)
        XCTAssertNil(state.mark)
    }

    /// CON-552: a refusal that passed left its mark for the rest of the run, over lists that loaded with the same token.
    func testATokenThatJiraTakesAgainIsCheckedOnce() async throws {
        let user = account("valid")
        let (everywhere, check) = (AccountLifecycleStub.Route(user, "*"), AccountLifecycleStub.Route(user, "myself"))
        AccountLifecycleStub.refuse(everywhere)
        let session = await launched([user], held: user) { AccountLifecycleStub.answer($0, "{}", status: 401) }
        let state = try XCTUnwrap(session.state(user.id))
        _ = AccountLifecycleStub.takeSeen(check)
        /// What a list or a page asks for.
        func ask() async { _ = try? await state.client.issue("LATE-9") }
        for _ in 0..<2 {
            await ask()
            await session.reconnect(automatic: true)
        }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(AccountLifecycleStub.count(check), 0, "the refused token went out again")
        XCTAssertEqual(state.mark?.isRejectedSignIn, true)

        AccountLifecycleStub.refuse(everywhere, false)
        for _ in 0..<3 { await ask() }
        await waitFor("the mark stays") { state.mark == nil && session.reloadTick == 1 }
        XCTAssertEqual(state.projects.map(\.key), ["QA"])
        await ask()
        await session.reconnect(automatic: true)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(AccountLifecycleStub.count(check), 1)
        XCTAssertEqual(session.reloadTick, 1)
    }

    /// CON-552: that check can be refused in its turn, by one of several servers. Its own answers ask for no other.
    func testACheckRefusedAgainWaitsForTheNextAnswer() async throws {
        let user = account("valid")
        let check = AccountLifecycleStub.Route(user, "myself")
        AccountLifecycleStub.refuse(check)
        let session = await launched([user], held: user) { AccountLifecycleStub.answer($0, "{}", status: 401) }
        let state = try XCTUnwrap(session.state(user.id))
        _ = AccountLifecycleStub.takeSeen(check)
        for n in 1...2 {
            // An answer to a request from before the refusal is no news, and a busy Mac takes its time to hear of that.
            for _ in 0..<100 where AccountLifecycleStub.count(check) < n {
                _ = try await state.client.issue("LATE-9")
                try await Task.sleep(for: .milliseconds(50))
            }
            try await Task.sleep(for: .milliseconds(300))
            XCTAssertEqual(AccountLifecycleStub.count(check), n)
            XCTAssertEqual(state.mark?.isRejectedSignIn, true)
        }
        XCTAssertEqual(session.reloadTick, 0)
    }

    /// CON-552: what a captive portal or a proxy answers in Jira's place is no word on the token. It is an outage, and
    /// no alert: the list, there before the account's check at most launches, left one on screen.
    func testAPortalInFrontOfJiraIsAnOutage() async throws {
        for host in Connectivity.shared.offlineHosts { Connectivity.shared.reportSuccess(host: host) }
        let login = URL(string: "http://portal.invalid/login")!
        for (status, url) in [(200, nil), (401, nil), (200, login), (401, login)] {
            let what = "\(status) \(url?.absoluteString ?? "in place")"
            let caught = account("valid")
            let check = AccountLifecycleStub.Route(caught, "myself")
            DiskCache.save(["name": "tester", "displayName": "Cached"], account: caught, name: "me")
            AccountLifecycleStub.setPortal(caught, .init(status: status, url: url))
            AccountLifecycleStub.hold(check)
            let session = Session(accounts: [caught])
            let state = try XCTUnwrap(session.state(caught.id))
            let restore = Task { await session.restore() }
            await waitFor { AccountLifecycleStub.isWaiting(check) }
            let list = IssueListStore()
            await list.load(ListFilters(account: caught.id, project: "QA"), accounts: [state])
            XCTAssertNil(list.error, what)
            XCTAssertTrue(Connectivity.shared.offlineHosts.contains(state.host), what)
            do {
                try await state.client.assign("QA-1", to: "tester")
                XCTFail("\(what): a write nobody took passed")
            } catch {
                XCTAssertTrue(error.isOffline, what)
                // In the alert, the Outbox and the sidebar's tooltip: words, not the code of an error made here.
                XCTAssertEqual(error.localizedDescription, String(localized: "Couldn’t reach \(state.host)"), what)
            }

            AccountLifecycleStub.release(check)
            await restore.value
            XCTAssertEqual(state.mark?.isRejectedSignIn, false, what)
            XCTAssertEqual(state.mark?.localizedDescription, String(localized: "Couldn’t reach \(state.host)"), what)
            await session.reconnect(automatic: true)
            XCTAssertEqual(AccountLifecycleStub.count(check), 2, what)
            XCTAssertNotNil(state.mark, what)

            AccountLifecycleStub.setPortal(caught, nil)
            await session.reconnect(automatic: true)
            XCTAssertNil(state.mark, what)
            XCTAssertFalse(Connectivity.shared.offlineHosts.contains(state.host), what)
            XCTAssertEqual(session.reloadTick, 1, what)
            XCTAssertNil(list.error, what)
        }
    }

    /// CON-543: a page with no copy on this Mac stood on its spinner for as long as Jira did not answer.
    func testAPageWithNothingToShowSaysThatItsSiteIsOffline() async throws {
        // What brings Jira back: the button, the loop's round, another request that got through, or that just before the
        // page hears that its own was lost, as on a busy Mac.
        let ways: [@MainActor (Session, String, SpokenWindow, IssueDetailStore) async -> Void] = [
            { _, _, window, _ in XCTAssertEqual(window.element("Retry")?.accessibilityPerformPress?(), true) },
            { session, _, _, _ in await session.reconnect(automatic: true) },
            { _, host, _, _ in Connectivity.shared.reportSuccess(host: host) },
            { _, host, _, store in
                Connectivity.shared.reportSuccess(host: host)
                store.lost = .now
            },
        ]
        for (i, back) in ways.enumerated() {
            let user = account("valid")
            let session = await launched([user], held: user) { AccountLifecycleStub.release($0) }
            let target = IssueTarget(accountID: user.id, key: "LATE-9")
            AccountLifecycleStub.setDown(user, true)
            let store = IssueDetailStore()
            let window = SpokenWindow(
                IssueWindow(target: .constant(target), store: store).environment(session)
                    .frame(width: 700, height: 600))
            defer { window.close() }
            await waitFor("no reason, no Retry") { window.element("Retry") != nil }
            XCTAssertNil(store.issue)
            XCTAssertNil(store.error, "an alert as well")

            await session.reconnect(automatic: true)
            XCTAssertNotNil(window.element("Retry"), "still down")

            AccountLifecycleStub.setDown(user, false)
            await back(session, user.site.host()!, window, store)
            await waitFor("way \(i) did not load the page") { store.issue?.key == target.key }
            await waitFor("way \(i) left the reason") { window.element("Retry") == nil }
        }
    }

    /// CON-543: with the rest of its site answering, a lost issue was no lost connection: its page spun for a minute
    /// without a word, or loaded anew with every one of those answers.
    func testAPageWhoseIssueAloneIsLostSaysSoAndDoesNotAskWithoutEnd() async throws {
        for delay in [0, 0.3] {  // before or after the others are answered
            let user = account("valid")
            let session = await launched([user], held: user) { AccountLifecycleStub.release($0) }
            let target = IssueTarget(accountID: user.id, key: "LATE-9")
            let route = AccountLifecycleStub.Route(user, target.key)
            AccountLifecycleStub.lose(route, after: delay)
            let store = IssueDetailStore()
            let window = SpokenWindow(
                IssueWindow(target: .constant(target), store: store).environment(session)
                    .frame(width: 700, height: 600))
            defer { window.close() }
            await waitFor("no reason, no Retry") { window.element("Retry") != nil }
            /// Others get through until the page's load is over and its site counts as answering.
            func settle() async throws {
                for _ in 0..<50 {
                    _ = try await JiraClient(account: user).myself()
                    let answers = !Connectivity.shared.offlineHosts.contains(user.site.host()!)
                    if answers, store.asking == nil, store.lost != nil { return }
                }
                XCTFail("the page does not come to rest")
            }
            for _ in 0..<5 { _ = try await JiraClient(account: user).myself() }
            try await settle()
            try await Task.sleep(for: .seconds(1))
            XCTAssertNotNil(window.element("Retry"), "the reason went, the page did not come")
            XCTAssertNil(store.error, "an alert as well")
            let asked = AccountLifecycleStub.count(route)
            XCTAssertLessThanOrEqual(asked, 2, "the first load and one more")

            func retry() { XCTAssertEqual(window.element("Retry")?.accessibilityPerformPress?(), true) }
            retry()
            await waitFor("Retry asked for nothing") { AccountLifecycleStub.count(route) > asked }
            try await settle()
            await waitFor("the reason did not come back") { window.element("Retry") != nil }
            AccountLifecycleStub.lose(route, after: nil)
            retry()
            await waitFor("Retry did not load the page") { store.issue?.key == target.key }
            await waitFor("the reason stayed") { window.element("Retry") == nil }
            XCTAssertEqual(session.reloadTick, 0, "one page is no reason to load them all")
        }
    }

    /// Jira answers, and refuses the token: that is no lost connection.
    func testAPageRefusedForItsTokenDoesNotSayOffline() async throws {
        let user = account("valid")
        let session = await launched([user], held: user) { AccountLifecycleStub.release($0) }
        let target = IssueTarget(accountID: user.id, key: "LATE-9")
        let route = AccountLifecycleStub.Route(user, target.key)
        AccountLifecycleStub.hold(route)
        let store = IssueDetailStore()
        let window = SpokenWindow(
            IssueWindow(target: .constant(target), store: store).environment(session).frame(width: 700, height: 600))
        defer { window.close() }
        await waitFor("not asked") { AccountLifecycleStub.isWaiting(route) }
        AccountLifecycleStub.answer(route, "{}", status: 401)
        await waitFor("no reason") { store.error != nil }
        XCTAssertNil(window.element("Retry"))
    }

    /// The main window on project LATE's list, across every account.
    private func lateWindow(_ session: Session) -> NSWindow {
        session.lastFilters = ListFilters(project: "LATE")
        let window = NSWindow(
            contentRect: NSRect(x: -30_000, y: -30_000, width: 1100, height: 700),
            styleMask: [.titled, .resizable],
            backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: RootView().environment(session))
        window.orderFrontRegardless()
        return window
    }

    /// CON-522: after Clear Cache the accounts sign in one by one, the window up with the first, and All Accounts went
    /// on without the others. Each change of the accounts loads the list once, a launch with the caches there too.
    func testAListAcrossAccountsLoadsOnceMoreAsAnotherSignsIn() async throws {
        let (first, late, added) = (account("late-1"), account("late-2"), account("late-3"))
        /// The list shows an issue of each of `accounts`, each asked for it once.
        func loadedOnce(_ accounts: [Account], in window: NSWindow, line: UInt = #line) async throws {
            func rows(_ view: NSView) -> Int? {
                (view as? IssueOutline)?.numberOfRows ?? view.subviews.lazy.compactMap(rows).first
            }
            await waitFor("rows", line: line) { window.contentView.flatMap(rows) == accounts.count }
            try await Task.sleep(for: .milliseconds(300))  // a second load would start behind the first
            XCTAssertEqual(AccountLifecycleStub.takeLists(), accounts.map(\.token), line: line)
        }

        let route = AccountLifecycleStub.Route(late, "myself")
        AccountLifecycleStub.hold(route)
        let session = Session(accounts: [first, late])
        let restore = Task { await session.restore() }
        await waitFor { AccountLifecycleStub.isWaiting(route) && !session.isRestoring }
        let cold = lateWindow(session)
        defer { cold.close() }
        try await loadedOnce([first], in: cold)
        AccountLifecycleStub.release(route)
        await restore.value
        try await loadedOnce([first, late], in: cold)
        _ = try await session.add(added)
        try await loadedOnce([first, late, added], in: cold)
        session.remove(added)
        try await loadedOnce([first, late], in: cold)
        await DiskCache.drained()

        let relaunched = Session(accounts: [first, late])
        XCTAssertFalse(relaunched.isRestoring)
        let warm = lateWindow(relaunched)
        defer { warm.close() }
        await relaunched.restore()
        try await loadedOnce([first, late], in: warm)
        XCTAssertEqual(relaunched.reloadTick, 0)
    }

    /// CON-523: an account dragged to another place in the sidebar left All Accounts without its timed refresh, and the
    /// next write or ⌘R opened the list anew, at its top.
    func testAListAcrossAccountsRefreshesInItsPlaceAfterTheAccountsAreReordered() async throws {
        let accounts = [account("long-1"), account("long-2")]
        let session = Session(accounts: accounts)
        await session.restore()
        let window = lateWindow(session)
        defer { window.close() }
        func outline(_ view: NSView) -> IssueOutline? {
            (view as? IssueOutline) ?? view.subviews.lazy.compactMap(outline).first
        }
        await waitFor("rows") { window.contentView.flatMap(outline)?.numberOfRows == 80 }
        let list = try XCTUnwrap(window.contentView.flatMap(outline))
        let clip = try XCTUnwrap(list.enclosingScrollView?.contentView)
        try await Task.sleep(for: .milliseconds(500))
        list.scrollRowToVisible(40)
        try await Task.sleep(for: .milliseconds(500))  // the rows come into sight are measured
        let (place, rows) = (clip.bounds.minY, list.coordinator?.parent?.rows.map(\.id))
        XCTAssertGreaterThan(place, 500)
        _ = AccountLifecycleStub.takeLists()
        func loads() async throws -> [String] {
            try await Task.sleep(for: .milliseconds(500))
            XCTAssertEqual(clip.bounds.minY, place, accuracy: 1)
            XCTAssertEqual(list.coordinator?.parent?.rows.map(\.id), rows)
            return AccountLifecycleStub.takeLists()
        }

        for _ in 0..<2 {  // there and back
            session.moveAccounts(fromOffsets: [0], toOffset: 2)
            let moved = try await loads()
            XCTAssertEqual(moved, [])
            session.recoveredInBackground.send()  // an automatic load, as the timer's
            let timed = try await loads()
            XCTAssertEqual(timed, accounts.map(\.token))
            session.listTick += 1  // a write
            let written = try await loads()
            XCTAssertEqual(written, accounts.map(\.token))
        }
    }

    /// CON-523: with no cache, the restored windows of the slower account said that it was no longer signed in, and a
    /// draft of it that its issue was unavailable.
    func testWindowsOfAnAccountStillSigningInWaitForIt() async {
        let (first, late) = (account("late-1"), account("late-2"))
        let route = AccountLifecycleStub.Route(late, "myself")
        AccountLifecycleStub.hold(route)
        let session = Session(accounts: [first, late])
        let restore = Task { await session.restore() }
        await waitFor { AccountLifecycleStub.isWaiting(route) && !session.isRestoring }
        let target = IssueTarget(accountID: late.id, key: "LATE-1")
        Drafts.shared.update(target) { $0.comment = "Keep this" }
        defer { Drafts.shared.update(target) { $0 = IssueDraft() } }
        let windows = [
            SpokenWindow(IssueWindow(target: .constant(target)).environment(session)),
            SpokenWindow(BoardView(target: BoardTarget(accountID: late.id, projectKey: "LATE")).environment(session)),
            SpokenWindow(HistoryView(target: target).environment(session)),
            SpokenWindow(
                DraftDetail(selection: .constant(.message(target, root: nil))).environment(session)
                    .frame(width: 610, height: 700)),
        ]
        defer { for window in windows { window.close() } }
        try? await Task.sleep(for: .milliseconds(300))
        for window in windows {
            XCTAssertNil(window.element("Close"))
            XCTAssertNil(window.element("Retry"))
        }
        // A failed check is recoverable. Only a removed account should show the sign-out message.
        AccountLifecycleStub.fail(route)
        await restore.value
        for window in windows {
            await waitFor("Retry") { window.element("Retry") != nil }
            XCTAssertNil(window.element("Close"))
        }
    }

    /// CON-542: the first letter typed in a restored draft whose account was still signing in took the account and the
    /// project off it, and the next launch opened the text under another account.
    func testADraftKeepsItsProjectWhileItsAccountSignsIn() async throws {
        for picks in [false, true] {
            let (first, late) = (account("first"), account("late"))
            let route = AccountLifecycleStub.Route(late, "myself")
            AccountLifecycleStub.hold(route)
            let session = Session(accounts: [first, late])
            let restore = Task { await session.restore() }
            await waitFor { AccountLifecycleStub.isWaiting(route) && session.state(first.id) != nil }
            let request = CreateRequest(accountID: late.id, projectKey: "QA")
            Drafts.shared.set(
                CreateDraft(request: request, accountID: late.id, projectKey: "QA", summary: "Saved", text: "Text"))
            defer { Drafts.shared.removeCreate(request.id) }
            let window = NSWindow(
                contentViewController: NSHostingController(
                    rootView: CreateIssueView(request: request, session: session).environment(session)))
            window.isReleasedWhenClosed = false
            defer { window.close() }
            window.layoutIfNeeded()
            func views(_ v: NSView) -> [NSView] { [v] + v.subviews.flatMap(views) }
            func all<V: NSView>(_: V.Type) -> [V] { window.contentView.map(views)?.compactMap { $0 as? V } ?? [] }
            var project: NSPopUpButton? { all(NSPopUpButton.self).first { $0.accessibilityLabel() == "Project" } }
            var shown: ProjectChoice? { project?.selectedItem?.representedObject as? ProjectChoice }
            /// What the next launch reads.
            func saved() throws -> CreateDraft? {
                let data = try XCTUnwrap(UserDefaults.conductor.data(forKey: "createDrafts"))
                return try JSONDecoder().decode([CreateDraft].self, from: data).first { $0.id == request.id }
            }

            XCTAssertNil(shown)
            let summary = try XCTUnwrap(all(NSTextField.self).first { $0.stringValue == "Saved" })
            window.makeFirstResponder(summary)
            let editor = try XCTUnwrap(summary.currentEditor() as? NSTextView)
            editor.insertText("Typed", replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
            await waitFor("not saved") { (try? saved())?.summary == "Typed" }
            var draft = try XCTUnwrap(try saved())
            XCTAssertEqual(draft.accountID, late.id)
            XCTAssertEqual(draft.projectKey, "QA")
            XCTAssertEqual(draft.text, "Text")

            let owner = picks ? first : late
            if picks {
                let popUp = try XCTUnwrap(project)
                popUp.select(
                    popUp.itemArray.first { ($0.representedObject as? ProjectChoice)?.accountID == first.id })
                popUp.sendAction(popUp.action, to: popUp.target)
                await waitFor("the pick is not saved") { (try? saved())?.accountID == first.id }
            }
            AccountLifecycleStub.release(route)
            await restore.value
            await waitFor("no project") { shown?.accountID == owner.id }
            try await Task.sleep(for: .milliseconds(200))  // the types of the project come behind
            XCTAssertEqual(shown?.accountID, owner.id)
            draft = try XCTUnwrap(try saved())
            XCTAssertEqual(draft.accountID, owner.id)
            XCTAssertEqual(draft.projectKey, "QA")
            XCTAssertEqual([draft.summary, draft.text], ["Typed", "Text"])

            // The next launch, both accounts in.
            let model = CreateIssueModel(request: request, session: session)
            XCTAssertEqual(model.choice?.accountID, owner.id)
            XCTAssertEqual(model.project?.key, "QA")
            XCTAssertEqual([model.summary, model.text], ["Typed", "Text"])
        }
    }

    /// CON-523: a History window restored with no cache asked for its issue's changes before the account was in, and
    /// then never again.
    func testAHistoryWindowAsksOnceItsAccountIsIn() async {
        let late = account("late-1")
        let route = AccountLifecycleStub.Route(late, "myself")
        AccountLifecycleStub.hold(route)
        let session = Session(accounts: [late])
        let restore = Task { await session.restore() }
        await waitFor { AccountLifecycleStub.isWaiting(route) }
        let target = IssueTarget(accountID: late.id, key: "LATE-1")
        func window() -> NSWindow {
            let window = NSWindow(
                contentViewController: NSHostingController(
                    rootView: HistoryView(target: target).environment(session)))
            window.isReleasedWhenClosed = false
            window.orderFrontRegardless()
            return window
        }
        func spins(_ view: NSView?) -> Bool {
            view is NSProgressIndicator || view?.subviews.contains(where: spins) == true
        }
        let restored = window()
        defer { restored.close() }
        await waitFor("no spinner") { spins(restored.contentView) }
        try? await Task.sleep(for: .milliseconds(300))
        AccountLifecycleStub.release(route)
        await restore.value
        // One opened now gets its answer (the stub's refusal); so does the one that was there.
        let opened = window()
        defer { opened.close() }
        await waitFor("opened") { !spins(opened.contentView) }
        await waitFor("restored") { !spins(restored.contentView) }
    }

    func testLateRestoreDoesNotOverwriteProfileAfterReaddingIdenticalCredentials() async throws {
        let account = account("valid")
        let route = AccountLifecycleStub.Route(account, "myself")
        AccountLifecycleStub.hold(route)
        defer { AccountLifecycleStub.release(route) }
        let session = Session(accounts: [account])
        let restore = Task { await session.restore() }
        await waitFor { AccountLifecycleStub.isWaiting(route) }
        session.remove(account)
        let st = try await session.add(account)

        AccountLifecycleStub.release(route, displayName: "Old response")
        await restore.value
        await DiskCache.drained()
        let cached: JiraUser? = DiskCache.load(account: st.account, name: "me")
        XCTAssertEqual(cached?.displayName, "valid")
        XCTAssertTrue(session.state(account.id) === st)
        XCTAssertNil(st.error)
        XCTAssertTrue(session.unreachable.isEmpty)
        XCTAssertEqual(session.states.map(\.id), [account.id])
        XCTAssertEqual(session.accounts, [account])
    }
}
