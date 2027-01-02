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
        session.recordSearch("private search", for: [user.id])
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
        XCTAssertEqual(session.recentSearches(for: [user.id]), ["private search"])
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
        XCTAssertTrue(session.recentSearches(for: [user.id]).isEmpty)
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

    func testRecentSearchesFollowTheExactAccountSelectionAcrossLaunches() {
        let defaults = preferences()
        let a = account()
        let b = account("second", site: a.site)
        let c = account("third")
        let session = Session(accounts: [a, b, c], defaults: defaults)
        let mine = Smart.assigned.filters(account: a.id)
        let theirs = Smart.assigned.filters(account: b.id)
        let all = Smart.assigned.filters(account: nil)
        var pair = all
        pair.accounts = [b.id, a.id]
        for (filters, query) in [(mine, "mine"), (theirs, "theirs"), (pair, "pair"), (all, "all")] {
            let ids = session.searchAccounts(for: filters)
            XCTAssertTrue(session.recentSearches(for: ids).isEmpty)
            session.recordSearch(query, for: ids)
        }

        let next = Session(accounts: [c, b, a], defaults: defaults)
        XCTAssertEqual(next.recentSearches(for: [a.id]), ["mine"])
        XCTAssertEqual(next.recentSearches(for: [b.id]), ["theirs"])
        XCTAssertEqual(next.recentSearches(for: [a.id, b.id]), ["pair"])
        XCTAssertEqual(next.recentSearches(for: next.searchAccounts(for: all)), ["all"])
        XCTAssertTrue(next.recentSearches(for: [c.id]).isEmpty)
        XCTAssertTrue(next.recentSearches(for: [b.id, c.id]).isEmpty)
    }

    func testPostingNamesTheDestinationOnlyWhenAnotherAccountKnowsThatKey() throws {
        let defaults = preferences()
        let a = account()
        let b = account("second")
        let session = Session(accounts: [a, b], defaults: defaults)
        let personal = AccountState(account: a, defaults: defaults)
        let work = AccountState(account: b, defaults: defaults)
        session.attach(personal)
        session.attach(work)
        personal.rename("Personal")
        work.rename("Work")
        let target = IssueTarget(accountID: a.id, key: "QA-42")
        let row = try JSONDecoder().decode(Issue.self, from: Data(issueJSON("QA-42").utf8))
        personal.rememberRow(row)
        work.rememberRow(try JSONDecoder().decode(Issue.self, from: Data(issueJSON("QA-43").utf8)))
        XCTAssertNil(session.postingAccount(for: target))
        work.rememberRow(row)
        XCTAssertEqual(session.postingAccount(for: target), "Personal")
        XCTAssertEqual(session.postingAccount(for: IssueTarget(accountID: b.id, key: "QA-42")), "Work")
        work.forgetRow("QA-42")
        XCTAssertNil(session.postingAccount(for: target))
        work.prefetched["QA-42"] = .now
        XCTAssertEqual(session.postingAccount(for: target), "Personal")
    }

    func testClearingOneAccountsCacheKeepsTheOtherAccountsCopiesAndSearchHistory() async throws {
        let defaults = preferences()
        let personal = account()
        let work = account("second", site: personal.site)
        let session = Session(accounts: [personal, work], defaults: defaults)
        let personalState = AccountState(account: personal, defaults: defaults)
        let workState = AccountState(account: work, defaults: defaults)
        session.attach(personalState)
        session.attach(workState)
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        let folders = ["cache", "images", "attachments"].map { root.appending(path: $0) }
        defer { try? FileManager.default.removeItem(at: root) }

        let stamp = Date(timeIntervalSince1970: 100)
        let personalKey = Spotlight.wholeKey(personal.id.uuidString)
        let workKey = Spotlight.wholeKey(work.id.uuidString)
        defaults.set(stamp, forKey: personalKey)
        defaults.set(stamp, forKey: workKey)
        personalState.prefetched = ["QA-1": stamp]
        workState.prefetched = ["QA-1": stamp]
        session.recordSearch("personal", for: [personal.id])
        session.recordSearch("work", for: [work.id])
        session.recordSearch("combined", for: [personal.id, work.id])

        let personalBytes = Data(repeating: 1, count: 13)
        let workBytes = Data(repeating: 2, count: 29)
        func fixtureFiles(for account: Account, data: Data) throws -> [URL] {
            try folders.map { folder in
                let directory = DiskCache.folder(account, in: folder)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                let file = directory.appending(path: "fixture")
                try data.write(to: file)
                return file
            }
        }
        let personalFiles = try fixtureFiles(for: personal, data: personalBytes)
        let workFiles = try fixtureFiles(for: work, data: workBytes)
        let personalSize = await DiskCache.size(in: folders, for: personal.id)
        let workSize = await DiskCache.size(in: folders, for: work.id)
        XCTAssertEqual(personalSize, Int64(folders.count * personalBytes.count))
        XCTAssertEqual(workSize, Int64(folders.count * workBytes.count))

        await session.clearCache(folders, for: personal.id)

        XCTAssertTrue(personalFiles.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
        XCTAssertEqual(
            try workFiles.map { try Data(contentsOf: $0) }, Array(repeating: workBytes, count: folders.count))
        let remainingPersonalSize = await DiskCache.size(in: folders, for: personal.id)
        let remainingWorkSize = await DiskCache.size(in: folders, for: work.id)
        XCTAssertEqual(remainingPersonalSize, 0)
        XCTAssertEqual(remainingWorkSize, workSize)
        XCTAssertTrue(personalState.prefetched.isEmpty)
        XCTAssertEqual(workState.prefetched, ["QA-1": stamp])
        let cold = Session(accounts: [personal, work], defaults: defaults)
        XCTAssertEqual(cold.accountName(personal), personalState.title)
        XCTAssertNil(defaults.object(forKey: personalKey))
        XCTAssertEqual(defaults.object(forKey: workKey) as? Date, stamp)
        XCTAssertEqual(session.recentSearches(for: [personal.id]), ["personal"])
        XCTAssertEqual(session.recentSearches(for: [work.id]), ["work"])
        XCTAssertEqual(session.recentSearches(for: [personal.id, work.id]), ["combined"])
    }

    func testSignOutForgetsOnlySearchesThatIncludedTheRemovedAccount() {
        let defaults = preferences()
        let a = account()
        let b = account("second", site: a.site)
        let c = account("third")
        let session = Session(accounts: [a, b, c], defaults: defaults)
        session.recordSearch("mine", for: [a.id])
        session.recordSearch("theirs", for: [b.id])
        session.recordSearch("shared", for: [a.id, b.id])
        session.recordSearch("unrelated", for: [b.id, c.id])
        session.recordSearch("everyone", for: [a.id, b.id, c.id])
        XCTAssertFalse(session.remove(a) { _ in false })
        XCTAssertEqual(session.recentSearches(for: [a.id, b.id]), ["shared"])
        XCTAssertTrue(session.remove(a) { $0 == [b, c] })
        session.recordSearch("late", for: [a.id])
        session.recordSearch("late", for: [a.id, b.id])
        XCTAssertEqual(session.recentSearches(for: session.searchAccounts(for: ListFilters())), ["unrelated"])

        let next = Session(accounts: [account(site: a.site), b, c], defaults: defaults)
        XCTAssertTrue(next.recentSearches(for: [a.id]).isEmpty)
        XCTAssertTrue(next.recentSearches(for: [a.id, b.id]).isEmpty)
        XCTAssertTrue(next.recentSearches(for: [a.id, b.id, c.id]).isEmpty)
        XCTAssertEqual(next.recentSearches(for: [b.id]), ["theirs"])
        XCTAssertEqual(next.recentSearches(for: [b.id, c.id]), ["unrelated"])
    }

    func testLegacySearchesStayWithTheOriginalSelectionAndCanBeClearedInSettings() {
        let defaults = preferences()
        let a = account()
        let b = account("second")
        let c = account("third")
        defaults.set(["old search"], forKey: "recentSearches")
        let session = Session(accounts: [a, b], defaults: defaults)
        XCTAssertEqual(session.recentSearches(for: [a.id, b.id]), ["old search"])
        XCTAssertTrue(session.recentSearches(for: [a.id]).isEmpty)
        XCTAssertTrue(session.recentSearches(for: [b.id]).isEmpty)

        let expanded = Session(accounts: [a, b, c], defaults: defaults)
        XCTAssertTrue(expanded.recentSearches(for: [a.id, b.id, c.id]).isEmpty)
        XCTAssertEqual(expanded.recentSearches(for: [a.id, b.id]), ["old search"])
        expanded.recordSearch("first", for: [a.id])
        expanded.recordSearch("second", for: [b.id])
        expanded.clearRecentSearches(including: a.id)
        let next = Session(accounts: [a, b, c], defaults: defaults)
        XCTAssertTrue(next.recentSearches(for: [a.id]).isEmpty)
        XCTAssertTrue(next.recentSearches(for: [a.id, b.id]).isEmpty)
        XCTAssertEqual(next.recentSearches(for: [b.id]), ["second"])
        next.clearRecentSearches()
        XCTAssertNil(defaults.object(forKey: "recentSearches"))
        XCTAssertTrue(next.recentSearches(for: [b.id]).isEmpty)
    }

    func testRecentSearchesTrimDeduplicateAndKeepTenPerAccount() {
        let a = account()
        let b = account("second")
        let session = Session(accounts: [a, b], defaults: preferences())
        session.recordSearch("query 1", for: [b.id])
        for n in 1...11 { session.recordSearch("query \(n)", for: [a.id]) }
        session.recordSearch("  query 5\n", for: [a.id])
        session.recordSearch(" x ", for: [a.id])
        session.recordSearch("no account", for: [])
        let expected = ["query 5"] + (2...11).reversed().filter { $0 != 5 }.map { "query \($0)" }
        XCTAssertEqual(session.recentSearches(for: [a.id]), expected)
        XCTAssertEqual(session.recentSearches(for: [b.id]), ["query 1"])
        XCTAssertTrue(session.recentSearches(for: []).isEmpty)
    }

    func testSavedFilterIconsSurviveEditingAndRestart() throws {
        let defaults = preferences()
        var filters = ListFilters()
        filters.text = "project = QA"
        let old = CustomPreset(id: UUID(), name: "Old", filters: filters)
        let data = try JSONEncoder().encode([old])
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("\"icon\""))
        defaults.set(data, forKey: "customPresets")
        let session = Session(accounts: [], defaults: defaults)
        XCTAssertEqual(session.preset(matching: filters)?.symbol, "bookmark")
        session.editPreset(old.id.uuidString, name: "Blocked", icon: "barrier")
        session.addPreset(name: "Next", filters: Smart.recent.filters(account: nil), icon: "star")
        let reopened = Session(accounts: [], defaults: defaults)
        let edited = try XCTUnwrap(reopened.preset(matching: filters))
        XCTAssertEqual(edited.id, old.id.uuidString)
        XCTAssertEqual(edited.name, "Blocked")
        XCTAssertEqual(edited.symbol, "barrier")
        XCTAssertEqual(reopened.customPresets.last?.symbol, "star")

        reopened.editPreset(edited.id, name: "Unknown", icon: "unknown.symbol")
        XCTAssertEqual(reopened.preset(matching: filters)?.symbol, "bookmark")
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
        session.addPreset(name: "Both", filters: subset, icon: "rubberduck")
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
        XCTAssertEqual(restored.customPresets.map(\.symbol), ["bookmark", "rubberduck", "bookmark"])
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
            projectKey: "QA", summary: "Keep", lossyClone: user.site,
            cloned: ClonedText(document: .document(markdown: "Private"), accountID: user.id, isWhole: true))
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
        XCTAssertFalse(drafts.createIDs.contains(mine.id))
        let issueData = try XCTUnwrap(UserDefaults.conductor.data(forKey: "issueDrafts"))
        XCTAssertNil(try JSONDecoder().decode([IssueTarget: IssueDraft].self, from: issueData)[target])
        let createData = try XCTUnwrap(UserDefaults.conductor.data(forKey: "createDrafts"))
        let onDisk = try JSONDecoder().decode([CreateDraft].self, from: createData)
        XCTAssertFalse(onDisk.contains { $0.id == mine.id })
        let kept = try XCTUnwrap(onDisk.first { $0.id == moved.id })
        XCTAssertEqual(kept.summary, "Keep")
        XCTAssertEqual(kept.request.accountID, other.id)
        XCTAssertNil(kept.request.cloneKey)
        XCTAssertNil(kept.lossyClone)
        XCTAssertNil(kept.cloned)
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
        bin.put(
            .preset(CustomPreset(id: UUID(), name: "Shared", filters: shared, icon: "squirrel")), account: nil, key: "")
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
        let item = try XCTUnwrap(restored.items.first)
        XCTAssertEqual(item.symbol, "squirrel")
        try await restored.restore(item, session: session).value
        XCTAssertEqual(session.customPresets.first?.symbol, "squirrel")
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

    func testSameIssuePreferencesSurviveRelaunchAndSignOutOnSharedAndSeparateSites() throws {
        for sameSite in [true, false] {
            let defaults = preferences()
            let a = account()
            let b = account("second", site: sameSite ? a.site : nil)
            let first = ListFilters.Sort(field: .created, descending: true)
            let second = ListFilters.Sort(field: .created, descending: false)
            func order(_ user: Account) -> ListFilters.Sort? {
                ChildSorts.decode(defaults.data(forKey: ChildSorts.key(user.id)) ?? Data())["QA-14"]
            }
            Folds.save(["QA-14|comments"], for: a.id, defaults: defaults)
            Folds.save(["QA-14|links"], for: b.id, defaults: defaults)
            defaults.set(try JSONEncoder().encode(["QA-14": first]), forKey: ChildSorts.key(a.id))
            defaults.set(try JSONEncoder().encode(["QA-14": second]), forKey: ChildSorts.key(b.id))
            let session = Session(accounts: [a, b], defaults: defaults)
            XCTAssertFalse(session.remove(a) { _ in false })
            XCTAssertEqual(Folds.load(a.id, defaults: defaults), ["QA-14|comments"])
            XCTAssertEqual(Folds.load(b.id, defaults: defaults), ["QA-14|links"])
            XCTAssertEqual(order(a), first)
            XCTAssertEqual(order(b), second)

            XCTAssertTrue(session.remove(a) { $0 == [b] })
            let next = Session(accounts: session.accounts, defaults: defaults)
            XCTAssertEqual(next.accounts, [b])
            XCTAssertNil(defaults.object(forKey: Folds.key(a.id)))
            XCTAssertNil(defaults.object(forKey: ChildSorts.key(a.id)))
            XCTAssertEqual(Folds.load(b.id, defaults: defaults), ["QA-14|links"])
            XCTAssertEqual(order(b), second)
        }
    }

    func testLegacyIssueKeysAreNeverAssignedToTheNextAccount() throws {
        let defaults = preferences()
        defaults.set(["QA-14|comments"], forKey: "foldedSections")
        defaults.set(try JSONEncoder().encode(["QA-14": ChildSorts.standard]), forKey: "childSorts")
        defaults.set(["QA-14"], forKey: "unsentWrites")
        let user = account()
        _ = Session(accounts: [user], defaults: defaults)
        for key in ["foldedSections", "childSorts", "unsentWrites"] {
            XCTAssertNil(defaults.object(forKey: key))
        }
        XCTAssertTrue(Folds.load(user.id, defaults: defaults).isEmpty)
        XCTAssertNil(defaults.object(forKey: ChildSorts.key(user.id)))
        XCTAssertNil(OutgoingWrites(defaults: defaults).takeUnsent())
    }

    func testSignOutDuringQuitKeepsOtherAccountsWarningEvenForTheSameKey() async {
        for sameSite in [true, false] {
            let defaults = preferences()
            let a = account()
            let b = account("second", site: sameSite ? a.site : nil)
            let session = Session(accounts: [a, b], defaults: defaults)
            let writes = OutgoingWrites(defaults: defaults)
            let first = writes.begin(["QA-14", "QA-15"], owner: a.writeOwner)
            let second = writes.begin(["QA-14", "QA-16"], owner: b.writeOwner)
            await withCheckedContinuation { done in
                XCTAssertFalse(writes.mayQuit { done.resume() })
                let saved = defaults.data(forKey: "unsentWrites")
                XCTAssertNotNil(saved)
                XCTAssertFalse(session.remove(a) { _ in false })
                XCTAssertEqual(defaults.data(forKey: "unsentWrites"), saved)
                XCTAssertTrue(session.remove(a) { $0 == [b] })
                // The system can terminate the app before the quit callback runs.
                let immediate = OutgoingWrites(defaults: defaults).takeUnsent() ?? ""
                XCTAssertTrue(immediate.contains("QA-14, QA-16"), immediate)
                XCTAssertFalse(immediate.contains("QA-15"))
                writes.refused(["QA-15"], CancellationError(), owner: a.writeOwner)
                writes.refused(["QA-14", "QA-16"], CancellationError(), owner: b.writeOwner)
                writes.end(first)
                writes.end(second)
            }
            _ = Session(accounts: [b], defaults: defaults)
            let next = OutgoingWrites(defaults: defaults)
            let message = next.takeUnsent() ?? ""
            XCTAssertTrue(message.contains("QA-14, QA-16"), message)
            XCTAssertFalse(message.contains("QA-15"))
            XCTAssertNil(next.takeUnsent())
        }
    }

    func testQuitDoesNotRecreateSignedOutIssueNames() async {
        let defaults = preferences()
        let writes = OutgoingWrites(defaults: defaults)
        let user = account()
        let other = account("second", site: user.site)
        let first = writes.begin(["QA-14"], owner: user.writeOwner)
        let second = writes.begin(["QA-15"], owner: other.writeOwner)
        DiskCache.remove(user)
        await withCheckedContinuation { done in
            XCTAssertFalse(writes.mayQuit(within: .zero) { done.resume() })
            let warning = writes.takeUnsent() ?? ""
            XCTAssertTrue(warning.contains("QA-15"))
            XCTAssertFalse(warning.contains("QA-14"))
            writes.refused(["QA-14"], CancellationError(), owner: user.writeOwner)
            writes.refused(["QA-15"], CancellationError(), owner: other.writeOwner)
            writes.end(first)
            writes.end(second)
        }
        let warning = writes.takeUnsent() ?? ""
        XCTAssertTrue(warning.contains("QA-15"))
        XCTAssertFalse(warning.contains("QA-14"))
    }
}
