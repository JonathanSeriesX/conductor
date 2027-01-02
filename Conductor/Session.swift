import Combine
import SwiftUI
import Synchronization

/// An issue plus the account it lives in. Keys alone are ambiguous once several sites are signed in.
struct IssueTarget: Hashable, Codable, Sendable {
    let accountID: UUID
    let key: String
}

extension ListFilters {
    /// Keep a saved list's remaining accounts. An empty subset must never become All Accounts.
    func excluding(_ id: UUID) -> Self? {
        guard account != id else { return nil }
        guard var subset = accounts, subset.remove(id) != nil else { return self }
        guard !subset.isEmpty else { return nil }
        var result = self
        result.accounts = subset.count == 1 ? nil : subset
        if subset.count == 1 { result.account = subset.first }
        return result
    }
}

/// Shared by the preview, issue windows and selection menus of one account. Reserve the place in
/// line in the event handler itself. Only overlapping issues wait, never a refresh or an upload.
@MainActor final class IssueWrites {
    private var tails: [String: (id: Int, task: Task<Void, Never>)] = [:]
    private var sequence = 0
    /// Loads on any page of this account can recognise an answer from before a successful write.
    private(set) var versions: [String: Int] = [:]
    func version(_ key: String) -> Int { versions[key, default: 0] }
    func committed(_ key: String, id: String?) {
        versions[key, default: 0] += 1
        guard let id else { return }
        written.removeAll { $0.id == id }
        written.append((id, .now))
        // ponytail: Jira reconciles 50 issues a search; of a larger bulk write the first ones wait for a later reload.
        if written.count > 50 { written.removeFirst() }
    }
    private var written: [(id: String, at: Date)] = []
    /// Ids of the issues written in the last five minutes, for a list's searches to name (see `JiraClient.search`):
    /// Atlassian puts the lag of Cloud's index at a few seconds to minutes.
    var recent: [String] { written.filter { $0.at.timeIntervalSinceNow > -300 }.map { $0.id } }
    func hasEdits(_ key: String) -> Bool { pending[key] != nil }
    var hasPending: Bool { !pending.isEmpty }

    /// Keep confirmed edits made since a read started. An answer may be older than a
    /// subsequent single-card refresh, even though both still refer to the current board.
    func reconcile(_ downloaded: [Issue], since start: [String: Int], current: [Issue]) -> [Issue] {
        let changed = start != versions
        guard hasPending || changed else { return downloaded }
        let newest = changed ? Dictionary(current.map { ($0.key, $0) }, uniquingKeysWith: { a, _ in a }) : [:]
        return downloaded.map { issue in
            var value = start[issue.key] != versions[issue.key] ? newest[issue.key] ?? issue : issue
            overlay(&value)
            return value
        }
    }

    func enqueue<T: Sendable>(_ keys: [String], _ op: @escaping @MainActor () async -> T) -> Task<T, Never> {
        let before = keys.compactMap { tails[$0]?.task }
        sequence += 1
        let id = sequence
        let task = outgoing.track(keys, owner: owner) { [self] in
            for earlier in before { await earlier.value }
            let result = await op()
            for key in keys where tails[key]?.id == id { tails[key] = nil }
            return result
        }
        let tail = Task { _ = await task.value }
        for key in keys { tails[key] = (id, tail) }
        return task
    }

    /// The last acknowledged value per field, including nil. A → B → A can fail twice, or
    /// the first A can fail while a newer A is still pending. Value equality alone can't tell.
    typealias Patch = (inout Issue) -> Void
    private let settled: (String, Patch) -> Void
    private let outgoing: OutgoingWrites
    private let owner: Account.WriteOwner?
    init(
        outgoing: OutgoingWrites = .shared, owner: Account.WriteOwner? = nil,
        settled: @escaping (String, Patch) -> Void = { _, _ in }
    ) {
        self.owner = owner
        (self.outgoing, self.settled) = (outgoing, settled)
    }

    private struct Edit {
        let baseline: (Issue) -> Patch
        var confirmed: Patch
        var latest: Patch
        var count: Int
        let order: Int
    }
    private var pending: [String: [AnyHashable: Edit]] = [:]

    /// Looked up when the optimistic status reaches a view. Only that issue's views observe the clock.
    private(set) var closing: [String: IssueCompletion] = [:]
    var completionHaptic: () -> Void = { IssueCompletion.tick() }

    /// A board drop may not know the destination status until Jira answers. A later choice always wins.
    func prepareCompletion(_ issue: Issue, to status: Status? = nil, tick: (() -> Void)? = nil) -> (Status?) -> Void {
        let key = issue.key
        closing.removeValue(forKey: key)?.end()
        guard !issue.isDone, status?.isDone != false else { return { _ in } }
        let cue = IssueCompletion(issue.fields.status)
        closing[key] = cue
        return { result in
            guard self.closing[key] === cue, cue.start == nil else { return }
            @MainActor func clear() {
                if self.closing[key] === cue { self.closing[key] = nil }
                cue.end()
            }
            guard result?.isDone == true, cue.inFront else { return clear() }
            (tick ?? self.completionHaptic)()
            guard !Motion.reduced else { return clear() }
            cue.begin()
            Task {
                try? await Task.sleep(for: .seconds(IssueCompletion.duration))
                clear()
            }
        }
    }

    func stage<T>(
        _ issue: Issue, _ field: WritableKeyPath<Issue, T>, _ value: T, tick: (() -> Void)? = nil
    ) -> (Bool) -> Patch? {
        let finish = stage(
            issue, field, { $0[keyPath: field] = value },
            baseline: { source in
                let original = source[keyPath: field]
                return { $0[keyPath: field] = original }
            })
        guard field == \Issue.fields.status, let status = value as? Status else { return finish }
        let complete = prepareCompletion(issue, to: status, tick: tick)
        return { success in
            complete(success ? status : nil)
            return finish(success)
        }
    }

    /// One comment, link, file or work log of `list`, which `change` edits or takes out. Staged by its id, not as the
    /// whole list: of two on their way, the one Jira refuses comes back alone, to its place. A copy without the list
    /// (a row) stays as it is.
    func stage<E: Identifiable>(
        _ issue: Issue, _ list: WritableKeyPath<Issue, [E]?>, _ id: E.ID, _ change: @escaping (inout [E]) -> Void
    ) -> (apply: Patch, finish: (Bool) -> Patch?) {
        func patch(_ change: @escaping (inout [E]) -> Void) -> Patch {
            return {
                guard var all = $0[keyPath: list] else { return }
                change(&all)
                $0[keyPath: list] = all
            }
        }
        let apply = patch(change)
        // A second deletion sees a shorter list. Recover the order before the pending edits, and remember
        // neighbours instead of offsets: any subset may be refused, in any order.
        var original = issue
        if let edits = pending[issue.key] {
            for edit in edits.values { edit.confirmed(&original) }
        }
        let finish = stage(original, [AnyHashable(list), AnyHashable(id)], apply) { source in
            let items = source[keyPath: list] ?? []
            let was = items.first { $0.id == id }
            let before = was == nil ? [] : Set(items.prefix { $0.id != id }.map(\.id))
            return patch { all in
                if let now = all.firstIndex(where: { $0.id == id }) {
                    if let was { all[now] = was } else { all.remove(at: now) }
                } else if let was {
                    let previous = all.lastIndex { before.contains($0.id) }
                    all.insert(was, at: previous.map { $0 + 1 } ?? 0)
                }
            }
        }
        return (apply, finish)
    }

    private func stage(
        _ issue: Issue, _ field: AnyHashable, _ apply: @escaping Patch, baseline: @escaping (Issue) -> Patch
    ) -> (Bool) -> Patch? {
        let key = issue.key
        sequence += 1
        var edit =
            pending[key]?[field]
            ?? Edit(
                baseline: baseline, confirmed: baseline(issue), latest: apply, count: 0, order: sequence)
        edit.latest = apply
        edit.count += 1
        pending[key, default: [:]][field] = edit
        return { success in
            guard var current = self.pending[key]?[field] else { return nil }
            if success { current.confirmed = apply }
            current.count -= 1
            if current.count > 0 {
                self.pending[key]?[field] = current
                return nil
            }
            self.pending[key]?[field] = nil
            if self.pending[key]?.isEmpty == true { self.pending[key] = nil }
            self.settled(key, current.confirmed)
            return success ? nil : current.confirmed
        }
    }

    /// One immediate update for a whole selection. Jira can accept some rows and reject others.
    /// Each answer settles just its own field, in the same queue as keyboard and inspector edits.
    func batch<T: Sendable>(
        _ issues: [Issue], _ field: WritableKeyPath<Issue, T>, to value: (Issue) -> T,
        publish: @escaping @MainActor ([String], @escaping Patch) -> Void,
        send: @escaping @Sendable (String, T) async throws -> Void
    ) -> @Sendable () async throws -> Void {
        var patches: [String: Patch] = [:]
        // A multi-selection is one gesture, even if its requests finish in different orders.
        var ticked = false
        let tick = {
            guard !ticked else { return }
            ticked = true
            self.completionHaptic()
        }
        let jobs: [@Sendable () async throws -> Void] = issues.map { issue in
            let key = issue.key
            let old = issue[keyPath: field]
            let new = value(issue)
            let finish = stage(issue, field, new, tick: tick)
            patches[key] = { $0[keyPath: field] = new }
            let settle: @MainActor @Sendable (Bool) -> Void = { success in
                if let undo = finish(success) { publish([key], undo) }
            }
            return {
                do {
                    try await send(key, old)
                    await settle(true)
                } catch {
                    await settle(false)
                    throw error
                }
            }
        }
        publish(issues.map(\.key)) { [patches] issue in patches[issue.key]?(&issue) }
        return { try await parallel(jobs) }
    }

    /// Only a current network response may replace a rollback value. Cached copies pass
    /// through overlay too and may be older than a successful write.
    func rebase(_ fresh: Issue) {
        guard var edits = pending[fresh.key] else { return }
        for (field, edit) in edits { edits[field]?.confirmed = edit.baseline(fresh) }
        pending[fresh.key] = edits
    }

    func overlay(_ issue: inout Issue) {
        guard let edits = pending[issue.key] else { return }
        for edit in edits.values.sorted(by: { $0.order < $1.order }) { edit.latest(&issue) }
    }
}

/// Everything that belongs to one signed-in account. Every account stays live; there is no "current" one.
@MainActor @Observable
final class AccountState: Identifiable {
    nonisolated let id: UUID
    let writes: IssueWrites
    var client: JiraClient
    /// As its client signs in, so a new token (`Session.add`) reaches every window holding this state at once.
    var account: Account { client.account }
    var me: JiraUser?
    /// Server: the site's configured base URL, for links to it that come from elsewhere (`Session.state(host:)`).
    var baseURL: URL?
    /// A Server's icons and avatars may name its configured base instead of the address signed in through.
    func reachable(_ url: URL) -> URL {
        guard let baseURL else { return url }
        return Session.moved(url, from: baseURL, to: account.site)
    }

    var projects: [Project] = []
    var filters: [Filter] = []
    var starred: Set<String> = []
    private(set) var pendingStars: [String: Bool] = [:]
    @ObservationIgnored private var writtenStars: [String: (at: ContinuousClock.Instant, value: Bool)] = [:]
    var issueTypeNames: [String] = []
    var jqlFields: [JQLAutocomplete.Field] = []
    /// Set when the last network check failed; the cached catalog stays usable. A 401 (`isRejectedSignIn`) asks for
    /// a new token rather than a retry.
    var error: (any Error)? {
        didSet { Connectivity.shared.mark(account, refused: error?.isRejectedSignIn == true) }
    }
    /// What the sidebar's mark shows of `error`: a transport failure only while its site still isn't answering
    /// (`Connectivity`), so the first request that gets through ends the mark as it ends Working Offline. Kept until
    /// the next check passed, it said "disconnected" over lists that loaded fine (CON-287). A used-up quota is the
    /// banner's to say (`QuotaBanners`).
    var mark: (any Error)? {
        error.flatMap { $0.isQuota || $0.isOffline && !Connectivity.shared.offlineHosts.contains(host) ? nil : $0 }
    }
    /// Rows the lists and prefetches have seen, so an issue page can open with what the row already knows. Row-sized:
    /// descriptions, comments and work logs stay on disk, or every warmed issue would sit here whole.
    @ObservationIgnored var peek: [String: Issue] = [:]
    /// Search previews are hints. Keep two prefetched lists' worth in memory per account
    /// without sorting or traversing thousands of entries when another page arrives.
    @ObservationIgnored private var peekKeys: [String] = []
    @ObservationIgnored private var nextPeek = 0
    // Let another account's Comment button notice a newly seen key without observing every change to a row.
    private var keyRevision = 0

    func knowsIssue(_ key: String) -> Bool {
        _ = keyRevision
        return peek[key] != nil || prefetched[key] != nil
    }

    func forgetRow(_ key: String) {
        peek[key] = nil
        prefetched[key] = nil
        keyRevision += 1
    }

    /// What a page not yet fetched opens with: a list's row, else a board's card. Cards are not peeks: a list takes a
    /// peek of the same revision as already in Spotlight.
    func row(_ key: String) -> Issue? {
        peek[key] ?? boardSnapshots.values.lazy.flatMap(\.issues).first { $0.key == key }
    }

    func rememberRow(_ issue: Issue) {
        guard peek.updateValue(issue, forKey: issue.key) == nil else { return }
        keyRevision += 1
        if peekKeys.count < 10_000 {
            peekKeys.append(issue.key)
        } else {
            peek[peekKeys[nextPeek]] = nil
            peekKeys[nextPeek] = issue.key
            nextPeek = (nextPeek + 1) % peekKeys.count
        }
    }
    /// First pages of lists by cache name ("list-<hash of JQL>"): the recent ones from disk at launch, then every
    /// one fetched, so a list opens with rows in its first frame instead of after a disk read.
    @ObservationIgnored var lists: [String: [Issue]] = [:]
    /// How many issues each cached list's query matched when it was last counted, by `IssueListStore.countName`
    /// (the query without its order), so a list opens with its count in its first frame rather than "50+ issues".
    @ObservationIgnored var listCounts: [String: Int] = [:]
    /// Each board as it was last drawn, by project key, so a board window reopens without a disk read and decode.
    @ObservationIgnored var boardSnapshots: [String: BoardStore.Snapshot] = [:]
    @ObservationIgnored private var sprintsByProject: [String: [Sprint]] = [:]
    /// Transitions per "project|type|status", so a row's context menu can offer them without a round trip.
    /// ponytail: a workflow can differ per issue inside one project (conditions, screens); a wrong guess just errors.
    var transitionsByWorkflow: [String: [Transition]] = [:]
    /// Edit screens per workflow key: what an issue of that project, type and status lets you change.
    @ObservationIgnored var editMetaByWorkflow: [String: EditMeta] = [:]
    @ObservationIgnored private var warming: Set<String> = []
    /// Workflows read since the last save, for the warm pass and the lists alike.
    @ObservationIgnored private var unsavedWorkflows = 0

    nonisolated static func workflowKey(_ i: Issue) -> String {
        "\(i.fields.project?.key ?? "")|\(i.fields.issuetype.id)|\(i.fields.status.id)"
    }

    /// Fetches the transitions of one representative issue per workflow not yet known. Sequential: it runs behind a list.
    func warmTransitions(_ issues: [Issue]) {
        var todo: [Issue] = []
        for i in issues {
            let k = Self.workflowKey(i)
            if transitionsByWorkflow[k] == nil, warming.insert(k).inserted { todo.append(i) }
        }
        guard !todo.isEmpty else { return }
        let version = credentialVersion
        Task { @MainActor in
            for i in todo { _ = await warmWorkflow(of: i, version: version) }
            if unsavedWorkflows > 0 { saveWorkflows() }
        }
    }

    /// Transitions and the edit screen of one issue, kept for every issue sharing its workflow. False once the sign-in
    /// it was asked for is over. Saved ten at a time, as the two files run to a megabyte; the caller saves the rest after
    /// its last one.
    private func warmWorkflow(of i: Issue, version: Int) async -> Bool {
        let k = Self.workflowKey(i)
        defer { warming.remove(k) }
        guard isCurrent(version), !Quota.shared.holds(id) else { return false }
        let transitions = try? await client.transitions(i.key)
        guard isCurrent(version) else { return false }
        if let transitions { transitionsByWorkflow[k] = transitions }
        let meta = try? await client.editMeta(i.key)
        guard isCurrent(version) else { return false }
        if let meta { editMetaByWorkflow[k] = meta }
        unsavedWorkflows += 1
        if unsavedWorkflows == 10 { saveWorkflows() }
        return true
    }

    private func saveWorkflows() {
        unsavedWorkflows = 0
        DiskCache.saveAsync(transitionsByWorkflow, account: account, name: "workflows-transitions")
        DiskCache.saveAsync(editMetaByWorkflow, account: account, name: "workflows-editmeta")
    }

    /// What an issue page just fetched, kept for every issue sharing its workflow: a status added to the workflow
    /// today reaches the rows' menus, which the warm pass alone would never re-read.
    func learnTransitions(_ transitions: [Transition], of i: Issue) {
        let k = Self.workflowKey(i)
        guard transitionsByWorkflow[k] != transitions else { return }
        transitionsByWorkflow[k] = transitions
        DiskCache.saveAsync(transitionsByWorkflow, account: account, name: "workflows-transitions")
    }

    /// The edit screen an issue page just fetched, kept for every issue sharing its workflow: the next one opens
    /// with it, and a field added to the screen today reaches them all. Compared off the main thread: an edit screen
    /// runs to hundreds of KB, and the page had just compared it with its own.
    func learnEditMeta(_ meta: EditMeta, of i: Issue) async {
        let k = Self.workflowKey(i)
        let known = editMetaByWorkflow[k]
        guard await Task.detached(priority: .userInitiated, operation: { known != meta }).value else { return }
        editMetaByWorkflow[k] = meta
        DiskCache.saveAsync(editMetaByWorkflow, account: account, name: "workflows-editmeta")
    }

    // MARK: Warm pass

    /// Everything an issue page needs for what you are likely to open, fetched once and kept up to date:
    /// open issues assigned to or reported by you and every open issue of a starred project, with full
    /// details, their workflows, sprints, link types, children of epics, and every icon and avatar they use.
    /// Only issues updated since the last pass are downloaded again.
    ///
    /// Newest first, a pass ends at the rows the last one took in: those older than the newest issue it saw. Paged to
    /// its end every launch, a scope of six thousand issues was 226 requests, and as many issues decoded, to find the
    /// few that changed. The whole scope still when it changes and once a week: for an issue a failed pass left
    /// behind, for Spotlight's index rebuilt since, and for the children and sprints of what did not change.
    func warm() async {
        let version = credentialVersion
        guard isCurrent(version), warmProgress == nil, !Quota.shared.holds(id) else { return }
        warmProgress = 0
        defer {
            warmProgress = nil
            warmLabel = ""
        }
        var scopes = ["(assignee = currentUser() OR reporter = currentUser()) AND statusCategory != Done"]
        if !starred.isEmpty {
            scopes.append(
                // Sorted: a set's order changes with every launch, and the pass knows its scope by this text.
                "project in (\(starred.sorted().map { "\"\($0)\"" }.joined(separator: ", "))) AND statusCategory != Done"
            )
        }
        let jql = "(" + scopes.joined(separator: ") OR (") + ") ORDER BY updated DESC"
        // ponytail: a count request for the bar, which only the first pass shows; the page loop below does the work and
        // tolerates the count being off.
        let total = warmIsFirst ? max(1, (try? await client.approximateCount(jql: jql)) ?? 100) : 100
        let warmedFile = "warmed-" + Self.prefetchedFile
        let last: Warmed? = await DiskCache.loadAsync(account: account, name: warmedFile)
        guard isCurrent(version) else { return }
        // The week counts from when the whole scope last went to Spotlight, a date the index's removal takes along.
        let stamp = Spotlight.wholeKey(id.uuidString)
        let recent = Date().timeIntervalSinceReferenceDate - defaults.double(forKey: stamp) < 7 * 86400
        let until = last.flatMap { $0.jql == jql && recent ? $0.newest : nil }
        var seen = 0
        var token: String?
        var issues: [Issue] = []
        var complete = true
        repeat {
            guard let page = try? await client.search(jql: jql, nextPageToken: token) else {
                complete = false
                break
            }
            guard isCurrent(version) else { return }
            // Rows unchanged since the last pass already have their details on disk.
            let stale = page.issues.filter { prefetched[$0.key] != $0.fields.updated }
            // Spotlight has the unchanged ones from the pass that fetched them: all of them sent again every launch,
            // thousands of items, were a seventh of the processor time of the app's first minute.
            let fresh = await fetchDetails(stale.map(\.key))
            guard isCurrent(version) else { return }
            // One not fetched, or its thread not whole, is still to fetch: the next pass must reach it again.
            if stale.contains(where: { prefetched[$0.key] != $0.fields.updated }) { complete = false }
            Spotlight.index(fresh, account: account)
            issues += fresh
            for i in page.issues where !stale.contains(where: { $0.key == i.key }) { issues.append(i) }
            seen += page.issues.count
            warmLabel = String(localized: "Downloading issues… \(min(seen, total)) of \(total)")
            warmProgress = min(0.7, 0.7 * Double(seen) / Double(total))
            token = page.isLast == true ? nil : page.nextPageToken
            if let until, let oldest = page.issues.last?.fields.updated, oldest < until { break }
        } while token != nil
        guard isCurrent(version) else { return }
        // Clear Cache during the pass took the files of the pages before it: the next pass reads them all again.
        if complete, issues.allSatisfy({ prefetched[$0.key] != nil }) {
            if until == nil {
                Spotlight.index(issues, account: account)
                // Retire the shared index after the first complete pass in the account's own domain.
                if defaults.object(forKey: Spotlight.wholeKey(host)) != nil {
                    Spotlight.forget(host: host, defaults: defaults)
                }
                defaults.set(Date().timeIntervalSinceReferenceDate, forKey: stamp)
            }
            let newest = issues.compactMap(\.fields.updated).max() ?? .distantPast
            DiskCache.saveAsync(
                Warmed(jql: jql, newest: max(newest, until ?? newest)), account: account, name: warmedFile)
        }

        // Workflows: one representative issue per project, type and status.
        var byWorkflow: [String: Issue] = [:]
        for i in issues
        where transitionsByWorkflow[Self.workflowKey(i)] == nil || editMetaByWorkflow[Self.workflowKey(i)] == nil {
            byWorkflow[Self.workflowKey(i)] = i
        }
        warmLabel = String(localized: "Reading workflows…")
        for (n, i) in byWorkflow.values.enumerated() {
            guard await warmWorkflow(of: i, version: version) else { break }
            warmProgress = 0.7 + 0.15 * Double(n + 1) / Double(byWorkflow.count)
        }
        if unsavedWorkflows > 0 { saveWorkflows() }
        guard isCurrent(version), !Quota.shared.holds(id) else { return }

        // Children of epics, one page for them all rather than one query per epic. Saved only when that page is the whole
        // answer: with more to come, any epic may lack some or all of its children, and what the disk has stays.
        let epics = issues.filter { ($0.fields.issuetype.hierarchyLevel ?? 0) >= 1 }.map(\.key)
        if !epics.isEmpty,
            let kids = try? await client.search(
                jql: client.childrenJQL(epics) + " ORDER BY created ASC", written: writes.recent),
            kids.isLast == true || kids.nextPageToken == nil
        {
            guard isCurrent(version) else { return }
            let grouped = Dictionary(
                grouping: kids.issues.filter { !$0.fields.issuetype.isSubtask }, by: { $0.fields.parent?.key ?? "" })
            for key in epics { DiskCache.saveAsync(grouped[key] ?? [], account: account, name: "children-\(key)") }
        }
        guard isCurrent(version) else { return }
        _ = await linkTypes()
        guard isCurrent(version) else { return }
        for project in Set(issues.compactMap { $0.fields.project?.key }).union(starred) where client.sprintField != nil
        {
            _ = await sprints(project: project)
            guard isCurrent(version), !Quota.shared.holds(id) else { return }
        }
        warmProgress = 0.9

        // Icons and avatars, into the disk and memory caches, so no row or page ever draws a placeholder first.
        warmLabel = String(localized: "Fetching icons…")
        for url in Self.imageURLs(issues, projects: projects, me: me)
        where !DiskCache.hasImage(for: url, account: account) {
            guard isCurrent(version) else { return }
            _ = await downloadImage(url, icon: true)
        }
        warmProgress = 1
    }

    /// Every icon and avatar these issues, projects and the user draw.
    nonisolated static func imageURLs(_ issues: [Issue], projects: [Project], me: JiraUser?) -> Set<URL> {
        var urls = Set<URL>()
        for i in issues {
            urls.formUnion(
                [
                    i.fields.issuetype.iconUrl, i.fields.priority?.iconUrl, i.fields.assignee?.avatar,
                    i.fields.reporter?.avatar,
                    i.fields.parent?.fields.issuetype?.iconUrl, i.fields.project?.avatar,
                ].compactMap { $0 })
            for s in i.fields.subtasks ?? [] { if let u = s.fields.issuetype?.iconUrl { urls.insert(u) } }
        }
        for p in projects { if let u = p.avatar { urls.insert(u) } }
        if let u = me?.avatar { urls.insert(u) }
        return urls
    }

    /// Full records of `keys` in one request, each saved as `issue-KEY` for the issue page and kept row-sized as a
    /// peek; `prefetched` remembers the revision so the next pass skips it. Empty when the request fails.
    /// A search carries only an issue's first 20 comments and work logs: the rest are fetched too, so a page opens
    /// whole.
    @discardableResult
    func fetchDetails(_ keys: [String]) async -> [Issue] {
        let version = credentialVersion
        guard !keys.isEmpty, isCurrent(version), !Quota.shared.holds(id) else { return [] }
        let jql = "issuekey in (" + keys.map { "\"\($0)\"" }.joined(separator: ",") + ")"
        let client = client
        guard
            let page = try? await client.search(jql: jql, fields: client.detailFields, written: writes.recent),
            isCurrent(version)
        else { return [] }
        let issues = await withTaskGroup(of: Issue.self) { group in
            var done: [String: Issue] = [:]
            // Eight at a time: a page holds up to 50 issues, and each may fetch every page of its comments at once.
            for (n, i) in page.issues.enumerated() {
                if n >= 8, let d = await group.next() { done[d.key] = d }
                group.addTask { (try? await client.completing(i)) ?? i }
            }
            for await i in group { done[i.key] = i }
            return page.issues.map { done[$0.key] ?? $0 }
        }
        guard isCurrent(version) else { return [] }
        for i in issues {
            DiskCache.saveAsync(i, account: account, name: "issue-\(i.key)")
            rememberRow(i.rowSized)
            // A thread that could not be completed is fetched again on the next pass.
            if i.isComplete || i.fields.comment == nil { prefetched[i.key] = i.fields.updated }
        }
        DiskCache.saveAsync(prefetched, account: account, name: Self.prefetchedFile)
        return issues
    }

    /// v3: copies saved before comments and work logs were completed carry 20 of each; v4: before replies named
    /// their parent and files their name. A new name fetches them again.
    nonisolated static let prefetchedFile = "prefetched-v4"

    private var customTitle: String
    /// Name of a `Palette` colour; chosen by the user or dealt from the palette by sidebar position.
    var colorName: String

    var color: Color { Palette.color(named: colorName) }

    var host: String { account.site.host() ?? "" }
    /// The user's own name for the account, else the company from the email domain ("acme.com" → "Acme"),
    /// else the site's first label. Jira's own site title is just "Jira" on most sites.
    var title: String { customTitle.isEmpty ? defaultTitle : customTitle }

    fileprivate var defaultTitle: String {
        let publicMail: Set<String> = [
            "gmail", "icloud", "me", "outlook", "hotmail", "live", "yahoo", "proton", "protonmail", "fastmail", "hey",
        ]
        // A Server account is named by username; its email comes with the user.
        let email = account.isServer ? me?.emailAddress ?? "" : account.email
        let domain = email.split(separator: "@").last.map(String.init) ?? ""
        var label = domain.split(separator: ".").dropLast().last.map(String.init) ?? ""
        if label.isEmpty || publicMail.contains(label.lowercased()) {
            label = host.split(separator: ".").first.map(String.init) ?? host
        }
        return label.prefix(1).uppercased() + label.dropFirst()
    }
    var starredProjects: [Project] { projects.filter { starred.contains($0.key) } }
    /// `updated` of each issue whose full details were prefetched to disk, so unchanged ones are skipped.
    /// Persisted, so the next launch downloads only what changed.
    var prefetched: [String: Date] = [:]
    /// 0…1 while the warm pass runs, nil when idle. The sidebar draws it.
    var warmProgress: Double?
    var warmLabel = ""
    /// The sidebar shows the bar only for an account's first download. The catch-up on later launches takes a
    /// few seconds and changes nothing on screen, so it must not grow and shrink the sidebar under every launch.
    private(set) var warmIsFirst = false

    private let defaults: UserDefaults

    init(account: Account, defaults: UserDefaults = .conductor) {
        self.defaults = defaults
        id = account.id
        writes = IssueWrites(owner: account.writeOwner) {
            [id = account.id, access = account.cacheAccess] key, confirmed in
            guard !access.isRemoved else { return }
            IssueDetailStore.patchRecent(IssueTarget(accountID: id, key: key), confirmed)
        }
        client = JiraClient(account: account)
        customTitle = defaults.string(forKey: "accountTitle.\(account.id)") ?? ""
        colorName = defaults.string(forKey: "accountColor.\(account.id)") ?? ""
    }

    func setColor(_ name: String) {
        guard !signedOut else { return }
        colorName = name
        defaults.set(name, forKey: "accountColor.\(id)")
    }

    /// Puts what the last session knew in place. True when enough is there to show the account at once.
    func apply(_ c: CachedAccount) -> Bool {
        me = c.me
        baseURL = c.baseURL
        client.sprintField = c.sprintField
        client.pointsFields = c.pointsFields
        client.epics = c.epics
        projects = c.projects
        filters = c.filters
        issueTypeNames = c.issueTypeNames
        jqlFields = c.jqlFields
        prefetched = c.prefetched
        transitionsByWorkflow = c.transitions
        lists = c.lists
        listCounts = c.listCounts
        // The rows of the cached lists are what an issue page knows about its subtasks and links before the network.
        for issues in lists.values { for i in issues where peek[i.key] == nil { rememberRow(i) } }
        updateStars()
        // Edit screens are the biggest file by far (a megabyte on a busy site) and only an issue page reads them.
        let account = account
        Task { @MainActor in
            let disk: [String: EditMeta] =
                await DiskCache.loadAsync(account: account, name: "workflows-editmeta") ?? [:]
            editMetaByWorkflow = disk.merging(editMetaByWorkflow) { _, fresh in fresh }
        }
        // Off the first frame too: a big site's people run to megabytes, and only the Assignee chip reads them.
        peopleRead = Task { @MainActor in
            let disk: People? = await DiskCache.loadAsync(account: account, name: "people")
            if people == nil { people = disk }
        }
        return me != nil
    }

    /// The sidebar moves immediately. Only confirmed stars belong in the cached projects.
    private func updateStars() {
        starred = Set(
            projects.compactMap { p in
                (pendingStars[p.id] ?? p.favourite ?? false) ? p.key : nil
            })
    }

    func setStarred(_ value: Bool, project: Project) async throws {
        guard !signedOut, !account.isServer, pendingStars[project.id] == nil,
            projects.contains(where: { $0.id == project.id }), starred.contains(project.key) != value
        else { return }
        let version = credentialVersion
        pendingStars[project.id] = value
        updateStars()
        defer {
            pendingStars[project.id] = nil
            updateStars()
        }
        try await client.setStarred(value, projectID: project.id)
        guard isCurrent(version), let index = projects.firstIndex(where: { $0.id == project.id }) else { return }
        writtenStars[project.id] = (.now, value)
        projects[index].favourite = value
        DiskCache.saveAsync(projects, account: account, name: "projects")
    }

    fileprivate struct Catalog {
        let started = ContinuousClock.now
        let projects: [Project]?
        let filters: [Filter]?
        let issueTypes: [IssueType]?
        let autocomplete: JQLAutocomplete?

        init(_ client: JiraClient) async {
            async let p = client.projects()
            async let f = client.favouriteFilters()
            async let t = client.issueTypes()
            async let a = client.jqlAutocomplete()
            (projects, filters, issueTypes, autocomplete) = await (try? p, try? f, try? t, try? a)
        }
    }

    /// Gather a sign-in's data without changing the open windows or writing a cache before the token is validated.
    fileprivate struct Check {
        let me: JiraUser
        let baseURL: URL?
        let fields: (sprint: String?, points: [String], epics: EpicFields?)?
        let catalog: Catalog

        @MainActor
        init(_ client: JiraClient, verified: (JiraUser) -> Void = { _ in }) async throws {
            async let user = client.myself()
            async let custom = client.customFieldIds()
            async let base = client.account.isServer ? client.baseURL() : nil
            async let catalog = Catalog(client)
            me = try await user
            verified(me)
            (baseURL, fields, self.catalog) = await (try? base, try? custom, catalog)
        }
    }

    @ObservationIgnored private var credentialVersion = 0
    @ObservationIgnored private var signedOut = false

    fileprivate func signOut() { signedOut = true }

    /// Lists and boards keep a copy of the client across requests. Only that sign-in can accept their replies.
    func accepts(_ client: JiraClient) -> Bool {
        !signedOut && account == client.account && !Task.isCancelled
    }

    // The preview and an issue window can ask about the same issue on the same return to the app.
    // Only join while the stamp is in flight. Its readers share any further requests they need,
    // but each compares the stamp and updates its own page.
    @ObservationIgnored private var checks: [String: IssueCheck] = [:]

    func issueCheck(_ key: String) -> IssueCheck {
        if let check = checks[key], check.current { return check }
        let check = IssueCheck(self, key: key)
        checks[key] = check
        return check
    }

    @MainActor final class IssueCheck {
        private let state: AccountState
        private let client: JiraClient
        private let key: String
        private let version: Int

        fileprivate init(_ state: AccountState, key: String) {
            self.state = state
            client = state.client
            self.key = key
            version = state.writes.version(key)
        }

        var current: Bool {
            state.accepts(client) && state.writes.version(key) == version
        }

        lazy var stamp = Task { @MainActor in
            defer { if state.checks[key] === self { state.checks[key] = nil } }
            return try await client.stamp(key)
        }
        lazy var issue = Task { try await client.issue(key) }
        lazy var transitions = Task { try await client.transitions(key) }
        lazy var editMeta = Task { try await client.editMeta(key) }
        lazy var children = Task { try await client.children([key], written: state.writes.recent) }
        lazy var linkTypes = Task { await state.linkTypes() }
        lazy var moreFields = Task { try await client.moreFields(key) }

        private var related: [Set<String>: Task<[Issue], Never>] = [:]
        func details(_ keys: Set<String>) async -> [Issue] {
            if let fetch = related[keys] { return await fetch.value }
            let fetch = Task { await state.fetchDetails(Array(keys)) }
            related[keys] = fetch
            return await fetch.value
        }
    }

    private func isCurrent(_ version: Int) -> Bool {
        !signedOut && credentialVersion == version && !Task.isCancelled
    }

    /// Validates the established token and refreshes the catalog, all requests in flight together.
    func load(while isCurrent: @MainActor () -> Bool = { true }) async throws {
        let version = credentialVersion
        func current() -> Bool { self.isCurrent(version) && isCurrent() }
        guard current() else { return }
        do {
            let checked = try await Check(client) { user in
                // Clear the check's mark as soon as the token passes; the catalog can take much longer.
                if current() {
                    me = user
                    error = nil
                }
            }
            guard current() else { return }
            accept(checked, account: account)
        } catch {
            if current() { throw error }
        }
    }

    fileprivate func accept(_ checked: Check, account: Account) {
        if self.account != account {
            credentialVersion += 1
            peopleDue = .distantPast
            if self.account.site != account.site {
                baseURL = nil
                writtenStars.removeAll()
            }
            client.account = account
        }
        me = checked.me
        error = nil
        DiskCache.saveAsync(me, account: account, name: "me")
        if let url = checked.baseURL {
            baseURL = url
            DiskCache.saveAsync(url, account: account, name: "baseURL")
        }
        if let ids = checked.fields {
            client.sprintField = ids.sprint
            client.pointsFields = ids.points
            client.epics = ids.epics
            DiskCache.saveAsync(ids.sprint, account: account, name: "sprintField")
            DiskCache.saveAsync(ids.points, account: account, name: "pointsFields")
            DiskCache.saveAsync(ids.epics, account: account, name: "epicFields")
        }
        apply(checked.catalog)
        LaunchProbe.once("account.loaded")
        // The account is usable now; the lists, boards and the warm pass fill the cache behind it. Judged before the
        // lists start, since they prefetch details of their own.
        warmIsFirst = prefetched.isEmpty && lists.isEmpty
        refreshPeople()
        let version = credentialVersion
        Task { @MainActor in
            guard isCurrent(version) else { return }
            await prefetchLists()
            guard isCurrent(version) else { return }
            await warm()
        }
    }

    func refreshCatalog() async {
        let version = credentialVersion
        guard isCurrent(version) else { return }
        let catalog = await Catalog(client)
        guard isCurrent(version) else { return }
        apply(catalog)
    }

    private(set) var refreshingProjects = false
    @ObservationIgnored private var lastProjectRead: ContinuousClock.Instant?

    func refreshProjects() async throws {
        let version = credentialVersion
        guard isCurrent(version), !refreshingProjects else { return }
        refreshingProjects = true
        defer { refreshingProjects = false }
        let started = ContinuousClock.now
        let fresh = try await client.projects()
        guard isCurrent(version) else { return }
        applyProjects(fresh, started: started)
    }

    private func applyProjects(_ fresh: [Project], started: ContinuousClock.Instant) {
        if let lastProjectRead, started < lastProjectRead { return }
        lastProjectRead = started
        var fresh = fresh
        // A refresh begun before a write can arrive after it, especially on a site with many pages.
        if !writtenStars.isEmpty {
            for i in fresh.indices {
                if let star = writtenStars[fresh[i].id], star.at > started {
                    fresh[i].favourite = star.value
                }
            }
        }
        projects = fresh
        updateStars()
        DiskCache.saveAsync(fresh, account: account, name: "projects")
    }

    private func apply(_ catalog: Catalog) {
        if let fresh = catalog.projects { applyProjects(fresh, started: catalog.started) }
        if let fresh = catalog.filters {
            filters = fresh
            DiskCache.saveAsync(fresh, account: account, name: "filters")
        }
        if let fresh = catalog.issueTypes {
            issueTypeNames = Array(Set(fresh.map(\.name))).sorted()
            DiskCache.saveAsync(issueTypeNames, account: account, name: "issueTypes")
        }
        if let fresh = catalog.autocomplete {
            jqlFields = fresh.visibleFieldNames
            DiskCache.saveAsync(jqlFields, account: account, name: "jqlFields")
        }
    }

    /// Warms every smart list so each sidebar shortcut opens from disk, and the unified lists with it.
    func prefetchLists() async {
        let version = credentialVersion
        guard isCurrent(version), !Quota.shared.holds(id) else { return }
        let tasks = Smart.allCases.map { smart in
            let jql = smart.filters(account: id).jql
            return Task { @MainActor in
                guard isCurrent(version),
                    let page = try? await IssueListStore.fetch(jql: jql, state: self, cache: true),
                    isCurrent(version)
                else { return }
                if smart == .assigned {
                    IssueListStore.prefetchDetails(page.issues.map { ListRow(issue: $0, state: self) })
                }
            }
        }
        for t in tasks { await t.value }
        // Starred projects' boards next, one at a time: a board is three or four requests and they should
        // not compete with the lists that are on screen.
        for p in starredProjects {
            guard isCurrent(version), !Quota.shared.holds(id) else { return }
            await BoardStore.prefetch(p.key, state: self)
        }
    }

    // MARK: People

    /// Every person on the site, for the Assignee chip, and when Jira last listed them. Jira has no "changed since"
    /// for users, so a refresh lists them all again and replaces the copy: who joined and who left both land.
    struct People: Codable, Sendable {
        let fetched: Date
        let users: [JiraUser]
    }
    /// nil until the disk copy is read or the site first answers.
    var people: People? {
        didSet { if let people { client.knowing(people.users) } }
    }
    @ObservationIgnored private var peopleRead: Task<Void, Never>?
    /// A day after the copy was fetched, or after the last try Jira refused; past, to try at the next call.
    @ObservationIgnored private var peopleDue = Date.distantPast

    /// Lists the site's people again once the copy is a day old, page after page in the background. Cheap to call
    /// often: the account check at launch and Session's 20-second tick both do.
    func refreshPeople() {
        let version = credentialVersion
        guard isCurrent(version), peopleDue <= .now else { return }
        peopleDue = .now + 86_400
        Task { @MainActor in
            await peopleRead?.value
            guard isCurrent(version) else { return }
            if let people, people.fetched + 86_400 > .now {
                peopleDue = people.fetched + 86_400
                return
            }
            do {
                let fresh = People(fetched: .now, users: try await client.everyone())
                guard isCurrent(version) else { return }
                people = fresh
                DiskCache.saveAsync(fresh, account: account, name: "people")
            } catch {
                // A site that forbids browsing people (403) is asked again tomorrow; offline or out of quota, at the
                // next call.
                if isCurrent(version), error.isOffline || error.isQuota { peopleDue = .distantPast }
            }
        }
    }

    /// A value kept in memory and on disk under `name`: what is known already comes back at once (nil the first
    /// time) and `fresh` resolves when the network answers (nil when it fails), so a picker or window opens full
    /// and corrects itself behind. `once`: one fetch a session that every later call shares, for what every page
    /// wants and that barely changes (the site's labels); a failed one is asked again by the next call.
    func memo<T: Codable & Sendable>(
        _ name: String, once: Bool = false, fetch: @escaping @Sendable () async throws -> T
    ) -> (now: T?, fresh: Task<T?, Never>) {
        let now = memos[name] as? T ?? DiskCache.load(T.self, account: account, name: name)
        if let now { memos[name] = now }
        if once, let shared = fetches[name] as? Task<T?, Never> { return (now, shared) }
        let fresh = Task<T?, Never> { @MainActor in
            guard let value = try? await fetch() else {
                fetches[name] = nil
                return nil
            }
            memos[name] = value
            DiskCache.saveAsync(value, account: account, name: name)
            return value
        }
        if once { fetches[name] = fresh }
        return (now, fresh)
    }
    @ObservationIgnored private var memos: [String: Any] = [:]
    /// `memo(once:)`'s fetch by name, for the session.
    @ObservationIgnored private var fetches: [String: Any] = [:]

    /// `memo` once a session, in the background, for a picker that should open full the first time.
    /// The disk's copy is read off the main thread: the first issue page of a project decoded its people (up to
    /// 1,000) on it.
    func warm<T: Codable & Sendable>(_ name: String, fetch: @escaping @Sendable () async throws -> T) {
        guard memos[name] == nil, warmingMemos.insert(name).inserted else { return }
        Task {
            if let disk = await DiskCache.loadAsync(T.self, account: account, name: name), memos[name] == nil {
                memos[name] = disk
            }
            // Held until Jira answers, so pages opened meanwhile do not ask again.
            _ = await memo(name, fetch: fetch).fresh.value
            warmingMemos.remove(name)
        }
    }
    @ObservationIgnored private var warmingMemos: Set<String> = []

    /// `memo(once:)` for a window that must show before anything is decoded: a value not in memory yet is read from
    /// disk off the main thread first, rather than inside `memo`. A busy site's create screens and labels run to
    /// hundreds of kilobytes, and each New Issue window asked Jira again for all of them (CON-244).
    func memoOnce<T: Codable & Sendable>(
        _ name: String, fetch: @escaping @Sendable () async throws -> T
    ) async -> (now: T?, fresh: Task<T?, Never>) {
        if memos[name] == nil, let disk = await DiskCache.loadAsync(T.self, account: account, name: name),
            memos[name] == nil
        {
            memos[name] = disk
        }
        return memo(name, once: true, fetch: fetch)
    }

    /// Last run's list at once; the fresh one lands behind it for the next open, as with `sprints`.
    func linkTypes() async -> [LinkType] {
        let (now, fresh) = await memoOnce("linkTypes") { [client] in try await client.linkTypes() }
        if let now { return now }
        return await fresh.value ?? []
    }

    /// Active and future sprints of a project's scrum boards, fetched once per session, also when Jira refuses.
    /// What this Mac already knows, memory then disk, without asking Jira: for a page that must not wait.
    func cachedSprints(project: String) async -> [Sprint] {
        if let cached = sprintsByProject[project] { return cached }
        return await DiskCache.loadAsync(account: account, name: "sprints-\(project)") ?? []
    }

    func sprints(project: String) async -> [Sprint] {
        if let cached = sprintsByProject[project] { return cached }
        // Last run's list at once; the fresh one lands behind it for the next open.
        if let disk: [Sprint] = await DiskCache.loadAsync(account: account, name: "sprints-\(project)") {
            sprintsByProject[project] = disk
            Task { @MainActor in await self.fetchSprints(project: project) }
            return disk
        }
        return await fetchSprints(project: project)
    }

    @discardableResult
    private func fetchSprints(project: String) async -> [Sprint] {
        let boards: [Board]
        do { boards = try await client.boards(project: project) } catch {
            // Jira's no stands for the session (a Data Center project without a board answers one), so a page
            // does not ask again on every open; after any other failure, the next page does.
            if [400, 403, 404].contains((error as? JiraError)?.status) {
                sprintsByProject[project] = sprintsByProject[project] ?? []
            }
            return sprintsByProject[project] ?? []
        }
        let tasks = boards.filter { $0.type == "scrum" }.map { b in
            Task { @MainActor in try await self.client.sprints(board: b.id) }
        }
        var all: [Sprint] = []
        var unanswered = false
        for t in tasks {
            // Only Jira's no is a board without sprints, as in `BoardStore.loadBoard`.
            do { all += try await t.value } catch let error as JiraError where [400, 403, 404].contains(error.status) {
            } catch { unanswered = true }
        }
        var seen = Set<Int>()
        let unique = all.filter { seen.insert($0.id).inserted }
        // A list short of a board that did not answer replaces neither the known one nor the copy on disk.
        if unanswered { return sprintsByProject[project] ?? unique }
        sprintsByProject[project] = unique
        DiskCache.saveAsync(unique, account: account, name: "sprints-\(project)")
        return unique
    }

    func rename(_ title: String) {
        guard !signedOut else { return }
        customTitle = title.trimmingCharacters(in: .whitespaces)
        defaults.set(customTitle, forKey: "accountTitle.\(id)")
    }
}

@MainActor @Observable
final class Session {
    let defaults: UserDefaults
    /// Accounts that signed in. `stored` is the Keychain truth; an account that is offline stays stored but has no state.
    private(set) var states: [AccountState] = []
    private(set) var stored: [Account] = []
    private(set) var unreachable: [UUID: any Error] = [:]
    private(set) var isRestoring = true

    /// One-shot requests from menu commands, URLs and other windows; the root view consumes them.
    var createIssueRequested = false
    var navigationRequest: ListFilters?
    /// Issues asked for by a link before AppKit has put back the last session's windows, oldest first; nil once it
    /// has. Opened before, a link that launched the app found no restored window of its issue to raise and made a
    /// second (CON-249).
    @ObservationIgnored private var pendingOpens: [IssueTarget]? = []
    /// An account with no cache becomes available after its startup check. Keep its links until it does.
    @ObservationIgnored private var unresolvedLinks: [(key: String, host: String?)] = []
    /// Requests from Spotlight, notifications and links land in an issue window, each of them (CON-317).
    func open(_ target: IssueTarget) {
        if pendingOpens != nil { pendingOpens?.append(target) } else { IssueWindows.open(target, activate: true) }
    }
    /// The issue a window of its own just opened or came back with, and a count so the same one twice still
    /// counts: a main window previewing it lets it go, as a double-click does.
    private(set) var windowOpened: (target: IssueTarget, count: Int)?
    func announceWindow(_ target: IssueTarget) { windowOpened = (target, (windowOpened?.count ?? 0) + 1) }
    /// The page of the issue window that is key. The menu bar takes its actions from here: SwiftUI's commands read the
    /// focused values of a window of AppKit's own only as it becomes key, and a page that loaded after that, or changed,
    /// never reached them (CON-355).
    var keyIssue: IssueWindowController.Page?
    /// Deliver every edit in the event handler. Watching a single last change through SwiftUI
    /// dropped all but the last patch when two fields changed before the next frame.
    struct IssueChange {
        let targets: Set<IssueTarget>
        var change: ((inout Issue) -> Void)?
    }
    let issueChanges = PassthroughSubject<IssueChange, Never>()
    func announce(_ targets: Set<IssueTarget>, change: ((inout Issue) -> Void)? = nil) {
        issueChanges.send(IssueChange(targets: targets, change: change))
    }
    /// An issue made here, for the boards: a list loads again, a board asks for its card.
    let created = PassthroughSubject<IssueTarget, Never>()
    var draftsRequested = false
    var outboxRequested: UUID?
    var focusSearchRequested = false
    var reloadTick = 0
    let recoveredInBackground = PassthroughSubject<Void, Never>()

    private func recovered(automatic: Bool) {
        Outbox.shared.resume(in: self)
        // A token site's automatic recovery must not wake OAuth pages on a different site.
        if automatic, !NSApp.isActive, states.contains(where: { $0.account.oauth != nil }) {
            recoveredInBackground.send()
        } else {
            reloadTick += 1
        }
    }

    /// Bumped after any write to an issue, so every list redraws with the change, and as another account signs in;
    /// issue pages reload themselves.
    var listTick = 0
    /// Per issue key, so a page of the same issue in another window follows a write made here.
    var writeTicks: [String: Int] = [:]
    /// Pages and list rows showing `key` follow a write made to it.
    func touched(_ key: String) {
        writeTicks[key, default: 0] += 1
        listTick += 1
    }
    /// What the list window showed last, so one opened afresh (⇧⌘0) continues there. A launch starts from the window's
    /// at quit, if one was open; with none the "Open at launch" setting decides.
    @ObservationIgnored var lastFilters: ListFilters?
    /// The list of the main window while it is open, known before the system hands the window's own state back.
    static var storedList: Data? {
        get { UserDefaults.conductor.data(forKey: "lastList") }
        set { UserDefaults.conductor.set(newValue, forKey: "lastList") }
    }
    /// The issue the main window had in its preview at quit, until the window has taken it.
    @ObservationIgnored var launchPreview = storedList == nil ? nil : IssueDetailStore.lastPreviewed

    var isSignedIn: Bool { !states.isEmpty }
    var accounts: [Account] { stored }
    /// A locked Keychain hasn't answered yet. An offline account still belongs in the sidebar.
    var needsSignIn: Bool { !isRestoring && stored.isEmpty }

    /// A successful first sign-in opens the main window. Only one window or tab gets the welcome.
    @ObservationIgnored private var welcomePending = false
    func takeWelcome() -> Bool {
        defer { welcomePending = false }
        return welcomePending
    }

    /// Forgets whose details are on disk in the same step as their deletion is queued: a download that lands before it
    /// loses its files and its mark, one that lands after keeps both.
    func clearCache(_ folders: [URL] = DiskCache.folders, for id: UUID? = nil) async {
        for state in states where id == nil || id == state.id {
            // A Server's default name comes from the profile we are about to discard.
            defaults.set(state.defaultTitle, forKey: "lastAccountTitle.\(state.id)")
            state.prefetched = [:]
        }
        await DiskCache.clear(folders, for: id, defaults: defaults)
    }

    /// A saved login can be waiting for its first response, with no disk copy to attach yet.
    func keepsAccount(_ id: UUID) -> Bool { state(id) != nil || stored.contains { $0.id == id } }

    func accountName(_ account: Account) -> String {
        if let st = state(account.id) { return st.title }
        if let name = defaults.string(forKey: "accountTitle.\(account.id)"), !name.isEmpty { return name }
        if let name = defaults.string(forKey: "lastAccountTitle.\(account.id)") { return name }
        return account.site.host() ?? account.label
    }

    /// The account's name, or its site and email where another account goes by the same one.
    func distinctName(_ account: Account) -> String {
        let name = accountName(account)
        return accounts.contains { $0.id != account.id && accountName($0) == name } ? account.label : name
    }

    /// Only a key seen on another account counts. A project with the same prefix is not enough.
    func postingAccount(for target: IssueTarget) -> String? {
        guard states.contains(where: { $0.id != target.accountID && $0.knowsIssue(target.key) }),
            let current = state(target.accountID)
        else { return nil }
        return states.contains { $0 !== current && $0.title == current.title } ? current.account.label : current.title
    }

    func state(_ id: UUID) -> AccountState? { states.first { $0.id == id } }
    func state(host: String) -> AccountState? { Self.state(host: host, in: states) }
    /// The account signed in through `host`, else the Server account whose base URL is on it (CON-295).
    static func state(host: String, in states: [AccountState]) -> AccountState? {
        func on(_ h: String?) -> Bool { h?.caseInsensitiveCompare(host) == .orderedSame }
        return states.first { on($0.host) } ?? states.first { on($0.baseURL?.host()) }
    }
    /// `url` under `base`, as the same path under `site`.
    nonisolated static func moved(_ url: URL, from base: URL, to site: URL) -> URL {
        guard url.host() == base.host(), (base.scheme, base.host(), base.port) != (site.scheme, site.host(), site.port),
            var c = URLComponents(url: site, resolvingAgainstBaseURL: false),
            let u = URLComponents(url: url, resolvingAgainstBaseURL: false)
        else { return url }
        let under = URLComponents(url: base, resolvingAgainstBaseURL: false)?.percentEncodedPath ?? ""
        var rest = u.percentEncodedPath
        if under.count > 1, rest.hasPrefix(under) { rest.removeFirst(under.count) }
        while c.percentEncodedPath.hasSuffix("/") { c.percentEncodedPath.removeLast() }
        c.percentEncodedPath += rest.hasPrefix("/") ? rest : "/" + rest
        c.percentEncodedQuery = u.percentEncodedQuery
        return c.url ?? url
    }

    // MARK: Lifecycle

    /// Accounts and their caches are read before the first frame, so the window opens showing the last session's
    /// sidebar and list rather than a spinner; the network checks them afterwards in `restore`.
    init(accounts: [Account]? = nil, defaults: UserDefaults = .conductor) {
        LaunchProbe.once("session.init")
        self.defaults = defaults
        lastFilters = defaults.data(forKey: "lastList").flatMap {
            try? JSONDecoder().decode(ListFilters.self, from: $0)
        }
        customPresets =
            (try? JSONDecoder().decode(
                [CustomPreset].self, from: defaults.data(forKey: "customPresets") ?? Data())) ?? []
        hiddenPresets = Set(defaults.stringArray(forKey: "hiddenPresets") ?? [])
        stored = accounts ?? Self.launchAccounts.take() ?? Keychain.load()
        LaunchProbe.once("keychain.read")
        #if DEBUG
            // Dev convenience: CONDUCTOR_SITE/EMAIL/TOKEN (and _2, _3…) sign in without the form. They are merged
            // into the Keychain and saved, so a build run from Xcode without them finds the same accounts: every
            // Debug build is signed with the same team and reads the same data protection keychain item.
            let env = ProcessInfo.processInfo.environment
            let envAccounts: [Account] = ["", "_2", "_3"].compactMap { n in
                guard let site = env["CONDUCTOR_SITE\(n)"].flatMap(Account.normalizeSite),
                    let email = env["CONDUCTOR_EMAIL\(n)"], let token = env["CONDUCTOR_TOKEN\(n)"]
                else { return nil }
                return Account(site: site, email: email, token: token)
            }
            // Only over a keychain that answered: merged into a locked one's empty list they would replace it.
            if accounts == nil, !ConductorApp.hostingTests, !envAccounts.isEmpty, !Keychain.isUnavailable {
                // An explicit switch to OAuth survives the next Xcode launch with an old API token in the environment.
                for a in envAccounts {
                    if let i = stored.firstIndex(where: { $0.id == a.id }) {
                        if stored[i].oauth == nil { stored[i] = a }
                    } else {
                        stored.append(a)
                    }
                }
                Keychain.save(stored)
            }
        #endif
        if Keychain.isLocked { waitForUnlock() } else { adopt(stored) }
        IssueWindows.session = self
        // Posted also when there was nothing to restore; the session exists before restoration starts.
        NotificationCenter.default.addObserver(
            forName: NSApplication.didFinishRestoringWindowsNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                let waiting = self?.pendingOpens ?? []
                self?.pendingOpens = nil
                for t in waiting { IssueWindows.open(t, activate: true) }
                // Not beside a restored issue window: made at once, the spare one held up its page by some 70 ms.
                DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                    IssueWindows.keepSpare()
                    Self.reportUnsent()
                }
            }
        }
        LaunchProbe.once("session.ready")
    }

    /// Only after we know which accounts are still signed in.
    private static func reportUnsent() {
        guard !Keychain.isUnavailable, !ConductorApp.hostingTests,
            !OutgoingWrites.shared.quitting, let message = OutgoingWrites.shared.takeUnsent()
        else { return }
        IssueWindows.report(message)
    }

    /// The Keychain's accounts as `prepare` read them, for `init`.
    private static var launchAccounts: [Account]?
    /// Each account's cache as `prepare` decoded it, by account id; `preparing` is busy until every one has landed.
    /// Joined through a lock: the main run loop never turns during launch, so a hop to the main actor would wait.
    private nonisolated static let prepared = Mutex<[UUID: CachedAccount]>([:])
    private nonisolated static let preparing = DispatchGroup()
    /// The whole list `prepare` decodes beside the caches, by account: its file name and rows (see `launchWhole`).
    private nonisolated static let wholes = Mutex<[UUID: (String, [Issue])]>([:])
    private nonisolated static let decodingWhole = DispatchGroup()

    /// Account `id`'s whole list `name` as `prepare` decoded it, once. The list that opens on a place past its first
    /// page waits for it for its first frame, the window built meanwhile; with `init` waiting, it held the window.
    nonisolated static func launchWhole(_ name: String, account id: UUID) -> [Issue]? {
        decodingWhole.wait()
        return wholes.withLock { $0[id]?.0 == name ? $0.removeValue(forKey: id)?.1 : nil }
    }

    private static func migrateCaches(for accounts: [Account]) {
        guard !Keychain.isUnavailable, !ConductorApp.hostingTests else {
            return
        }
        DiskCache.migrateLegacyFolders(for: accounts)
        DiskCache.removeLegacyMedia(keeping: Set(accounts.map(\.id)))
    }

    /// Reads the Keychain and decodes every account's cache on other threads, from `ConductorApp.init`: SwiftUI
    /// makes the session some 40 ms later, and `init` takes what is done by then and waits for the rest. Behind each
    /// decode, still off the main thread, the icons its rows draw and the page the preview showed at quit.
    static func prepare() {
        let accounts = Keychain.load()
        launchAccounts = accounts
        migrateCaches(for: accounts)
        let preview = IssueDetailStore.lastPreviewed
        let targets = [preview].compactMap { $0 } + IssueWindows.lastTargets.filter { $0 != preview }
        IssueDetailStore.prepare(Set(targets.filter { t in accounts.contains { $0.id == t.accountID } }))
        // The list shown last, when its place is past its first page (see `ScrollMemory`): its whole list too, account
        // by account, so that its first frame stands on the row.
        decodingWhole.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            defer { decodingWhole.leave() }
            guard let last = ScrollMemory.stored().first, last.deep else { return }
            let name = IssueListStore.wholeName(last.list.jql)
            let mine = accounts.filter { last.list.accounts.contains($0.id) }
            DispatchQueue.concurrentPerform(iterations: mine.count) { i in
                guard let issues: [Issue] = DiskCache.load(account: mine[i], name: name) else { return }
                wholes.withLock {
                    if !mine[i].cacheAccess.isRemoved { $0[mine[i].id] = (name, issues) }
                }
            }
        }
        for account in accounts {
            preparing.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                let c = CachedAccount(account)
                prepared.withLock { $0[account.id] = c }
                preparing.leave()
                // Build restored pages beside the icon warm-up. Waiting for all the project's
                // icons first could miss the window's only chance to take its page.
                let pages = targets.filter { $0.accountID == account.id }
                if !pages.isEmpty {
                    if c.me == nil {
                        IssueDetailStore.skipSeed(pages)
                    } else {
                        DispatchQueue.global(qos: .userInitiated).async {
                            IssueDetailStore.seed(pages, account: account, cached: c)
                        }
                    }
                }
                ImageCache.warm(
                    AccountState.imageURLs(Array(c.lists.values.joined()), projects: c.projects, me: c.me),
                    account: account)
            }
        }
    }

    /// Makes a state per account from what is on disk and queues each for its network check.
    private func adopt(_ accounts: [Account]) {
        // An existing installation can launch offline and sign out before any account comes online.
        if !accounts.isEmpty, !defaults.bool(forKey: "hasSignedIn") { defaults.set(true, forKey: "hasSignedIn") }
        // A locked Keychain can return no accounts until the first unlock. Wait for the real list.
        if !Keychain.isUnavailable
            && (defaults !== UserDefaults.standard
                || !ConductorApp.hostingTests)
        {
            restoreSearches()
            // These old issue keys have no owner. Never copy them to whichever account opens the page first.
            defaults.removeObject(forKey: "foldedSections")
            defaults.removeObject(forKey: "childSorts")
            OutgoingWrites.keepUnsent(for: Set(accounts.map(\.id)), defaults: defaults)
        }
        Self.preparing.wait()
        let ready = Self.prepared.withLock { p in
            defer { p = [:] }
            return p
        }
        // One thread per account not decoded yet: each reads a dozen small files and its recent lists.
        let cached = Mutex([CachedAccount?](repeating: nil, count: accounts.count))
        DispatchQueue.concurrentPerform(iterations: accounts.count) { i in
            let c = ready[accounts[i].id] ?? CachedAccount(accounts[i])
            cached.withLock { $0[i] = c }
        }
        for (account, c) in zip(accounts, cached.withLock { $0 }) {
            observeGrant(account)
            let st = AccountState(account: account, defaults: defaults)
            if let c, st.apply(c) { attach(st) }
            connecting.append(st)
        }
        // After unlock, just as at launch, a cached account can draw before Jira answers.
        isRestoring = states.isEmpty && !stored.isEmpty
    }

    /// States made at launch, waiting for their first network check.
    private var connecting: [AccountState] = []
    /// Account IDs are reused when signing back in. Replies from before a change still belong to the old sign-in.
    @ObservationIgnored private var accountChanges: [UUID: UUID] = [:]

    private func isCurrent(_ account: Account, since change: UUID?, checking st: AccountState? = nil) -> Bool {
        guard !Task.isCancelled, !account.cacheAccess.isRemoved, accountChanges[account.id] == change,
            stored.contains(account)
        else { return false }
        if let st, let attached = state(account.id) { return attached === st }
        return true
    }

    @ObservationIgnored private var unlocking: Task<Void, Never>?

    /// A background launch may have no window until the first Dock click. Listen from launch, and
    /// check again on activation in case the Mac unlocked before AppKit delivered the notification.
    func waitForUnlock(
        read: @escaping @MainActor () -> [Account]? = {
            let accounts = Keychain.load()
            return Keychain.isLocked ? nil : accounts
        }
    ) {
        isRestoring = true
        unlocking = Task { [weak self] in
            let center = NotificationCenter.default
            let wake = center.publisher(for: .NSApplicationProtectedDataDidBecomeAvailable)
                .merge(with: center.publisher(for: NSApplication.didBecomeActiveNotification))
                .map { _ in () }
            // Cover a missed notification or a Keychain that is still locked at the first event.
            let retry = Timer.publish(every: 1, on: .main, in: .common).autoconnect()
                .filter { _ in NSApp.isProtectedDataAvailable }.map { _ in () }
            for await _ in wake.merge(with: retry).prepend(()).values {
                guard let self else { return }
                guard let accounts = read() else { continue }
                self.unlocking = nil
                if !Keychain.isUnavailable {
                    self.stored = accounts
                    Self.migrateCaches(for: accounts)
                    self.adopt(accounts)
                    Self.reportUnsent()
                }
                await self.restore()
                return
            }
        }
    }

    /// Verifies every account and refreshes it in the background. Once per process: every main window asks.
    func restore() async {
        if let unlocking { return await unlocking.value }
        guard !didRestore else { return }
        didRestore = true
        watchConnectivity()
        _ = Drafts.shared  // Move interrupted submissions to Outbox before the first verification.
        Outbox.shared.resume(in: self, launch: true)
        defer {
            isRestoring = false
            openResolvedLinks()
            unresolvedLinks.removeAll()
        }
        let pending = connecting.map { st in
            let account = st.account
            let change = accountChanges[st.id]
            return Task { @MainActor in
                @MainActor func current() -> Bool { isCurrent(account, since: change, checking: st) }
                guard current() else { return }
                let failure: (any Error)?
                do {
                    try await st.load(while: current)
                    failure = nil
                } catch { failure = error }
                // A cached account could be removed while its launch check was still in flight.
                guard current() else { return }
                if let failure {
                    if state(st.id) != nil {
                        // Already attached from its cache: keep one section in the sidebar and show the error there.
                        st.error = failure
                    } else {
                        // Even a 401 can be a captive portal. Keep the saved account with a way to retry.
                        unreachable[account.id] = failure
                    }
                    openResolvedLinks()
                } else {
                    // A slow site does not hold a ready one. Attach keeps the saved sidebar order.
                    attach(st)
                    Outbox.shared.resume(in: self)
                    isRestoring = false
                }
            }
        }
        connecting = []
        for task in pending { await task.value }
        LaunchProbe.once("restore.done")
    }
    private var didRestore = false

    /// Adds a state to the live list, keeping the stored order and dealing a colour the first time.
    func attach(_ st: AccountState) {
        defer { openResolvedLinks() }  // a cached account may now know another project
        guard !states.contains(where: { $0.id == st.id }) else { return }
        if st.colorName.isEmpty { st.setColor(Palette.next(avoiding: states.map(\.colorName))) }
        states.append(st)
        let order = stored.map(\.id)
        states.sort { (order.firstIndex(of: $0.id) ?? .max) < (order.firstIndex(of: $1.id) ?? .max) }
        // With no cache (after Clear Cache) the window is up with the first: All Accounts went on without the rest.
        if states.count > 1 { listTick += 1 }
    }

    /// Never write a stale snapshot after a refresh races a sign-out, a reorder or another sign-in.
    private func observeGrant(_ account: Account) {
        guard let grant = account.oauth else { return }
        let id = account.id
        grant.save = { [weak self, weak grant] in
            guard let self, let grant, self.stored.contains(where: { $0.oauth === grant }) else { return false }
            return Keychain.save(self.stored)
        }
        grant.onRejection = { [weak self, weak grant] error in
            guard let self, let grant, let st = self.state(id), st.account.oauth === grant else { return }
            st.error = error
        }
    }

    /// The browser may already be signed in as someone else. Match the Jira user, even when email is hidden.
    private func cloudAccount(_ candidate: Account, user: JiraUser, replacing: Account?) throws -> Account {
        var account = candidate
        if let grant = candidate.oauth {
            let email = user.emailAddress.flatMap { $0.isEmpty ? nil : $0 } ?? user.accountId
            account = Account(site: candidate.site, email: email, token: "")
            account.oauth = grant
        }
        account.cloudUserID = user.accountId
        func userID(_ a: Account) -> String? { a.cloudUserID ?? state(a.id)?.me?.accountId }
        let existing =
            replacing
            ?? stored.first { a in
                a.isTwin(of: account) || (a.site.host() == account.site.host() && userID(a) == user.accountId)
            }
        if let existing, account.oauth != nil || existing.oauth != nil {
            let sameSite: Bool
            if let previous = existing.oauth, let next = account.oauth {
                sameSite = previous.cloudID == next.cloudID
            } else {
                sameSite = existing.site.host() == account.site.host()
            }
            guard stored.contains(existing), sameSite,
                userID(existing).map({ $0 == user.accountId }) ?? existing.isTwin(of: account)
            else { throw OAuth.Failure.identity }
            account.id = existing.id
            if account.oauth != nil { account.email = existing.email }
        }
        return account
    }

    /// Adds an account after validating it, or gives one already here its new token, or its new site. By id (host +
    /// lowercased email, kept through a new site), as `remove` and `attach` go, and in place: the account keeps its
    /// sidebar slot, name and colour, and a live one its state, which every list row and window holds; replaced, they
    /// went on with the rejected token (CON-285).
    @discardableResult
    func add(_ account: Account, replacing: Account? = nil) async throws -> AccountState {
        var account = account
        guard replacing?.cacheAccess.isRemoved != true else { throw CancellationError() }
        if account.cacheAccess.isRemoved { account.cacheAccess = Account.CacheAccess() }
        let changes = accountChanges
        let checked = try await AccountState.Check(JiraClient(account: account))
        if !account.isServer {
            account = try cloudAccount(account, user: checked.me, replacing: replacing)
        }
        if let twin = stored.first(where: { $0.isTwin(of: account) }) {
            guard replacing == nil || replacing?.id == twin.id else { throw OAuth.Failure.identity }
            account.id = twin.id
        }
        let old = stored.first { $0.id == account.id }
        if let old { account.cacheAccess = old.cacheAccess }
        try Task.checkCancellation()
        guard accountChanges[account.id] == changes[account.id], replacing == nil || replacing == old,
            !stored.contains(where: { $0.id != account.id && $0.isTwin(of: account) })
        else { throw CancellationError() }

        var next = stored
        if let i = next.firstIndex(where: { $0.id == account.id }) {
            next[i] = account
        } else {
            next.append(account)
        }
        guard Keychain.save(next) else { throw OAuth.Failure.save }
        if stored.isEmpty, !defaults.bool(forKey: "hasSignedIn") {
            defaults.set(true, forKey: "hasSignedIn")
            welcomePending = true
        }
        stored = next
        observeGrant(account)
        let st = state(account.id) ?? AccountState(account: account, defaults: defaults)
        let previous = old ?? st.account
        accountChanges[account.id] = UUID()
        Notifier.shared.reset(account.id, signedInAt: Date())
        connecting.removeAll { $0.id == account.id }
        st.accept(checked, account: account)
        if let host = previous.site.host() { forget(host: host) }
        attach(st)
        Outbox.shared.resume(in: self)
        isRestoring = false
        unreachable[account.id] = nil
        // Lists and pages of the account were fetched with the rejected token, or lack it (All Accounts).
        reloadTick += 1
        return st
    }

    func retry(_ account: Account, automatic: Bool = false) async {
        // Retry verifies an existing account. It must never save credentials or add back
        // a site removed while this task was queued or waiting on the network.
        let change = accountChanges[account.id]
        guard isCurrent(account, since: change) else { return }
        let st = state(account.id) ?? AccountState(account: account, defaults: defaults)
        func current() -> Bool { isCurrent(account, since: change, checking: st) }
        do {
            try await st.load(while: current)
            guard current() else { return }
            attach(st)
            unreachable[account.id] = nil
            recovered(automatic: automatic)
        } catch {
            if current() {
                if state(account.id) === st { st.error = error } else { unreachable[account.id] = error }
            }
        }
    }

    /// The Keychain holds one item for all accounts. Change it first so a locked Keychain leaves
    /// everything, including drafts and unsent edits, in place for another attempt.
    @discardableResult
    func remove(_ account: Account, save: @MainActor ([Account]) -> Bool = Keychain.save) -> Bool {
        guard let current = stored.first(where: { $0.id == account.id }),
            current.cacheAccess === account.cacheAccess
        else { return true }  // a stale dialog must not remove a later sign-in
        let next = stored.filter { $0.id != current.id }
        guard save(next) else { return false }
        stored = next
        let st = state(account.id)
        let hosts = [current.site.host(), st?.baseURL?.host()].compactMap { $0?.lowercased() }
        // A bare key may have belonged to the account that just signed out.
        unresolvedLinks.removeAll { $0.host.map { hosts.contains($0.lowercased()) } ?? true }
        pendingOpens?.removeAll { $0.accountID == account.id }
        accountChanges[account.id] = UUID()
        connecting.removeAll { $0.id == account.id }
        st?.signOut()
        DiskCache.remove(current)
        OutgoingWrites.shared.cancel(current.cacheAccess)
        Notifier.shared.forget(current)
        IssueDetailStore.forget(account: account.id)
        Self.wholes.withLock { $0[account.id] = nil }
        states.removeAll { $0.id == account.id }
        unreachable[account.id] = nil
        Quota.shared.resume(account.id)
        if stored.isEmpty {
            welcomePending = false
            isRestoring = false
        }
        if windowOpened?.target.accountID == current.id { windowOpened = nil }
        if launchPreview?.accountID == current.id { launchPreview = nil }
        if navigationRequest?.includes(current.id) == true { navigationRequest = nil }
        if lastFilters?.includes(current.id) == true { lastFilters = nil }
        writeTicks.removeAll()
        // Close editors before purging their last drafts.
        if IssueWindows.session === self { IssueWindows.forget(account: current.id) }
        Drafts.shared.forget(account: current.id)
        Bin.shared.forget(account: current.id)
        forgetPreferences(current.id)
        forget(host: current.site.host() ?? "", removing: current.id)
        return true
    }

    private func forgetPreferences(_ id: UUID) {
        clearRecentSearches(including: id)
        defaults.removeObject(forKey: "accountTitle.\(id)")
        defaults.removeObject(forKey: "lastAccountTitle.\(id)")
        defaults.removeObject(forKey: "accountColor.\(id)")
        if customPresets.contains(where: { $0.filters.account == id || $0.filters.accounts?.contains(id) == true }) {
            customPresets = customPresets.compactMap { preset in
                guard let filters = preset.filters.excluding(id) else { return nil }
                var kept = preset
                kept.filters = filters
                return kept
            }
            savePresets()
        }
        let kept = hiddenPresets.filter { !$0.hasPrefix("\(id):") }
        if kept != hiddenPresets {
            hiddenPresets = kept
            defaults.set(Array(kept).sorted(), forKey: "hiddenPresets")
        }
        defaults.removeObject(forKey: "allProjectsExpanded.\(id)")
        if defaults.string(forKey: "lastCreateProject")?.hasPrefix("\(id)|") == true {
            defaults.removeObject(forKey: "lastCreateProject")
        }
        if let folded = defaults.stringArray(forKey: "collapsedEpics"),
            folded.contains(where: { $0.hasPrefix("\(id)|") })
        {
            defaults.set(folded.filter { !$0.hasPrefix("\(id)|") }, forKey: "collapsedEpics")
        }
        if let data = defaults.data(forKey: "lastIssueWindows"),
            let targets = try? JSONDecoder().decode([IssueTarget].self, from: data),
            targets.contains(where: { $0.accountID == id })
        {
            defaults.set(try? JSONEncoder().encode(targets.filter { $0.accountID != id }), forKey: "lastIssueWindows")
        }
        ScrollMemory.forget(account: id, defaults: defaults)
        // Guard the installed app’s history even if a test explicitly passes .standard.
        guard
            defaults !== UserDefaults.standard
                || !ConductorApp.hostingTests
        else { return }
        if let data = defaults.data(forKey: "lastList"),
            (try? JSONDecoder().decode(ListFilters.self, from: data))?.includes(id) != false
        {
            defaults.removeObject(forKey: "lastList")
        }
        defaults.removeObject(forKey: Folds.key(id))
        defaults.removeObject(forKey: ChildSorts.key(id))
        OutgoingWrites.keepUnsent(for: Set(stored.map(\.id)), defaults: defaults)
    }

    /// A host no account uses (one removed or given a new site, or a site that failed to sign in): its Spotlight
    /// results open nothing, and its offline flag, which only a reply from it clears, kept Working Offline up for
    /// good. Cleared as a reply would, so a request still out to it is old news.
    func forget(host: String, removing account: UUID? = nil) {
        let inUse = stored.contains(where: { $0.site.host() == host })
        if !inUse || account != nil { Spotlight.forget(host: host, account: account, defaults: defaults) }
        if !inUse { Connectivity.shared.reportSuccess(host: host) }
    }

    /// The sidebar's drag: reorders the live accounts and saves the order with them.
    func moveAccounts(fromOffsets from: IndexSet, toOffset to: Int) {
        states.move(fromOffsets: from, toOffset: to)
        // Unreachable accounts keep their slots; the live ones fill theirs in the new order.
        var live = states.compactMap { st in stored.first { $0.id == st.id } }.makeIterator()
        stored = stored.map { a in states.contains { $0.id == a.id } ? live.next() ?? a : a }
        Keychain.save(stored)
    }

    /// Tries again what failed: an account whose check failed or whose site stopped answering runs it again whole
    /// (only a check that passes clears the sidebar's error mark) and an unreachable one signs in again. Healthy
    /// accounts are left alone, or one dead site would re-sync every other one every 20 s. When something comes back,
    /// every list and open issue reloads.
    func reconnect(automatic: Bool = false) async {
        let offline = Connectivity.shared.isOffline
        func eligible(_ account: Account) -> Bool {
            guard automatic else { return true }
            // A refused token waits for a new one, for Retry, or for Jira to take it again (`Connectivity.signedIn`).
            // Only an answer of its site ends Working Offline, so while that is down it is asked all the same.
            let error = state(account.id)?.error ?? unreachable[account.id]
            return (account.oauth == nil || NSApp.isActive) && !Quota.shared.holds(account.id)
                && (error?.isRejectedSignIn != true
                    || Connectivity.shared.offlineHosts.contains(account.site.host() ?? ""))
        }
        // Out of quota, one answer is all it takes: the rest follows that (`quotaChanged`).
        let paused = Set(Quota.shared.pauses.keys)
        for st in states where paused.contains(st.id) && eligible(st.account) {
            do { _ = try await st.client.myself() } catch { if error.isRejectedSignIn { st.error = error } }
        }
        // A site whose read failed after its check passed counts too: nothing else asks it again, so its flag, and
        // Working Offline, stayed up for good once it was back.
        let failed = Set(
            states.filter {
                !paused.contains($0.id) && ($0.error != nil || Connectivity.shared.offlineHosts.contains($0.host))
            }.map(\.id))
        let tasks = states.filter { failed.contains($0.id) && eligible($0.account) }.map { st in
            Task { @MainActor in
                do { try await st.load() } catch { if !error.isCancelled { st.error = error } }
            }
        }
        for t in tasks { await t.value }
        var reloaded = false
        for account in accounts where unreachable[account.id] != nil && eligible(account) {
            await retry(account, automatic: automatic)
            if state(account.id) != nil { reloaded = true }
        }
        // Only once something came back: a site that keeps failing must not reload every page every 20 s. An account
        // back just now has reloaded them all.
        if !reloaded, !Connectivity.shared.isOffline,
            offline || states.contains(where: { failed.contains($0.id) && $0.error == nil })
        {
            recovered(automatic: automatic)
        }
    }

    /// An account ran out of its quota, or Jira takes its requests again: said once, whatever windows show it. One that
    /// is back is checked again whole, as after an outage, for the pass the quota cut short.
    private func quotaChanged(_ id: UUID) {
        guard let account = accounts.first(where: { $0.id == id }) else { return }
        let name = distinctName(account)
        if let pause = Quota.shared.pauses[id] {
            let unsent = Outbox.shared.items.count { $0.accountID == id }
            return Speech.post(QuotaBanner.text(name, resumes: pause.resumes, unsent: unsent))
        }
        Speech.post(String(localized: "Updates for \(name) have resumed."))
        guard let st = state(id) else { return }  // one that never connected is attached by its own retry
        recovered(automatic: account.oauth == nil)  // or an OAuth page behind another app stays old with no banner
        Task { @MainActor in
            do { try await st.load() } catch { if !error.isCancelled { st.error = error } }
        }
    }

    /// While offline, out of quota or with an account that failed its check, retries every 20 s so a dropped VPN, a
    /// sleeping laptop or a site that was down recovers on its own. The same tick keeps each account's people a day
    /// fresh.
    @ObservationIgnored private var online: AnyCancellable?
    @ObservationIgnored private var quota: AnyCancellable?
    @ObservationIgnored private var signedIn: AnyCancellable?
    private func watchConnectivity() {
        online = Connectivity.shared.reconnected.sink { [weak self] host in
            if let self { Outbox.shared.resume(in: self, host: host) }
        }
        quota = Quota.shared.changed.sink { [weak self] in self?.quotaChanged($0) }
        signedIn = Connectivity.shared.signedIn.sink { [weak self] account in
            guard let self, state(account.id)?.error?.isRejectedSignIn == true else { return }
            Task { await self.retry(account, automatic: true) }
        }
        Task { @MainActor in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(20))
                for st in states
                where (st.account.oauth == nil || NSApp.isActive) && !Quota.shared.holds(st.id) { st.refreshPeople() }
                if Connectivity.shared.isOffline || !Quota.shared.pauses.isEmpty
                    || states.contains(where: { $0.error?.isRejectedSignIn == false })
                    || unreachable.values.contains(where: { !$0.isRejectedSignIn })
                {
                    await reconnect(automatic: true)
                }
            }
        }
    }

    // MARK: Sidebar presets

    /// Filters the user saved from the list, shown in the sidebar under their account (or All Accounts).
    private(set) var customPresets: [CustomPreset]
    /// Built-in entries the user hid; Settings brings them all back.
    private(set) var hiddenPresets: Set<String>

    /// The list a Go menu shortcut opens: unified when several accounts are signed in.
    func filters(for smart: Smart) -> ListFilters? {
        if states.count > 1, smart != .recent { return smart.filters(account: nil) }
        return states.first.map { smart.filters(account: $0.id) }
    }

    /// One sidebar section's entries: the built-in lists, the user's own, and an account's Jira favourite filters.
    func presets(account st: AccountState?) -> [Preset] {
        let id = st?.id
        let prefix = id?.uuidString ?? "all"
        // Recently Viewed stays per account: Jira's history can't be merged across sites.
        var list = Smart.allCases.filter { st != nil || $0 != .recent }
            .map {
                Preset(
                    id: "\(prefix):\($0.rawValue)", name: $0.title, symbol: $0.symbol, filters: $0.filters(account: id))
            }
        list += customPresets.filter { $0.filters.account == id }
            .map { Preset(id: $0.id.uuidString, name: $0.name, symbol: $0.symbol, filters: $0.filters, custom: true) }
        if let st {
            list += st.filters.map { f in
                var fl = ListFilters()
                fl.account = st.id
                fl.jiraFilter = f
                fl.status = .any  // the filter's own JQL decides what shows
                return Preset(
                    id: "\(prefix):filter:\(f.id)", name: f.name, symbol: "line.3.horizontal.decrease.circle",
                    filters: fl)
            }
        }
        return list.filter { !hiddenPresets.contains($0.id) }
    }

    /// The sidebar entry these filters came from, for the window title: a saved filter by its own name, not by its
    /// project's.
    func title(for f: ListFilters) -> String { title(for: f, preset: preset(matching: f)) }

    /// With the entry already found: finding it builds every entry of every account.
    func title(for f: ListFilters, preset: Preset?) -> String {
        if let p = preset { return p.name }
        if let key = f.project, let id = f.account {
            return state(id)?.projects.first { $0.key == key }?.name ?? key
        }
        return String(localized: "Issues")
    }

    /// The sidebar entry these filters came from. The exact one first; else a built-in one with another status chip
    /// or sort order: it is built with whatever the Hide Done default is at the time, and neither flipping that
    /// setting nor re-sorting the list must unname it. A saved filter matches only as saved, status and sort with
    /// it: one saved from a project with another status took the project's own list, and its highlight (CON-296).
    func preset(matching f: ListFilters) -> Preset? {
        // Every match, even one ignoring the status or sort, has this exact account.
        if let id = f.account, state(id) == nil { return nil }
        return Self.preset(matching: f, in: presets(account: f.account.flatMap(state)))
    }

    static func preset(matching f: ListFilters, in all: [Preset]) -> Preset? {
        func loose(_ a: ListFilters) -> ListFilters {
            var a = a
            a.status = .any
            a.sort = ListFilters.Sort()
            return a
        }
        var untyped = f
        untyped.text = ""
        var (everywhere, untypedEverywhere) = (f, untyped)
        (everywhere.accounts, untypedEverywhere.accounts) = (nil, nil)
        // A saved search carries its text, and a saved filter its accounts, so the exact list first; else a search
        // typed on a list, or a few accounts picked on an All Accounts one, does not unname it.
        for g in [f, untyped, everywhere, untypedEverywhere] {
            if let p = all.first(where: { $0.filters == g })
                ?? all.first(where: { !$0.custom && loose($0.filters) == loose(g) })
            {
                return p
            }
        }
        return nil
    }

    func addPreset(name: String, filters: ListFilters, icon: String = "bookmark") {
        customPresets.append(CustomPreset(id: UUID(), name: name, filters: filters, icon: icon))
        savePresets()
    }

    func editPreset(_ id: String, name: String, icon: String) {
        guard !name.isEmpty, let i = customPresets.firstIndex(where: { $0.id.uuidString == id }) else { return }
        customPresets[i].name = name
        customPresets[i].icon = icon
        savePresets()
    }

    /// Into the Bin on the way out, so a deleted filter can come back as it was.
    func removePreset(_ id: String) {
        guard let p = customPresets.first(where: { $0.id.uuidString == id }) else { return }
        Bin.shared.put(.preset(p), account: p.filters.account, key: "")
        customPresets.removeAll { $0.id == p.id }
        savePresets()
    }

    func restorePreset(_ p: CustomPreset) {
        customPresets.append(p)
        savePresets()
    }

    func hidePreset(_ id: String) {
        hiddenPresets.insert(id)
        defaults.set(Array(hiddenPresets).sorted(), forKey: "hiddenPresets")
    }

    func showHiddenPresets() {
        hiddenPresets = []
        defaults.removeObject(forKey: "hiddenPresets")
    }

    private func savePresets() {
        defaults.set(try? JSONEncoder().encode(customPresets), forKey: "customPresets")
    }

    // MARK: Recent searches

    /// A query submitted to several accounts belongs to that exact selection, regardless of sidebar order.
    private var searchHistory: [Set<UUID>: [String]] = [:]

    func searchAccounts(for filters: ListFilters) -> Set<UUID> {
        if let id = filters.account { return [id] }
        return filters.accounts ?? Set(stored.map(\.id))
    }

    func recentSearches(for accounts: Set<UUID>) -> [String] {
        searchHistory[accounts] ?? []
    }

    func recordSearch(_ text: String, for accounts: Set<UUID>) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard t.count > 1, !accounts.isEmpty, accounts.isSubset(of: stored.map(\.id)) else { return }
        var list = recentSearches(for: accounts).filter { $0 != t }
        list.insert(t, at: 0)
        searchHistory[accounts] = Array(list.prefix(10))
        saveSearches()
    }

    func clearRecentSearches(including id: UUID? = nil) {
        if let id {
            guard searchHistory.keys.contains(where: { $0.contains(id) }) else { return }
            searchHistory = searchHistory.filter { !$0.key.contains(id) }
        } else {
            searchHistory.removeAll()
        }
        saveSearches()
    }

    private func restoreSearches() {
        let ids = Set(stored.map(\.id))
        if let legacy = defaults.stringArray(forKey: "recentSearches") {
            // The old list had no owners. Keep it together under the original All Accounts selection.
            if !ids.isEmpty && !legacy.isEmpty { searchHistory[ids] = legacy }
            saveSearches()
        } else if let data = defaults.data(forKey: "recentSearches"),
            let saved = try? JSONDecoder().decode([Set<UUID>: [String]].self, from: data)
        {
            searchHistory = saved.filter { !$0.key.isEmpty && $0.key.isSubset(of: ids) }
            if saved.count != searchHistory.count { saveSearches() }
        }
    }

    private func saveSearches() {
        if searchHistory.isEmpty {
            defaults.removeObject(forKey: "recentSearches")
        } else {
            defaults.set(try? JSONEncoder().encode(searchHistory), forKey: "recentSearches")
        }
    }

    // MARK: Deep links

    /// Handles `conductor://issue/KEY`, `conductor://open?url=…` and plain Jira browse URLs.
    func open(url: URL) {
        #if DEBUG || PROBES
            FrameProbe.shared.input("url")
        #endif
        var target = url
        if url.scheme == "conductor" {
            if url.host() == "issue" {
                let key = url.lastPathComponent.uppercased()
                // "conductor://issue/" has no key: its "/" opened a window on an HTTP 405 (CON-343).
                if Self.isKey(key) { openLinkedIssue(key, host: nil) }
                return
            }
            guard
                let raw = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: {
                    $0.name == "url"
                })?.value,
                let inner = URL(string: raw)
            else { return }
            target = inner
        }
        guard let key = Self.issueKey(in: target), let host = target.host() else { return }
        openLinkedIssue(key, host: host)
    }

    private func openLinkedIssue(_ key: String, host: String?) {
        // A bare key may belong to a saved account whose projects are still loading.
        let checking = isRestoring || stored.contains(where: isChecking)
        if let st = linkState(key: key, host: host, allowFallback: !checking) {
            open(IssueTarget(accountID: st.id, key: key))
        } else if checking {
            unresolvedLinks.append((key, host))
        } else if let host {
            NSLog("No account for %@; not opening %@", host, key)
        }
    }

    private func openResolvedLinks() {
        guard !unresolvedLinks.isEmpty else { return }
        let links = unresolvedLinks
        unresolvedLinks.removeAll()
        for link in links {
            if let st = linkState(key: link.key, host: link.host, allowFallback: stored.count == 1) {
                open(IssueTarget(accountID: st.id, key: link.key))
            } else {
                unresolvedLinks.append(link)
            }
        }
    }

    private func isChecking(_ account: Account) -> Bool { state(account.id) == nil && unreachable[account.id] == nil }

    /// At launch, with no cache to show meanwhile: the account's windows wait, also behind an account already in.
    func isSigningIn(_ id: UUID) -> Bool { isRestoring || stored.contains { $0.id == id && isChecking($0) } }

    private func linkState(key: String, host: String?, allowFallback: Bool) -> AccountState? {
        if let host {
            let match = state(host: host)
            if match?.host.caseInsensitiveCompare(host) == .orderedSame { return match }
            // A Server's base URL takes second place to the site the link names.
            if stored.contains(where: { $0.site.host()?.caseInsensitiveCompare(host) == .orderedSame && isChecking($0) }
            ) {
                return nil
            }
            return match
        }
        let match = state(forKey: key, allowFallback: allowFallback)
        if let match, let index = stored.firstIndex(where: { $0.id == match.id }),
            stored[..<index].contains(where: isChecking)
        {
            return nil
        }
        return match
    }

    /// The account whose projects include the key's ("ES-123" → ES), else the first one.
    func state(forKey key: String, allowFallback: Bool = true) -> AccountState? {
        let project = key.prefix { $0 != "-" }
        return states.first { st in st.projects.contains { $0.key == project } } ?? (allowFallback ? states.first : nil)
    }

    /// A shared site's other accounts may have no access to this result. Only old items name a host.
    func open(spotlightID: String) {
        let parts = spotlightID.split(separator: "|", maxSplits: 1).map(String.init)
        guard parts.count == 2 else { return }
        if let id = UUID(uuidString: parts[0]) {
            guard stored.contains(where: { $0.id == id }) else { return }
            open(IssueTarget(accountID: id, key: parts[1]))
        } else {
            openLinkedIssue(parts[1], host: parts[0])
        }
    }

    /// "…/browse/ES-123", "…/jira/software/…/issues/ES-123" (or core) or "…?selectedIssue=ES-123" → "ES-123";
    /// a project's own page ("…/browse/ES") carries none.
    nonisolated static func issueKey(in url: URL) -> String? {
        let parts = url.pathComponents
        let i = parts.firstIndex(of: "browse") ?? (parts.contains("jira") ? parts.firstIndex(of: "issues") : nil)
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
        let raw =
            i.flatMap { $0 + 1 < parts.count ? parts[$0 + 1] : nil }
            ?? query?.first { $0.name == "selectedIssue" }?.value
        guard let key = raw?.uppercased(), isKey(key) else { return nil }
        return key
    }

    /// Whether the text is an issue key, in capitals: "ES-123".
    nonisolated static func isKey(_ text: String) -> Bool { text.wholeMatch(of: /[A-Z][A-Z0-9_]+-\d+/) != nil }

    /// Text pasted into a search field that is a link to an issue, as its key and the link's site; nil for any other.
    nonisolated static func issueLink(_ text: String) -> (key: String, host: String)? {
        guard let url = URL(string: text.trimmingCharacters(in: .whitespacesAndNewlines)),
            url.scheme?.hasPrefix("http") == true, let key = issueKey(in: url)
        else { return nil }
        return (key, url.host() ?? "")
    }
}

/// The last warm pass that ran to its end: its scope and the newest issue it saw (by `updated`, the site's clock).
struct Warmed: Codable, Sendable {
    var jql: String
    var newest: Date
}

/// What the last session left on disk for one account, read on any thread; `AccountState.apply` puts it in place.
struct CachedAccount: Sendable {
    var me: JiraUser?
    var baseURL: URL?
    var sprintField: String?
    var pointsFields: [String]
    var epics: EpicFields?
    var projects: [Project]
    var filters: [Filter]
    var issueTypeNames: [String]
    var jqlFields: [JQLAutocomplete.Field]
    var prefetched: [String: Date]
    var transitions: [String: [Transition]]
    var lists: [String: [Issue]]
    var listCounts: [String: Int]

    init(_ account: Account) {
        me = DiskCache.load(account: account, name: "me")
        baseURL = DiskCache.load(account: account, name: "baseURL")
        sprintField = DiskCache.load(account: account, name: "sprintField")
        pointsFields = DiskCache.load(account: account, name: "pointsFields") ?? []
        epics = DiskCache.load(account: account, name: "epicFields")
        projects = DiskCache.load(account: account, name: "projects") ?? []
        filters = DiskCache.load(account: account, name: "filters") ?? []
        issueTypeNames = DiskCache.load(account: account, name: "issueTypes") ?? []
        jqlFields = DiskCache.load(account: account, name: "jqlFields") ?? []
        prefetched = DiskCache.load(account: account, name: AccountState.prefetchedFile) ?? [:]
        transitions = DiskCache.load(account: account, name: "workflows-transitions") ?? [:]
        lists = DiskCache.recentLists(account: account)
        listCounts = DiskCache.load(account: account, name: "listCounts") ?? [:]
    }
}

struct CustomPreset: Codable, Identifiable {
    let id: UUID
    var name: String
    var filters: ListFilters
    // Older filters, including ones in the Bin, have no icon.
    var icon: String?
    var symbol: String {
        guard let icon, FilterIcon.choices.contains(icon) else { return "bookmark" }
        return icon
    }
}

extension EnvironmentValues {
    /// The account a view is working in. Set by the list, issue, create and board views for their children.
    @Entry var jira: AccountState? = nil
}

/// The boring system colours, which is the point: they read well on glass in both appearances.
enum Palette {
    /// Menu order; defaults are dealt from `dealOrder` so neighbouring accounts contrast.
    static let names = [
        "blue", "indigo", "purple", "pink", "red", "orange", "yellow", "green", "mint", "teal", "cyan", "brown", "gray",
    ]
    private static let dealOrder = [
        "blue", "green", "orange", "purple", "pink", "teal", "red", "yellow", "indigo", "mint", "cyan", "brown", "gray",
    ]

    static func title(_ name: String) -> String {
        switch name {
        case "indigo": String(localized: "Indigo")
        case "purple": String(localized: "Purple")
        case "pink": String(localized: "Pink")
        case "red": String(localized: "Red")
        case "orange": String(localized: "Orange")
        case "yellow": String(localized: "Yellow")
        case "green": String(localized: "Green")
        case "mint": String(localized: "Mint")
        case "teal": String(localized: "Teal")
        case "cyan": String(localized: "Cyan")
        case "brown": String(localized: "Brown")
        case "gray": String(localized: "Grey")
        default: String(localized: "Blue")
        }
    }

    static func color(named name: String) -> Color {
        switch name {
        case "indigo": .indigo
        case "purple": .purple
        case "pink": .pink
        case "red": .red
        case "orange": .orange
        case "yellow": .yellow
        case "green": .green
        case "mint": .mint
        case "teal": .teal
        case "cyan": .cyan
        case "brown": .brown
        case "gray": .gray
        default: .blue
        }
    }

    /// A filled disc as a real (non-template) image, so menus show the colour instead of a monochrome glyph.
    @MainActor static func swatch(_ name: String, size: CGFloat = 14) -> NSImage {
        let image = NSImage(size: NSSize(width: size, height: size), flipped: false) { rect in
            NSColor(color(named: name)).setFill()
            NSBezierPath(ovalIn: rect.insetBy(dx: 1, dy: 1)).fill()
            return true
        }
        image.isTemplate = false
        return image
    }

    static func next(avoiding used: [String]) -> String {
        dealOrder.first { !used.contains($0) } ?? dealOrder[used.count % dealOrder.count]
    }
}

// MARK: - Connectivity

/// Whether Jira is reachable, judged from every request's outcome. Reads fail quietly while offline
/// (the cached copy stays on screen and the sidebar says so); writes still report their error.
@MainActor @Observable
final class Connectivity {
    nonisolated static let shared = Connectivity()
    nonisolated init() {}
    /// The hosts that don't answer, each with what its first request failed with.
    private(set) var failures: [String: any Error] = [:]
    var offlineHosts: Set<String> { Set(failures.keys) }
    var isOffline: Bool { !failures.isEmpty }

    /// The common case is a response from an online host. Update its clock on the caller's
    /// thread. Only a change of reachability needs to reach the main actor.
    private struct Reply: Sendable {
        var answered: ContinuousClock.Instant?
        var offline = false
    }
    private nonisolated let replies = Mutex<[String: Reply]>([:])

    func report(_ error: any Error, host: String, sent: ContinuousClock.Instant = .now) {
        guard error.isOffline else { return }
        let failed = replies.withLock { sites in
            // A request sent before the site answered again hung through an outage (CON-287).
            if let last = sites[host]?.answered, last >= sent { return false }
            sites[host, default: Reply()].offline = true
            return true
        }
        if failed, failures[host] == nil { failures[host] = error }
    }

    private nonisolated func answered(_ host: String) -> Bool {
        replies.withLock { sites in
            let wasOffline = sites[host]?.offline == true
            sites[host] = Reply(answered: .now)
            return wasOffline
        }
    }

    nonisolated func received(host: String) async {
        if answered(host) { await clearIfOnline(host) }
    }

    func reportSuccess(host: String) {
        if answered(host) { clearIfOnline(host) }
    }

    let reconnected = PassthroughSubject<String, Never>()
    private func clearIfOnline(_ host: String) {
        if replies.withLock({ $0[host]?.offline != true }), failures.removeValue(forKey: host) != nil {
            reconnected.send(host)
        }
    }

    /// The accounts marked for a refused token, each since when: a site on its way up may refuse one it takes a moment
    /// later, and nothing automatic asks with it again (CON-552).
    private nonisolated let refusals = Mutex<[UUID: (account: Account, since: ContinuousClock.Instant)]>([:])
    /// Jira took the token of a marked account. Said once, until it is refused again.
    let signedIn = PassthroughSubject<Account, Never>()

    func mark(_ account: Account, refused: Bool) {
        refusals.withLock { $0[account.id] = refused ? (account, .now) : nil }
    }

    /// `sent`: an answer to a request from before the refusal is no news.
    nonisolated func accepted(_ account: Account, sent: ContinuousClock.Instant) async {
        let news = refusals.withLock {
            guard let refusal = $0[account.id], refusal.account == account, refusal.since <= sent else { return false }
            $0[account.id] = nil
            return true
        }
        if news { await MainActor.run { signedIn.send(account) } }
    }
}

extension Error {
    /// A request this app itself abandoned, e.g. a window closing or a newer load superseding it: not news.
    var isCancelled: Bool {
        self is CancellationError || (self as? URLError)?.code == .cancelled
    }

    /// Jira refused the token (a 401): only a new one helps, not a retry.
    var isRejectedSignIn: Bool { (self as? JiraError)?.status == 401 }

    /// Jira refused it for the app's used-up quota (see `Quota`).
    var isQuota: Bool { (self as? JiraError)?.quota == true }

    /// A read that failed for this raises no alert: the sidebar or a banner says it, or the app itself gave it up.
    var isQuiet: Bool { isOffline || isQuota || isCancelled }

    /// A transport failure, as opposed to something Jira answered.
    var isOffline: Bool {
        guard let e = self as? URLError else { return false }
        return [
            .timedOut, .notConnectedToInternet, .networkConnectionLost, .cannotConnectToHost, .cannotFindHost,
            .dnsLookupFailed, .secureConnectionFailed, .internationalRoamingOff,
        ].contains(e.code)
    }
}
