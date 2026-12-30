import UserNotifications
import XCTest

@testable import Conductor

/// Synthetic accounts and an isolated preferences domain. Never address the user's Keychain or notification center.
@MainActor final class SignOutTests: XCTestCase {
    private func account(_ user: String = "first", site: URL? = nil) -> Account {
        Account(
            site: site ?? URL(string: "https://\(UUID().uuidString.lowercased()).invalid/jira")!,
            email: user, token: "fixture")
    }

    private func preferences() -> UserDefaults {
        let suite = "SignOutTests.\(UUID())"
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: suite) }
        return UserDefaults(suiteName: suite)!
    }

    func testFailedKeychainRemovalKeepsAccountAndLocalDataUntilRetry() {
        let defaults = preferences()
        let user = account()
        defer { DiskCache.remove(user) }
        DiskCache.save("visible", account: user, name: "issue-QA-14")
        let session = Session(accounts: [user], defaults: defaults)
        let state = AccountState(account: user, defaults: defaults)
        session.attach(state)
        state.rename("Private list")
        session.recordSearch("private search")
        session.addPreset(name: "Pinned", filters: Smart.assigned.filters(account: user.id))
        var saves = 0
        XCTAssertFalse(
            session.remove(user) { proposed in
                saves += 1
                XCTAssertTrue(proposed.isEmpty)
                return false
            })
        XCTAssertEqual(saves, 1)
        XCTAssertEqual(session.accounts, [user])
        XCTAssertTrue(session.state(user.id) === state)
        XCTAssertTrue(state.accepts(state.client))
        XCTAssertEqual(session.recentSearches, ["private search"])
        XCTAssertEqual(session.customPresets.map(\.name), ["Pinned"])
        XCTAssertEqual(defaults.string(forKey: "accountTitle.\(user.id)"), "Private list")
        XCTAssertEqual(DiskCache.load(String.self, account: user, name: "issue-QA-14"), "visible")

        XCTAssertTrue(
            session.remove(user) { proposed in
                XCTAssertTrue(session.state(user.id) === state)
                XCTAssertFalse(user.cacheAccess.isRemoved)
                return proposed.isEmpty
            })
        XCTAssertTrue(session.accounts.isEmpty)
        XCTAssertFalse(session.isSignedIn)
        XCTAssertTrue(user.cacheAccess.isRemoved)
        XCTAssertTrue(session.recentSearches.isEmpty)
        XCTAssertTrue(session.customPresets.isEmpty)
        state.rename("Late rename")
        state.setColor("Late color")
        XCTAssertNil(defaults.object(forKey: "accountTitle.\(user.id)"))
        XCTAssertNil(defaults.object(forKey: "accountColor.\(user.id)"))
        let fresh = account(site: user.site)
        XCTAssertNil(DiskCache.load(String.self, account: fresh, name: "issue-QA-14"))
        let next = Session(accounts: [fresh], defaults: defaults)
        XCTAssertTrue(
            next.remove(user) { _ in
                XCTFail("An old confirmation cannot remove a new sign-in")
                return false
            })
        XCTAssertEqual(next.accounts, [fresh])
        XCTAssertFalse(fresh.cacheAccess.isRemoved)
        DiskCache.save("current", account: fresh, name: "issue-QA-14")
        XCTAssertNil(DiskCache.load(String.self, account: user, name: "issue-QA-14"))
        XCTAssertEqual(DiskCache.load(String.self, account: fresh, name: "issue-QA-14"), "current")
    }

    func testRemovingUnreachableAccountOnSharedHostPreservesOtherOwnersAndGlobalPresets() throws {
        let defaults = preferences()
        let user = account()
        let other = account("second", site: user.site)
        let mine = Smart.assigned.filters(account: user.id)
        let theirs = Smart.assigned.filters(account: other.id)
        let all = Smart.assigned.filters(account: nil)
        var subset = all
        subset.accounts = [user.id, other.id]
        defaults.set(try JSONEncoder().encode(mine), forKey: "lastList")
        defaults.set(["QA-14"], forKey: "unsentWrites")
        let session = Session(accounts: [user, other], defaults: defaults)
        XCTAssertNil(session.state(user.id))
        session.navigationRequest = mine
        session.launchPreview = IssueTarget(accountID: user.id, key: "QA-14")
        session.addPreset(name: "Mine", filters: mine)
        session.addPreset(name: "Theirs", filters: theirs)
        session.addPreset(name: "Both", filters: subset)
        session.addPreset(name: "Global", filters: all)
        session.hidePreset("\(user.id):filter:3")
        session.hidePreset("\(other.id):filter:3")
        let legacy = Spotlight.wholeKey(try XCTUnwrap(user.site.host()))
        let removed = Spotlight.wholeKey(user.id.uuidString)
        let kept = Spotlight.wholeKey(other.id.uuidString)
        for key in [legacy, removed, kept] { defaults.set(10, forKey: key) }
        XCTAssertNotEqual(Spotlight.identifier("QA-14", account: user), Spotlight.identifier("QA-14", account: other))
        XCTAssertTrue(session.remove(user) { $0 == [other] })
        XCTAssertNil(session.lastFilters)
        XCTAssertNil(session.navigationRequest)
        XCTAssertNil(session.launchPreview)
        XCTAssertNil(defaults.object(forKey: "lastList"))
        XCTAssertNil(defaults.object(forKey: "unsentWrites"))
        XCTAssertNil(defaults.object(forKey: legacy))
        XCTAssertNil(defaults.object(forKey: removed))
        XCTAssertEqual(defaults.integer(forKey: kept), 10)
        XCTAssertEqual(session.accounts, [other])

        let restored = Session(accounts: [other], defaults: defaults)
        XCTAssertEqual(restored.hiddenPresets, ["\(other.id):filter:3"])
        XCTAssertEqual(restored.customPresets.map(\.name), ["Theirs", "Both", "Global"])
        XCTAssertEqual(restored.customPresets.map(\.filters), [theirs, theirs, all])
        XCTAssertTrue(restored.remove(other) { $0.isEmpty })
        XCTAssertEqual(restored.customPresets.map(\.name), ["Global"])
    }

    func testDraftsSurviveFailureButNotRetryOrALateReply() throws {
        let user = account()
        let other = account("second", site: user.site)
        let session = Session(accounts: [user, other], defaults: preferences())
        let target = IssueTarget(accountID: user.id, key: "QA-14")
        let drafts = Drafts.shared
        let mine = CreateDraft(request: CreateRequest(accountID: user.id), summary: "Private")
        let moved = CreateDraft(
            request: CreateRequest(accountID: user.id, cloneKey: target.key), accountID: other.id,
            projectKey: "QA", summary: "Keep", lossyClone: user.site)
        defer {
            drafts.keep(target) { $0 = IssueDraft() }
            drafts.removeCreate(mine.id)
            drafts.removeCreate(moved.id)
        }
        drafts.send(target, text: "pending", mentions: [:])
        drafts.keep(target) { $0.keepReply("1", text: "reply", mentions: [:]) }
        drafts.set(mine)
        drafts.set(moved)
        XCTAssertFalse(session.remove(user) { _ in false })
        XCTAssertTrue(drafts.sending.contains(target))
        XCTAssertEqual(drafts[target].pendingComment?.text, "pending")
        XCTAssertTrue(drafts.creates.contains(mine))

        XCTAssertTrue(session.remove(user) { $0 == [other] })
        drafts.sent(target, ok: false)
        drafts.keep(mine.id, text: "late")
        XCTAssertFalse(drafts.sending.contains(target))
        XCTAssertNil(drafts.issues[target])
        XCTAssertFalse(drafts.createTitles.contains { $0.id == mine.id })
        let issueData = try XCTUnwrap(UserDefaults.standard.data(forKey: "issueDrafts"))
        XCTAssertNil(try JSONDecoder().decode([IssueTarget: IssueDraft].self, from: issueData)[target])
        let createData = try XCTUnwrap(UserDefaults.standard.data(forKey: "createDrafts"))
        let onDisk = try JSONDecoder().decode([CreateDraft].self, from: createData)
        XCTAssertFalse(onDisk.contains { $0.id == mine.id })
        let kept = try XCTUnwrap(onDisk.first { $0.id == moved.id })
        XCTAssertEqual(kept.summary, "Keep")
        XCTAssertEqual(kept.request.accountID, other.id)
        XCTAssertNil(kept.request.cloneKey)
        XCTAssertNil(kept.lossyClone)
    }

    func testBinForgetsFilesAndQueuedRestoresEvenAfterSigningBackIn() async throws {
        let user = account()
        let other = account("second", site: user.site)
        let session = Session(accounts: [user, other], defaults: preferences())
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appending(path: UUID().uuidString)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        let file = dir.appending(path: "items.json")
        let bin = Bin(file: file)
        func addAttachment(_ name: String, _ owner: Account) throws {
            try Data(name.utf8).write(to: dir.appending(path: name))
            bin.put(.attachment(filename: "same.txt", file: name), account: owner, key: "QA-14")
        }
        try addAttachment("mine", user)
        try addAttachment("theirs", other)
        var shared = Smart.assigned.filters(account: nil)
        shared.accounts = [user.id, other.id]
        bin.put(.preset(CustomPreset(id: UUID(), name: "Shared", filters: shared)), account: nil, key: "")
        let mine = CustomPreset(id: UUID(), name: "Mine", filters: Smart.assigned.filters(account: user.id))
        bin.put(.preset(mine), account: user.id, key: "")
        let restore = bin.restore(try XCTUnwrap(bin.items.first), session: session)
        XCTAssertTrue(session.remove(user) { $0 == [other] })
        bin.forget(account: user.id)
        try await restore.value
        XCTAssertTrue(session.customPresets.isEmpty)
        try addAttachment("late", user)
        XCTAssertFalse(fm.fileExists(atPath: dir.appending(path: "mine").path))
        XCTAssertFalse(fm.fileExists(atPath: dir.appending(path: "late").path))
        XCTAssertEqual(try Data(contentsOf: dir.appending(path: "theirs")), Data("theirs".utf8))
        let restored = Bin(file: file)
        XCTAssertEqual(restored.items.map(\.accountID), [other.id, other.id])
        guard case .preset(let narrowed) = restored.items.first?.kind else { return XCTFail("Missing shared preset") }
        XCTAssertEqual(narrowed.filters.account, other.id)
        XCTAssertNil(narrowed.filters.accounts)
        try addAttachment("fresh", account(site: user.site))
        XCTAssertEqual(bin.items.count, 3)
        bin.forget(account: user.id)
    }

    func testRestorationForgetsRemovedWindowsAndListsButKeepsOtherAccounts() throws {
        let user = account()
        let other = account("second", site: user.site)
        let defaults = preferences()
        let targets = [user, other].map { IssueTarget(accountID: $0.id, key: "QA-14") }
        let places = [[user.id], [user.id, other.id], [other.id]].map {
            ScrollMemory.Place(list: ListKey(accounts: $0, jql: "project = QA"), anchors: [], deep: false)
        }
        defaults.set(try JSONEncoder().encode(targets), forKey: "lastIssueWindows")
        defaults.set(try JSONEncoder().encode(places), forKey: "listPlaces")
        defaults.set("\(user.id)|QA", forKey: "lastCreateProject")
        defaults.set(["\(user.id)|QA-14", "\(other.id)|QA-14"], forKey: "collapsedEpics")
        defaults.set(["QA-14|comments"], forKey: "foldedSections")
        defaults.set(true, forKey: "allProjectsExpanded.\(user.id)")
        let session = Session(accounts: [user, other], defaults: defaults)
        XCTAssertTrue(session.remove(user) { $0 == [other] })
        let data = try XCTUnwrap(defaults.data(forKey: "lastIssueWindows"))
        XCTAssertEqual(try JSONDecoder().decode([IssueTarget].self, from: data), [targets[1]])
        XCTAssertEqual(ScrollMemory.stored(in: defaults).map(\.list), [places[2].list])
        XCTAssertEqual(defaults.stringArray(forKey: "collapsedEpics"), ["\(other.id)|QA-14"])
        for key in ["lastCreateProject", "foldedSections", "allProjectsExpanded.\(user.id)"] {
            XCTAssertNil(defaults.object(forKey: key))
        }
    }

    func testReminderAndDeliveredNoticeOwnershipIncludesLegacySiteOnlyRequests() {
        let user = account()
        let other = account("second", site: user.site)
        let key = "QA-14"
        func request(_ account: Account, legacy: Bool = false) -> UNNotificationRequest {
            let content = UNMutableNotificationContent()
            let url = JiraClient(account: account).browseURL(key).absoluteString
            content.userInfo =
                legacy ? ["url": url] : ["url": url, "accountID": account.id.uuidString, "issueKey": key]
            return UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        }
        XCTAssertNotEqual(Notifier.reminderID(user, key: key), Notifier.reminderID(other, key: key))
        XCTAssertTrue(Notifier.belongs(request(user), to: user))
        XCTAssertFalse(Notifier.belongs(request(other), to: user))
        XCTAssertTrue(Notifier.belongs(request(user, legacy: true), to: user))
        XCTAssertFalse(Notifier.belongs(request(account(), legacy: true), to: user))
    }

    func testOnlyTheRemovedAccountsQueuedWritesAreCancelled() async {
        let defaults = preferences()
        let user = account()
        let other = account("second", site: user.site)
        let session = Session(accounts: [user, other], defaults: defaults)
        let mine = AccountState(account: user, defaults: defaults)
        let theirs = AccountState(account: other, defaults: defaults)
        session.attach(mine)
        session.attach(theirs)
        // All three tasks wait on this turn of the main actor.
        let first = mine.writes.enqueue(["QA-14"]) { Task.isCancelled }
        let second = mine.writes.enqueue(["QA-14"]) { Task.isCancelled }
        let kept = theirs.writes.enqueue(["QA-14"]) { Task.isCancelled }
        XCTAssertTrue(session.remove(user) { $0 == [other] })
        let cancelled = await [first.value, second.value, kept.value]
        XCTAssertEqual(cancelled, [true, true, false])
    }

    func testQuitDoesNotRecreateSignedOutIssueNames() async {
        let defaults = preferences()
        let writes = OutgoingWrites(defaults: defaults)
        let user = account()
        let other = account("second", site: user.site)
        let first = writes.begin(["QA-14"], access: user.cacheAccess)
        let second = writes.begin(["QA-15"], access: other.cacheAccess)
        DiskCache.remove(user)
        await withCheckedContinuation { done in
            XCTAssertFalse(writes.mayQuit(within: .zero) { done.resume() })
            XCTAssertEqual(defaults.stringArray(forKey: "unsentWrites"), ["QA-15"])
            writes.refused(["QA-14"], access: user.cacheAccess)
            writes.refused(["QA-15"], access: other.cacheAccess)
            writes.end(first)
            writes.end(second)
        }
        XCTAssertEqual(defaults.stringArray(forKey: "unsentWrites"), ["QA-15"])
    }
}
