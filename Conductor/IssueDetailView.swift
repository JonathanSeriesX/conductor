import Quartz
import QuickLook
import SFGiant
import SwiftUI
import Synchronization
import UniformTypeIdentifiers

/// What the cached branch of `IssueDetailStore.load` puts in place for one issue.
struct PageSeed: Sendable, Equatable {
    let target: IssueTarget
    var issue: Issue
    let children: [Issue]
    let related: [String: Issue]
    let editMeta: EditMeta?
    let transitions: [Transition]
    let sprints: [Sprint]
    var moreFields: [MoreField] = []
}

/// The issue on a page, a field at a time: a view that reads `status` here is drawn again when the status changes and
/// by nothing else. Read off `IssueDetailStore.issue`, one value to SwiftUI, a watcher more drew the whole page again.
@MainActor @dynamicMemberLookup
final class ShownIssue {
    private protocol Taking { @MainActor func take(_ issue: Issue) }
    @Observable final class Field<Value: Equatable>: Taking {
        fileprivate(set) var value: Value
        @ObservationIgnored private let path: KeyPath<Issue, Value>
        init(_ path: KeyPath<Issue, Value>, of issue: Issue) { (self.path, value) = (path, issue[keyPath: path]) }
        func take(_ issue: Issue) { if value != issue[keyPath: path] { value = issue[keyPath: path] } }
    }
    private var fields: [PartialKeyPath<Issue>: any Taking] = [:]
    /// The last one there was: a part of the page can be asked once more after its issue is gone.
    private var issue: Issue?

    func take(_ new: Issue?) {
        guard let new else { return }
        issue = new
        for f in fields.values { f.take(new) }
    }

    subscript<Value: Equatable>(path: KeyPath<Issue, Value>) -> Value {
        if let f = fields[path] as? Field<Value> { return f.value }
        guard let issue else { preconditionFailure("a part of the page with no issue") }
        let f = Field(path, of: issue)
        fields[path] = f
        return f.value
    }
    subscript<Value: Equatable>(dynamicMember path: KeyPath<Issue.Fields, Value>) -> Value {
        self[(\Issue.fields).appending(path: path)]
    }
}

@MainActor @Observable
final class IssueDetailStore {
    /// For actions and loads. The page on screen reads `page`, or all of it is drawn again with every change.
    var issue: Issue? {
        didSet {
            page.take(issue)
            if hasIssue != (issue != nil) { hasIssue = issue != nil }
        }
    }
    @ObservationIgnored let page = ShownIssue()
    private(set) var hasIssue = false
    var transitions: [Transition] = []
    var editMeta: EditMeta?
    var sprints: [Sprint] = []
    var linkTypes: [LinkType] = []
    var children: [Issue] = []
    /// The filled custom fields the page has no row for (see `MoreFieldsCard`).
    var moreFields: [MoreField] = []
    var error: String? { didSet { if error != nil { errorTitle = nil } } }
    /// The title of `error`'s alert, where it has one of its own.
    private(set) var errorTitle: String?
    /// The field changes immediately. Keep toolbar work out of that frame and avoid flashing the spinner
    /// on a quick write. Overlapping writes share one wait and only the last one puts the arrow back.
    @ObservationIgnored private var progress: Task<Void, Never>?
    private(set) var showsWriteProgress = false
    @ObservationIgnored private var working = 0 {
        didSet {
            if working == 0 {
                progress?.cancel()
                progress = nil
                showsWriteProgress = false
            } else if oldValue == 0 {
                progress = Task { [weak self] in
                    try? await Task.sleep(for: .milliseconds(450))
                    guard !Task.isCancelled else { return }
                    self?.showsWriteProgress = true
                }
            }
        }
    }
    /// An attachment still coming down when its window closed is not shown.
    var previewURL: URL? { didSet { if paused, previewURL != nil { previewURL = nil } } }
    /// Jira answered 404, as it does for an issue deleted or moved, a key never used, and one this account can't see.
    var gone = false
    let fromDrafts: Bool
    var draftJump: DraftID?
    private(set) var draftUnavailable = false

    var priorities: [Priority] {
        editMeta?.fields["priority"]?.allowedValues?.compactMap(Priority.init(allowed:)) ?? []
    }

    func canEdit(_ field: String?) -> Bool { field.flatMap { editMeta?.fields[$0] } != nil }

    /// Types this issue can change to, from its edit screen. Empty when the type is not editable.
    var issueTypes: [IssueType] {
        editMeta?.fields["issuetype"]?.allowedValues?.compactMap { v in
            guard let o = v.object, let id = o["id"]?.string, let name = o["name"]?.string else { return nil }
            return IssueType(
                id: id, name: name, iconUrl: o["iconUrl"]?.string.flatMap(URL.init), subtask: o["subtask"]?.bool,
                hierarchyLevel: o["hierarchyLevel"]?.number.map { Int($0) })
        } ?? []
    }

    /// Every label on the site for the labels editor, fetched once a session (`memo(once:)`).
    var allLabels: [String] = []
    /// Full records of the subtasks, children, parent and linked issues, for what their refs lack (the assignee).
    var related: [String: Issue] = [:]

    /// Values editmeta offers for components or fix versions; archived versions are left out.
    func options(_ field: String) -> [NamedRef] {
        editMeta?.fields[field]?.allowedValues?.compactMap { v in
            guard let o = v.object, o["archived"] != .bool(true), let id = o["id"]?.string, let name = o["name"]?.string
            else { return nil }
            return NamedRef(id: id, name: name)
        } ?? []
    }

    /// The story points field on this issue's edit screen, out of the site's candidates.
    func pointsField(_ client: JiraClient?) -> String? { client?.pointsFields.first { editMeta?.fields[$0] != nil } }

    var isPartial: Bool { issue?.isPartial ?? true }

    /// The issue this store holds, and its account: one store serves the preview column across selections, and a
    /// search for a key lists that key once per site. By the key alone, QA-16 of another site was the same issue,
    /// so the page kept the first one and every click on the others did nothing.
    private(set) var key: String?
    private(set) var account: UUID?
    func holds(_ state: AccountState, _ key: String) -> Bool { self.key == key && account == state.id }
    /// The issue `issue` is, by the target it was loaded for. `key` moves on as soon as another issue is asked for,
    /// while this one stays on screen until the next page is in place: actions and writes check this, not `key`.
    private(set) var displayed: IssueTarget?
    /// The issue a full load is asking Jira for now: its window coming on screen need not ask again.
    @ObservationIgnored private(set) var asking: IssueTarget?
    /// The issue the last full load brought everything of; nil from the start of one to its end.
    @ObservationIgnored private var whole: IssueTarget?
    /// The requests for a whole issue that loads of this page have out. They outlive their load's task, so a window
    /// closed meanwhile still keeps the answer; the load of another issue stops them.
    @ObservationIgnored private var fetches: [(target: IssueTarget, task: Task<Issue, Error>)] = []
    private(set) var refreshing: IssueTarget?
    private(set) var manualRefreshes = 0
    /// Its window is closed, kept for the next issue: the page asks Jira for nothing (see `IssueWindows`).
    var paused = false
    /// When the last load was lost on the way, with nothing of the issue to show. Its site may answer all the rest.
    var lost: ContinuousClock.Instant?
    /// Counts the times the page's ages ("2 minutes ago") are written anew: as its window comes up or is come back to,
    /// and with every answer of Jira's, a changed issue or not.
    var shown = 0
    /// What the page's content is, to SwiftUI: a window opened on another issue draws its page anew, as a new window
    /// did. Moved over from the last issue's, some lines of its comments stood a pixel off.
    @ObservationIgnored var content = UUID()

    /// A store already holding the seed's page: `load` then goes straight to the network, as for an issue it shows.
    init(seed: PageSeed? = nil, fromDrafts: Bool = false) {
        self.fromDrafts = fromDrafts
        guard let seed else { return }
        show(seed)
        LaunchProbe.once("page.seeded")
        LaunchProbe.once("issue.shown")
    }

    private func show(_ seed: PageSeed) {
        key = seed.target.key
        account = seed.target.accountID
        issue = seed.issue
        displayed = seed.target
        editMeta = seed.editMeta
        transitions = seed.transitions
        children = seed.children
        sprints = seed.sprints
        related = seed.related
        moreFields = seed.moreFields
    }

    /// The pages shown last, in any window, the newest last. An issue come back to (a list left and returned to, ↑
    /// after ↓) is on screen as it was in the pass that asks for it: read from the disk again, it came a few frames
    /// after its list, the last issue still in the preview meanwhile. Jira's copy follows either way.
    private static var recent: [PageSeed] = []

    static func forget(account id: UUID) {
        recent.removeAll { $0.target.accountID == id }
        seeded.withLock { seeds in
            seeds.pages = seeds.pages.filter { $0.key.accountID != id }
            for target in seeds.waiting.keys where target.accountID == id {
                seeds.waiting.removeValue(forKey: target)?.leave()
            }
        }
        if lastPreviewed?.accountID == id { lastPreviewed = nil }
    }

    /// `target`'s page as it was shown last, under the edits still on their way.
    static func recentSeed(_ target: IssueTarget, writes: IssueWrites) -> PageSeed? {
        guard var seed = recent.last(where: { $0.target == target }) else { return nil }
        writes.overlay(&seed.issue)
        return seed
    }

    /// A page left before Jira's answer must show the settled values on return, even offline.
    static func patchRecent(_ target: IssueTarget, _ change: (inout Issue) -> Void) {
        guard let i = recent.firstIndex(where: { $0.target == target }) else { return }
        change(&recent[i].issue)
    }

    /// Keeps the page on screen for `recent`, once it is whole.
    private func remember() {
        guard let displayed, let issue, !isPartial else { return }
        Self.recent.removeAll { $0.target == displayed }
        Self.recent.append(
            PageSeed(
                target: displayed, issue: issue, children: children, related: related, editMeta: editMeta,
                transitions: transitions, sprints: sprints, moreFields: moreFields))
        if Self.recent.count > 20 { Self.recent.removeFirst() }
    }

    /// The issue the main window's preview shows, kept across launches: the next launch builds its page early.
    static var lastPreviewed: IssueTarget? {
        get {
            guard let raw = UserDefaults.conductor.string(forKey: "lastPreviewed"), let bar = raw.firstIndex(of: "|"),
                let id = UUID(uuidString: String(raw[..<bar]))
            else { return nil }
            return IssueTarget(accountID: id, key: String(raw[raw.index(after: bar)...]))
        }
        set {
            UserDefaults.conductor.set(newValue.map { "\($0.accountID.uuidString)|\($0.key)" }, forKey: "lastPreviewed")
        }
    }

    /// One handoff per restored window. A late read cannot replace a page already opened, and
    /// cached pages for windows the system did not reopen are released after launch.
    private nonisolated static let seeded = Mutex(
        (waiting: [IssueTarget: DispatchGroup](), pages: [IssueTarget: PageSeed]()))
    private nonisolated static func landed(_ target: IssueTarget, _ page: PageSeed?) {
        seeded.withLock {
            guard let group = $0.waiting.removeValue(forKey: target) else { return }
            $0.pages[target] = page
            group.leave()
        }
    }

    static func prepare(_ targets: Set<IssueTarget>) {
        guard !targets.isEmpty else { return }
        for target in targets {
            let group = DispatchGroup()
            group.enter()
            seeded.withLock { $0.waiting[target] = group }
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + 3) {
            for target in targets {
                landed(target, nil)
                seeded.withLock { $0.pages[target] = nil }
            }
        }
    }

    /// The account has no cached profile. No page will land until it connects.
    nonisolated static func skipSeed(_ targets: [IssueTarget]) {
        for target in targets { landed(target, nil) }
    }

    /// `target`'s page is still being read.
    static func isSeeding(_ target: IssueTarget) -> Bool { seeded.withLock { $0.waiting[target] != nil } }

    /// Waits for a page still being read: the window's first pass asks a few ms ahead of it at times, and drawn without,
    /// its first frame had none.
    static func takeSeed(_ target: IssueTarget, writes: IssueWrites) -> PageSeed? {
        _ = seeded.withLock { $0.waiting[target] }?.wait(timeout: .now() + 0.2)
        landed(target, nil)
        let page = seeded.withLock { $0.pages.removeValue(forKey: target) }
        guard var page, writes.version(target.key) == 0 else { return nil }
        writes.overlay(&page.issue)
        return page
    }

    nonisolated static func seed(_ targets: [IssueTarget], account: Account, cached c: CachedAccount) {
        // `AccountState.apply`'s peek: each row's first copy across the cached lists, in that dictionary's order.
        var peek: [String: Issue] = [:]
        for issues in c.lists.values { for i in issues where peek[i.key] == nil { peek[i.key] = i } }
        let workflows = DiskCache.load([String: EditMeta].self, account: account, name: "workflows-editmeta")
        var icons = Set<URL>()
        for target in targets where target.accountID == account.id {
            guard seeded.withLock({ $0.waiting[target] != nil }) else { continue }
            let key = target.key
            guard let issue = pick(DiskCache.load(account: account, name: "issue-\(key)"), peek[key]), issue.isComplete
            else {
                landed(target, nil)
                continue
            }
            let children: [Issue] = DiskCache.load(account: account, name: "children-\(key)") ?? []
            // As `known`: memory first, then each issue's own file.
            let keys = relatedKeys(of: issue, children: children)
            var related: [String: Issue] = [:]
            for k in keys { related[k] = peek[k] }
            for k in keys.filter({ related[$0] == nil }) {
                if let i = DiskCache.load(Issue.self, account: account, name: "issue-\(k)") { related[i.key] = i }
            }
            let workflow = AccountState.workflowKey(issue)
            let meta = workflows?[workflow]
            var sprints: [Sprint] = []
            if let project = issue.fields.project?.key, let field = c.sprintField, meta?.fields[field] != nil {
                sprints = DiskCache.load(account: account, name: "sprints-\(project)") ?? []
            }
            let page = PageSeed(
                target: target, issue: issue, children: children, related: related, editMeta: meta,
                transitions: c.transitions[workflow] ?? [], sprints: sprints,
                moreFields: DiskCache.load(account: account, name: "more-\(key)") ?? [])
            landed(target, page)
            icons.formUnion(AccountState.imageURLs([issue] + children + Array(related.values), projects: [], me: nil))
        }
        ImageCache.warm(icons, account: account)
    }

    /// Memory's copy when it is full, no less complete than the disk's and at least as new; else the disk's.
    private nonisolated static func pick(_ disk: Issue?, _ peek: Issue?) -> Issue? {
        if let p = peek, p.fields.comment != nil, p.isComplete || disk?.isComplete != true,
            (p.fields.updated ?? .distantPast) >= (disk?.fields.updated ?? .distantPast)
        {
            return p
        }
        return disk
    }

    /// Bring back a recent page in the same update as the selection. A miss leaves the
    /// previous page in place until the disk or Jira has the next one.
    @discardableResult
    fileprivate func preview(_ target: IssueTarget, writes: IssueWrites) -> Bool {
        remember()
        guard let seed = Self.recentSeed(target, writes: writes) else { return false }
        show(seed)
        (error, gone, allLabels) = (nil, false, [])
        return true
    }

    func load(_ state: AccountState, key: String, full: Bool = true, check: AccountState.IssueCheck? = nil) async {
        LaunchProbe.tick("detail.load")
        revision += 1
        let read = revision
        let version = state.writes.version(key)
        func current() -> Bool {
            !state.account.cacheAccess.isRemoved && holds(state, key) && revision == read
                && state.writes.version(key) == version && check?.current != false
        }
        let target = IssueTarget(accountID: state.id, key: key)
        // One stopped part-way can still bring an issue, without its epic or a name: `current` drops it, as any.
        for left in fetches where left.target != target { left.task.cancel() }
        fetches.removeAll { $0.target != target }
        /// Not for a check's own fetch, which every page that checks the issue waits for.
        func own(_ request: @escaping @Sendable () async throws -> Issue) -> Task<Issue, Error> {
            let task = Task { try await request() }
            fetches.append((target, task))
            return task
        }
        // The reload after a write drops the load under way: until a full one has finished, it brings the rest too.
        let full = full || whole != target
        if full { (asking, whole) = (target, nil) }
        defer { if revision == read { (asking, fetches) = (nil, []) } }
        let client = state.client
        var pending: Task<Issue, Error>?
        if !holds(state, key) || displayed != target, !preview(target, writes: state.writes) {
            self.key = key
            account = state.id
            // Another issue, not shown lately. Everything the page is built from is gathered first and put in place
            // in one step; until then the previous issue stays on screen. Shown piecemeal (the list row's copy, then
            // the disk's), each step pushed the cards around. Replies for an issue left meanwhile are dropped by the
            // key checks after each await.
            let account = state.account
            async let diskIssue: Issue? = DiskCache.loadAsync(account: account, name: "issue-\(key)")
            async let diskChildren: [Issue]? =
                full ? DiskCache.loadAsync(account: account, name: "children-\(key)") : nil
            async let diskMore: [MoreField]? = DiskCache.loadAsync(account: account, name: "more-\(key)")
            let (cached, kids, more) = await (diskIssue, diskChildren, diskMore)
            guard current() else { return }
            var next = Self.pick(cached, state.peek[key])
            if next == nil {
                // Never opened on this Mac: wait for the whole issue rather than show the row's copy and grow it
                // a moment later. Right once beats fast and shifting; past a second and a half, the row's copy.
                let fetch = own { try await client.issue(key) }
                pending = fetch
                next = await Self.first(of: fetch, within: .milliseconds(1500))
                guard current() else { return }
            } else if let n = next, !n.isComplete {
                // A prefetched copy carries Jira's first 20 comments: the rest first, so the thread shows whole
                // rather than growing under the reader. Offline or slow, the copy as it is after three seconds.
                let complete = own { try await client.completing(n) }
                next = await Self.first(of: complete, within: .seconds(3)) ?? n
                guard current() else { return }
            }
            let shown = next ?? state.row(key)
            // Assignees of subtasks, children and links from memory and disk, before any request.
            let seeds = await Self.known(Self.relatedKeys(of: shown, children: kids ?? []), state: state)
            guard current() else { return }
            // Its workflow's edit screen and transitions, not a copy per issue: edit screens run to hundreds of KB.
            let meta = shown.flatMap { state.editMetaByWorkflow[AccountState.workflowKey($0)] }
            var list: [Sprint] = []
            if full, let project = shown?.fields.project?.key,
                meta.map({ m in client.sprintField.map { m.fields[$0] != nil } ?? false }) ?? false
            {
                list = await state.cachedSprints(project: project)  // never Jira: the fresh list comes after
                guard current() else { return }
            }
            issue = shown.map { value in
                var value = value
                state.writes.overlay(&value)
                return value
            }
            displayed = IssueTarget(accountID: state.id, key: key)
            editMeta = meta
            transitions = shown.flatMap { state.transitionsByWorkflow[AccountState.workflowKey($0)] } ?? []
            children = kids ?? []
            moreFields = more ?? []
            sprints = list
            error = nil
            gone = false
            update(\.lost, nil)
            allLabels = []
            related = seeds
            LaunchProbe.once("issue.shown")
        }
        do {
            let i = pending ?? check?.issue ?? own { try await client.issue(key) }
            async let t = if let check { try await check.transitions.value } else { try await client.transitions(key) }
            async let m = if let check { try await check.editMeta.value } else { try await client.editMeta(key) }
            async let kids: [Issue]? =
                if let check {
                    try await check.children.value
                } else {
                    full ? try await client.children([key], written: state.writes.recent) : nil
                }
            async let types: [LinkType]? =
                if let check { await check.linkTypes.value } else { full ? await state.linkTypes() : nil }
            let fresh = try await i.value
            let moves = try? await t
            let meta = try? await m
            // Compared off the main thread (QA-101 has 250 comment trees, an edit screen runs to hundreds of KB) and
            // put in place in one step: Jira's copy lands a moment after the page shows, often mid-scroll, and the
            // page renders once for whatever changed.
            // The long parts that are the same stay the ones on screen, or each would be compared whole again here.
            let (old, oldMeta) = (issue, editMeta)
            let (sameIssue, sameMeta, merged) = await Task.detached(priority: .userInitiated) {
                var merged = fresh
                if let f = old?.fields {
                    if f.comment == fresh.fields.comment { merged.fields.comment = f.comment }
                    if f.description == fresh.fields.description { merged.fields.description = f.description }
                    if f.attachment == fresh.fields.attachment { merged.fields.attachment = f.attachment }
                    if f.worklog == fresh.fields.worklog { merged.fields.worklog = f.worklog }
                }
                return (old == fresh, meta == nil || meta == oldMeta, merged)
            }.value
            guard current() else { return }
            gone = false
            draftUnavailable = false
            state.writes.rebase(fresh)
            if state.peek[fresh.key] == nil { state.rememberRow(fresh.rowSized) }
            stamp = (target, JiraClient.Stamp(fresh))
            if !sameIssue {
                var next = merged
                state.writes.overlay(&next)
                issue = next
            }
            update(\.displayed, IssueTarget(accountID: state.id, key: key))  // a Refresh can land before the first load
            shown += 1
            LaunchProbe.once("issue.fresh")
            DiskCache.saveAsync(fresh, account: state.account, name: "issue-\(key)")
            Spotlight.index([fresh], account: state.account)
            if let moves {
                update(\.transitions, moves)
                state.learnTransitions(moves, of: fresh)
            }
            if let meta, !sameMeta { editMeta = meta }
            if full {
                if let list = try? await kids, current() {
                    update(\.children, list)
                    DiskCache.saveAsync(children, account: state.account, name: "children-\(key)")
                }
                let list = await types
                guard current() else { return }
                if let list { update(\.linkTypes, list) }
                prefetchRelated(state, check: check)
            }
            if current(), !state.writes.hasEdits(key) { remember() }  // as Jira has it now, for a preview that goes before its next issue
            if let meta { await state.learnEditMeta(meta, of: fresh) }
        } catch {
            guard current() else { return }
            if error is JiraClient.IssueNotFound {
                gone = true
                issue = nil
                Spotlight.remove(key, account: state.account)
                // Cloud says the same to a token it rejects: its copies go only when Jira still knows the account.
                Task {
                    guard (try? await client.myself()) != nil else { return }
                    Self.recent.removeAll { $0.target == target }
                    state.forgetRow(key)
                    for name in ["issue-\(key)", "children-\(key)"] {
                        DiskCache.removeAsync(account: state.account, name: name)
                    }
                }
                return
            }
            if fromDrafts, !error.isCancelled {
                draftUnavailable = true
                return
            }
            if !error.isCancelled { update(\.lost, issue == nil && error.isOffline ? .now : nil) }
            // Nobody is looking at a closed window's page, and its alert would bring the window back.
            if !paused, !error.isQuiet { self.error = error.localizedDescription }
            return
        }
        guard current() else { return }
        if full, canEdit(client.sprintField), let project = issue?.fields.project?.key {
            let list = await state.sprints(project: project)
            guard current() else { return }
            update(\.sprints, list)
        }
        // Once the page has all it draws, so nothing of it waits for these.
        if full {
            let list = if let check { try? await check.moreFields.value } else { try? await client.moreFields(key) }
            guard current() else { return }
            if let list, list != moreFields {
                moreFields = list
                DiskCache.saveAsync(list, account: state.account, name: "more-\(key)")
                if !state.writes.hasEdits(key) { remember() }
            }
        }
        if full, let project = issue?.fields.project?.key {
            state.warm("assignable-\(project)") { try await client.assignableUsers(project: project, query: "") }
        }
        if full, allLabels.isEmpty, canEdit("labels") {
            let (now, fresh) = await state.memoOnce("labels") { try await client.labels() }
            if let now, current() { update(\.allLabels, now) }
            if let list = await fresh.value, current() { update(\.allLabels, list) }
        }
        if full, current(), !Task.isCancelled { whole = target }
    }

    /// Jira's last answer for the page, by the fields a change made outside the app moves.
    @ObservationIgnored private var stamp: (target: IssueTarget, value: JiraClient.Stamp)?

    func refreshIssue(_ state: AccountState, key: String) async {
        let target = IssueTarget(accountID: state.id, key: key)
        guard !paused, holds(state, key), asking == nil, refreshing != target else { return }
        refreshing = target
        manualRefreshes += 1
        defer { if refreshing == target { refreshing = nil } }
        if displayed != target || isPartial || gone || stamp?.target != target || stamp?.value.fields.updated == nil {
            await load(state, key: key)
        } else {
            await check(state, key: key, children: true)
        }
    }

    /// Asks Jira whether the issue changed outside the app, and loads it again only then (CON-452): one small answer
    /// where a load is six requests, so a page can ask every minute and draws nothing when nothing changed.
    /// An epic’s children can change without moving the epic’s own stamp.
    func check(_ state: AccountState, key: String, children wanted: Bool) async {
        let target = IssueTarget(accountID: state.id, key: key)
        guard displayed == target, holds(state, key), asking == nil, !Task.isCancelled else { return }
        let read = revision
        let check = state.issueCheck(key)
        func current() -> Bool { revision == read && holds(state, key) && check.current }
        let now: JiraClient.Stamp
        do { now = try await check.stamp.value } catch {
            guard current() else { return }
            if (error as? JiraError)?.status == 404 {
                await load(state, key: key, check: check)
            } else if fromDrafts, let jira = error as? JiraError, [401, 403].contains(jira.status) {
                draftUnavailable = true
            } else if refreshing == target, !error.isQuiet {
                self.error = error.localizedDescription
            }
            return
        }
        guard current() else { return }
        guard let stamp, stamp.target == target, stamp.value == now else {
            return await load(state, key: key, check: check)
        }
        guard wanted, issue?.isEpic == true,
            let list = try? await check.children.value, current(), list != children
        else { return }
        children = list
        DiskCache.saveAsync(list, account: state.account, name: "children-\(key)")
        prefetchRelated(state, check: check)
        if !state.writes.hasEdits(key) { remember() }
    }

    /// Takes a change announced from elsewhere (a card moved on a board) before this page's own reload.
    func apply(_ c: Session.IssueChange) {
        guard let displayed, c.targets.contains(displayed), let change = c.change, var i = issue else { return }
        change(&i)
        update(\.issue, i)
    }

    /// Takes back a failed write's provisional `value`, while the page still shows that issue and the field still
    /// holds it: a later edit, or Jira's copy since, stays.
    func undo<T: Equatable>(_ field: WritableKeyPath<Issue.Fields, T>, _ value: T, to old: T, on target: IssueTarget) {
        guard displayed == target, issue?.fields[keyPath: field] == value else { return }
        issue?.fields[keyPath: field] = old
    }

    /// The task's value if it lands within `limit`, else nil (the task keeps running). Not a task group, which returns
    /// only once every child has: awaiting a task's value ignores cancellation, so the group waited for the task.
    nonisolated static func first<T: Sendable>(of task: Task<T, Error>, within limit: Duration) async -> T? {
        await withCheckedContinuation { c in
            let once = Mutex<CheckedContinuation<T?, Never>?>(c)
            let timer = Task {
                try? await Task.sleep(for: limit)
                once.withLock { $0.take() }?.resume(returning: nil)
            }
            Task {
                let value = try? await task.value
                once.withLock { $0.take() }?.resume(returning: value)
                timer.cancel()
            }
        }
    }

    /// Assigns only a real change: every write re-renders the page, and Jira's answer is usually what the disk had.
    private func update<T: Equatable>(_ path: ReferenceWritableKeyPath<IssueDetailStore, T>, _ value: T) {
        if self[keyPath: path] != value { self[keyPath: path] = value }
    }

    /// Full records for everything this page can open with a click: subtasks, children, the parent and linked
    /// issues. One batched request, skipping what is already on disk; of more than its 50, the rest on the next load.
    private func prefetchRelated(_ state: AccountState, check: AccountState.IssueCheck?) {
        let keys = Self.relatedKeys(of: issue, children: children)
        for k in keys where related[k] == nil { if let p = state.peek[k] { related[k] = p } }
        let missing = Set(keys.filter { state.prefetched[$0] == nil || state.peek[$0] == nil }.prefix(50))
        guard !missing.isEmpty else { return }
        guard let key else { return }
        Task { @MainActor in
            let issues = if let check { await check.details(missing) } else { await state.fetchDetails(Array(missing)) }
            guard holds(state, key), check?.current != false else { return }
            for i in issues { related[i.key] = i }
        }
    }

    /// The keys this page can open with a click.
    private nonisolated static func relatedKeys(of issue: Issue?, children: [Issue]) -> [String] {
        guard let issue else { return [] }
        var keys =
            (issue.fields.subtasks ?? []).map(\.key) + children.map(\.key)
            + (issue.fields.issuelinks ?? []).compactMap { $0.other?.key }
        if let p = issue.fields.parent?.key { keys.append(p) }
        return keys
    }

    /// What memory knows about `keys`, then each issue's own file (a Done subtask is in no open list but was
    /// prefetched once). The files are read and decoded off the main thread: a page with fifteen children held
    /// the main thread for every one of them on a step.
    private static func known(_ keys: [String], state: AccountState) async -> [String: Issue] {
        var found: [String: Issue] = [:]
        for k in keys { found[k] = state.peek[k] }
        let missing = keys.filter { found[$0] == nil }
        guard !missing.isEmpty else { return found }
        let account = state.account
        let disk = await Task.detached(priority: .userInitiated) {
            missing.compactMap { DiskCache.load(Issue.self, account: account, name: "issue-\($0)") }
        }.value
        for i in disk { found[i.key] = i }
        return found
    }

    /// Jira refused a write: said on the page, by the issue's key when it has moved on to another; its window closed
    /// meanwhile, on the window in front.
    func refused(_ target: IssueTarget, _ error: any Error, owner: Account.WriteOwner) {
        guard !owner.access.isRemoved else { return }
        OutgoingWrites.shared.refused([target.key], error, owner: owner)
        // Isolated, as Foundation isolates an argument in an Arabic string: a line that began with the key's Latin letters
        // ran left to right, the words of its Arabic reason out of order (CON-511).
        let named = "\u{2068}\(target.key)\u{2069} — \(error.localizedDescription)"
        let title = (error as? EditConflict)?.title
        if paused {
            IssueWindows.report(named, title: title)
        } else {
            self.error = displayed == target ? error.localizedDescription : named
            errorTitle = title
        }
    }

    /// Shows a staged edit on every copy of the issue at once, and takes it back where Jira refuses it. `send` starts
    /// the write and calls what it is given with the answer.
    func show(
        _ patch: @escaping IssueWrites.Patch, _ finish: @escaping (Bool) -> IssueWrites.Patch?,
        on target: IssueTarget, in session: Session,
        send: (@escaping @MainActor (Bool) -> Void) -> Task<Bool, Never>
    ) -> Task<Bool, Never> {
        if var issue {
            patch(&issue)
            self.issue = issue
        }
        session.announce([target], change: patch)
        return send { ok in
            guard let rollback = finish(ok) else { return }
            if self.displayed == target, var issue = self.issue {
                rollback(&issue)
                self.issue = issue
            }
            session.announce([target], change: rollback)
        }
    }

    /// Only the latest load can publish its reply. Writes across windows use the account’s version.
    @ObservationIgnored private var revision = 0
    @ObservationIgnored private var outstanding: [IssueTarget: Int] = [:]
    @ObservationIgnored private var changed: Set<IssueTarget> = []
    /// Files Jira has, of batches still going up: settled with the next refresh.
    @ObservationIgnored private var landed: [IssueTarget: [@MainActor (Bool) -> Void]] = [:]

    /// `more`: others of its batch follow, and the last of them refreshes for all.
    func perform(
        _ state: AccountState, key: String, ordered: Bool = true, more: Bool = false, saying: Speech? = .save,
        finish: @escaping @MainActor (Bool) -> Void = { _ in },
        refresh: @escaping @MainActor () -> Void,
        _ op: @escaping @Sendable (JiraClient) async throws -> Void
    ) -> Task<Bool, Never> {
        let target = IssueTarget(accountID: state.id, key: key)
        let client = state.client
        let id = displayed == target ? issue?.id : nil  // now: the page may show another issue when Jira answers
        working += 1
        if ordered { outstanding[target, default: 0] += 1 }
        let write: @MainActor () async -> Bool = {
            let ok: Bool
            do {
                try await op(client)
                // A new version drops the loads under way, and none would follow: staged for now, it shows over theirs.
                if more { self.landed[target, default: []].append(finish) } else { state.writes.committed(key, id: id) }
                self.changed.insert(target)
                saying?.confirmed(key)
                ok = true
            } catch {
                if !error.isCancelled { self.refused(target, error, owner: client.account.writeOwner) }
                ok = false
            }
            if !ok || !more { finish(ok) }
            self.working -= 1
            if ordered { self.outstanding[target, default: 1] -= 1 }
            if !more, self.outstanding[target, default: 0] == 0 {
                self.outstanding[target] = nil
                if let landed = self.landed.removeValue(forKey: target) {
                    state.writes.committed(key, id: id)
                    for finish in landed { finish(true) }
                }
                if self.changed.remove(target) != nil { refresh() }
            }
            return ok
        }
        return ordered
            ? state.writes.enqueue([key], write)
            : OutgoingWrites.shared.track([key], owner: client.account.writeOwner, write)
    }
}

/// The issue on a page and the opening of its window it belongs to.
private struct Shown: Equatable {
    let target: IssueTarget
    let store: ObjectIdentifier
}

/// Jira's copy of a text that a save found changed.
@MainActor private final class Clash {
    private(set) var current: ADFNode?

    func noting(_ save: @Sendable () async throws -> Void) async throws {
        do { try await save() } catch let conflict as EditConflict {
            current = conflict.current
            throw conflict
        }
    }
}

/// What the page's parts share of its state: the open editors and popovers, the folds. An object, so that a change is
/// followed by the parts that read it; as the page's own state it drew the whole page again.
@MainActor @Observable
private final class PageState {
    var summaryDraft: String?
    var descriptionDraft: String?
    var descriptionMentions: [String: String] = [:]
    /// The comment whose editor is open. An id, not the comment: the draft outlives the page's copy of the issue.
    var editingCommentID: String?
    var editDraft = ""
    var editMentions: [String: String] = [:]
    var descriptionEdit = EditSession()
    var commentEdit = EditSession()
    /// The thread whose reply composer is open, by its root: the parent the reply is posted under.
    var replyingTo: String?
    var replyRequest = 0
    var writingComment: IssueTarget?
    /// The drafts shown as previews, by thread root, for those typed in another window meanwhile.
    var previewed: [String: String] = [:]
    enum Editor { case summary, description, comment, reply }
    /// Open for a draft left there or a save Jira refused, and not touched by the reader in this showing: such an editor
    /// leaves the keyboard where it is, or the arrows stop on its issue and the letters land in the draft (CON-353). Nor
    /// is Escape, pressed in the list, its Cancel.
    var broughtBack: Set<Editor> = []
    var showAssign = false
    var showLabels = false
    var showLink = false
    var showLogWork = false
    /// A work log Jira refused: its form opens with it the next time.
    var refusedLog: (target: IssueTarget, entry: LogWorkView.Entry)?
    var showDueDate = false
    var showRemind = false
    var showParent = false
    var showWatchers = false
    var showStatus = false
    var showPriority = false
    var commentRequest = 0
    /// Folded cards and work-log groups, per issue, as this Mac remembers them.
    var folded: Set<String>
    init(account: UUID) { folded = Folds.load(account) }

    // Read by actions alone, never drawn. Here all the same: as the page's `@State`, a part's older copy of the page
    // answers with the value of its own last pass when the action runs inside an update.
    /// A failed summary save can reopen its draft while a different field or upload is busy.
    @ObservationIgnored var summarySession = 0
    /// What the editors opened with, so an untouched draft is never written back.
    @ObservationIgnored var descriptionOriginal = ""
    @ObservationIgnored var editOriginal = ""
    /// Where the click that started an edit landed, so the caret goes there and not to the end.
    @ObservationIgnored var editClick: NSPoint?
    /// The summary editor just opened and its caret still has to be placed.
    @ObservationIgnored var caretPending = false
    /// The store whose file Quick Look was last given.
    @ObservationIgnored weak var previewing: IssueDetailStore?
}

struct IssueDetailView: View {
    /// The page owns the toolbar and cards. Warming the wrapper alone misses their view type.
    nonisolated static func warmPage() { warmViewType(IssuePage.self) }

    let target: IssueTarget
    var open: (IssueTarget) -> Void
    /// Set by the window when there is an issue to go back to.
    var back: (() -> Void)? = nil
    /// In the main window's preview column rather than a window of its own.
    var embedded = false
    /// False while the window goes back along its trail: the title then slides the other way.
    var forward = true
    @Environment(\.jira) private var jira
    @State private var presenting: IssueTarget
    @State private var ui: PageState
    @State private var pageReveal = PageReveal()
    @State private var ownLoad = ""
    /// Its window's (see `IssueWindows`), else the page's own.
    private let given: IssueDetailStore?
    @State private var own: IssueDetailStore
    private var store: IssueDetailStore { given ?? own }

    init(
        target: IssueTarget, writes: IssueWrites, open: @escaping (IssueTarget) -> Void, back: (() -> Void)? = nil,
        embedded: Bool = false,
        forward: Bool = true, store: IssueDetailStore? = nil
    ) {
        self.target = target
        _presenting = State(initialValue: target)
        _ui = State(initialValue: PageState(account: target.accountID))
        self.open = open
        self.back = back
        self.embedded = embedded
        self.forward = forward
        // An issue restored at launch starts on the page built behind its account's decode, when it is ready; one
        // shown lately, on that page: left to `load`, the window was built and laid out empty first.
        given = store
        _own = State(
            initialValue: store
                ?? IssueDetailStore(
                    seed: IssueDetailStore.takeSeed(target, writes: writes)
                        ?? IssueDetailStore.recentSeed(target, writes: writes)))
    }

    var body: some View {
        // On a warm step the fields, their actions and the selected issue change in one pass.
        // Never carry the previous account's key into another account's environment.
        let current = embedded && presenting.accountID == target.accountID ? presenting : target
        IssuePage(
            target: current, open: open, back: back, embedded: embedded,
            forward: forward, store: store, ui: ui, pageReveal: pageReveal, ownLoad: $ownLoad,
            childSorts: AppStorage(wrappedValue: Data(), ChildSorts.key(current.accountID), store: .conductor)
        )
        .equatable()
        .onChange(of: target) { old, next in
            guard embedded else { return }
            pageReveal.keep()
            ownLoad = ""
            // A summary left open needs the old issue until commitSummary has staged it.
            if old.accountID == next.accountID, let jira, jira.id == next.accountID, ui.summaryDraft == nil,
                store.displayed != next
            {
                store.preview(next, writes: jira.writes)
            }
            presenting = next
        }
    }
}

private struct IssuePage: View, @MainActor Equatable {
    let target: IssueTarget
    let open: (IssueTarget) -> Void
    let back: (() -> Void)?
    let embedded: Bool
    let forward: Bool
    let store: IssueDetailStore
    @Bindable var ui: PageState
    @Environment(IssueListStore.self) private var list: IssueListStore?
    let pageReveal: PageReveal
    /// Skip the full reload when a write has already scheduled a lighter refresh.
    @Binding var ownLoad: String
    @Environment(Session.self) private var session
    @Environment(\.jira) private var jira
    @Environment(\.openWindow) private var openWindow
    private var key: String { target.key }

    static func == (a: Self, b: Self) -> Bool {
        a.target == b.target && a.embedded == b.embedded && a.store === b.store && a.ui === b.ui
    }

    /// Keys from subtasks, links and parents live in the same account as this issue.
    private func open(_ key: String) {
        let t = IssueTarget(accountID: target.accountID, key: key)
        // ⌘-click opens beside, as links do in a browser.
        if NSEvent.modifierFlags.contains(.command) { IssueWindows.open(t) } else { open(t) }
    }

    // Editing state
    /// Too near the bottom of the window for the labels editor to open below its row: see `LabelsSide`.
    @State private var labelsSide = LabelsSide()
    @Environment(\.interfaceScale) private var scale
    @State private var narrow = false
    @State private var isDropTargeted = false
    @FocusState private var summaryFocused: Bool
    @FocusState private var descriptionFocused: Bool
    /// The issue on screen, for the page's parts to read: the previous one stays until the next has loaded, and its
    /// folds go with it.
    private var shown: ShownIssue { store.page }
    private var shownKey: String { store.hasIssue ? shown[\.key] : key }
    /// The page shows this issue, not the previous one it keeps until this one's is in place: anything read off the
    /// page (a watch state, a transition, a description) is acted on only then.
    private var live: Bool { store.displayed == target }

    /// A part of the page: see `Part`.
    private func part<Also: Equatable, Content: View>(
        _ also: Also, @ViewBuilder _ content: @escaping @MainActor (IssuePage) -> Content
    ) -> some View {
        Part(page: self, state: jira, also: also, content: content)
    }
    private func part<Content: View>(
        @ViewBuilder _ content: @escaping @MainActor (IssuePage) -> Content
    ) -> some View { part(0, content) }

    private func fold(_ id: String) -> Binding<Bool> {
        Binding(
            get: { ui.folded.contains(id) },
            set: { on in
                // From the disk, not this window's copy: another window may have folded a card since this one opened,
                // and saving the copy undid that.
                guard jira?.id == target.accountID, jira?.account.cacheAccess.isRemoved == false else { return }
                var now = Folds.load(target.accountID)
                if on { now.insert(id) } else { now.remove(id) }
                withAnimation(Motion.animation(.smooth(duration: 0.25))) { ui.folded = now }
                Folds.save(now, for: target.accountID)
            })
    }
    /// Subtasks' and children's orders changed from the standard one, per issue: see `ChildSorts`.
    @AppStorage var childSorts: Data
    private var childSort: Binding<ListFilters.Sort> {
        Binding(
            get: { ChildSorts.decode(childSorts)[shownKey] ?? ChildSorts.standard },
            set: { s in
                guard jira?.id == target.accountID, jira?.account.cacheAccess.isRemoved == false else { return }
                var all = ChildSorts.decode(childSorts)
                all[shownKey] = s == ChildSorts.standard ? nil : s
                childSorts = (try? JSONEncoder().encode(all)) ?? Data()
            })
    }
    /// The thread's order, the same on every issue.
    @AppStorage("commentsNewestFirst", store: .conductor) private var newestFirst = true

    var body: some View {
        Group {
            let _ = LaunchProbe.tick(store.hasIssue ? "detail.body" : "detail.body.empty")
            // While another account loads, never give the previous page's media to the new client.
            if store.fromDrafts, store.shown == 0 {
                DelayedSpinner(size: .regular)
            } else if store.hasIssue, store.displayed?.accountID == target.accountID {
                content.id(store.content)
            } else if store.gone {
                ContentUnavailableView(
                    "Can't find \(key) in Jira", systemImage: "magnifyingglass",
                    description: Text(
                        "It may have been deleted or moved, the key may never have been used, or you may not have access to it."
                    ))
            } else if store.error == nil, live, let jira,
                store.lost != nil || Connectivity.shared.offlineHosts.contains(jira.host)
            {
                AccountConnection(account: jira.account, lost: store.lost != nil) {
                    store.lost = nil
                    if Connectivity.shared.offlineHosts.contains(jira.host) {
                        await session.retry(jira.account)
                    } else {
                        await store.load(jira, key: key)
                    }
                }
            } else if store.error == nil {
                DelayedSpinner(size: .regular)
            } else {
                ContentUnavailableView("Couldn't load \(key)", systemImage: "exclamationmark.triangle")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Backdrop())
        .navigationTitle(key)  // the Window menu and restoration; the toolbar draws its own
        .toolbar(removing: .title)
        // Not customizable: in the preview column this toolbar comes and goes with the selection, and SwiftUI
        // crashed applying saved customizations while it swapped with the empty column's in one pass.
        .toolbar { toolbar }
        .background(part { Color.clear.focusedSceneValue(\.issueActions, $0.actions) })
        .onCopyCommand { keyItems([key]) }
        .background(PageLoader(target: target, store: store, ownLoad: $ownLoad))
        // The same view serves one issue after another (a fresh view would take the toolbar with it for a frame).
        // So does an issue window, closed and opened on another: what was open or typed there went with it, unsaved.
        .onChange(of: Shown(target: target, store: ObjectIdentifier(store))) { old, new in
            if old.store == new.store {
                // A title Jira refused, passed by untouched, is not sent again: its draft still has it.
                if !ui.broughtBack.contains(.summary) { commitSummary(of: old.target) }
            } else {
                pageReveal.open(at: nil)
                ownLoad = ""
            }
            if old.store != new.store || old.target.accountID != new.target.accountID {
                ui.folded = Folds.load(new.target.accountID)
            }
            ui.summarySession += 1
            ui.summaryDraft = nil
            ui.caretPending = false
            Composer.handOverTyping()
            ui.replyingTo = nil
            ui.replyRequest = 0
            ui.writingComment = nil
            ui.commentRequest = 0
            for show in [
                $ui.showAssign, $ui.showLabels, $ui.showLink, $ui.showLogWork, $ui.showDueDate, $ui.showRemind,
                $ui.showParent,
                $ui.showWatchers, $ui.showStatus, $ui.showPriority,
            ] { show.wrappedValue = false }
            unstash()
        }
        // The open editors and their text are the issue's, kept on disk: back from another issue, or after a
        // relaunch, they are as they were. Every change goes straight to the store; the switch only reads it.
        .onAppear(perform: { unstash() })
        .onReceive(Drafts.shared.changes.throttle(for: .milliseconds(250), scheduler: RunLoop.main, latest: true)) {
            let now = previewed
            if ui.previewed != now { ui.previewed = now }
        }
        .background(
            part { page in
                Color.clear
                    .onChange(of: page.ui.descriptionDraft) { page.stash() }
                    .onChange(of: page.ui.editDraft) { page.stash() }
                    .onChange(of: page.ui.editingCommentID) { page.stash() }
                    .onChange(of: page.ui.descriptionDraft == nil ? nil : page.store.issue?.fields.description) {
                        page.checkConflicts()
                    }
                    .onChange(of: page.editedComment) { page.checkConflicts() }
            }
        )
        .errorAlert(Bindable(store).error, title: store.errorTitle)
        // As it closes, Quick Look clears the file through the first binding it was given, and an issue window gets a
        // new store for each opening: bound to that, the file stayed set and did not open again (CON-507).
        .quickLookPreview(Binding(get: { store.previewURL }, set: { ui.previewing?.previewURL = $0 }))
        .dropDestination(for: URL.self) { urls, _ in
            upload(urls: urls)
            return true
        } isTargeted: {
            isDropTargeted = $0
        }
        .overlay {
            if isDropTargeted {
                ContentUnavailableView("Drop to attach", systemImage: "paperclip")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(.ultraThinMaterial)
                    .transition(.opacity)
            }
        }
        .animation(.easeOut(duration: 0.15), value: isDropTargeted)
        .onPasteCommand(of: [.fileURL, .png, .tiff, .image]) { _ in pasteAttachment() }
        // onPasteCommand needs the focus; this takes ⌘V with files or an image while no text view has it.
        .background(
            WindowEventMonitor(mask: .keyDown) { e in
                guard e.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
                    e.charactersIgnoringModifiers == "v", !(e.window?.firstResponder is NSTextView),
                    store.issue != nil,
                    NSPasteboard.general.canReadObject(
                        forClasses: [NSURL.self, NSImage.self], options: [.urlReadingFileURLsOnly: true])
                else { return e }
                pasteAttachment()
                return nil
            }
        )
    }

    /// "• M to add": the key the current scheme binds to `action`, worded by `phrase`, for a caption; nil when none.
    private func hint(_ action: IssueActions.Action, _ phrase: (String) -> String) -> String? {
        Shortcuts.hint(for: action).map { "• " + phrase($0) }
    }

    private var previewed: [String: String] {
        guard let draft = Drafts.shared.issues[target] else { return [:] }
        var texts = draft.replies?.mapValues(\.text) ?? [:]
        if let open = ui.replyingTo { texts[open] = nil }
        if ui.writingComment != target { texts[""] = draft.comment }
        return texts
    }

    private func stash() {
        guard jira?.account.cacheAccess.isRemoved == false else { return }
        Drafts.shared.update(target) {
            $0.description = ui.descriptionDraft
            $0.descriptionMentions = ui.descriptionMentions
            $0.descriptionOriginal = ui.descriptionOriginal
            $0.descriptionBase = ui.descriptionDraft == nil ? nil : ui.descriptionEdit.base
            $0.editingComment = ui.editingCommentID
            $0.edit = ui.editDraft
            $0.editMentions = ui.editMentions
            $0.editOriginal = ui.editOriginal
            $0.editBase = ui.editingCommentID == nil ? nil : ui.commentEdit.base
        }
    }

    /// Jira's copy of what the open editors edit, as the page has it now.
    private var editedComment: ADFNode? {
        ui.editingCommentID.flatMap { id in store.issue?.thread?.first { $0.id == id }?.body }
    }

    private func checkConflicts() {
        if let draft = ui.descriptionDraft, let issue = store.issue {
            ui.descriptionEdit.check(draft, mentions: ui.descriptionMentions, with: issue.fields.description)
        }
        if let now = editedComment { ui.commentEdit.check(ui.editDraft, mentions: ui.editMentions, with: now) }
    }

    /// `refused`: a save of this showing came back, and an editor the reader has open meanwhile stays theirs.
    private func unstash(refused: Bool = false) {
        let d = Drafts.shared[target]
        if d.description != nil, !refused || ui.descriptionDraft == nil { ui.broughtBack.insert(.description) }
        if d.editingComment != nil, !refused || ui.editingCommentID == nil { ui.broughtBack.insert(.comment) }
        ui.descriptionDraft = d.description
        ui.descriptionMentions = d.descriptionMentions
        ui.descriptionOriginal = d.descriptionOriginal
        ui.descriptionEdit = EditSession(base: d.descriptionBase)
        ui.editingCommentID = d.editingComment
        ui.editDraft = d.edit
        ui.editMentions = d.editMentions
        ui.editOriginal = d.editOriginal
        ui.commentEdit = EditSession(base: d.editBase)
        checkConflicts()
        if let summary = d.summary {
            ui.summaryDraft = summary
            ui.broughtBack.insert(.summary)
        }
    }

    // MARK: Layout

    private var requestedDraft: IssueDraft.Mark? {
        guard store.draftJump != nil || embedded && list?.draftRequest == target,
            let mark = Drafts.shared.marks[target]
        else { return nil }
        if case .message(let destination, let root) = store.draftJump, destination == target {
            guard live, !store.fromDrafts || store.shown > 0, let issue = store.issue,
                issue.fields.softArchived?.isArchived != true, ui.editingCommentID == nil
            else { return nil }
            if let root {
                guard mark.replies.contains(root),
                    issue.hasAllComments || issue.thread?.contains(where: { $0.id == root }) == true
                else { return nil }
                return .init(comment: false, replies: [root])
            }
            return mark.comment ? .init(comment: true, replies: []) : nil
        }
        guard embedded, list?.draftRequest == target, live, let issue = store.issue else { return nil }
        // An older parent can arrive in a later page. Don't focus the wrong editor while loading.
        if !mark.comment, !issue.hasAllComments, !(issue.thread ?? []).contains(where: { mark.replies.contains($0.id) })
        {
            return nil
        }
        return mark
    }

    private var content: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    part(summaryFocused) { $0.header }
                    GlassGroup(spacing: 16) {
                        if embedded {
                            // The preview column is narrow: the fields go under the body, the first four above the comments.
                            cards
                            keyFields
                            commentsCard
                            metadata { fields }
                            part { $0.moreFields(columns: 2) }
                        } else {
                            // Keep the editors and their selections alive when the second column moves below.
                            let stacked = scale > 1 && narrow
                            let columns =
                                stacked
                                ? AnyLayout(VStackLayout(alignment: .leading, spacing: 16))
                                : AnyLayout(HStackLayout(alignment: .top, spacing: 16))
                            columns {
                                VStack(alignment: .leading, spacing: 16) {
                                    cards
                                    if stacked { keyFields }
                                    commentsCard
                                }
                                VStack(alignment: .leading, spacing: 16) {
                                    if stacked {
                                        metadata { fields }
                                        part { $0.moreFields(columns: 2) }
                                    } else {
                                        GlassCard {
                                            VStack(alignment: .leading, spacing: 14) {
                                                part { $0.statusField }
                                                part { $0.priorityField }
                                                part { $0.assigneeField }
                                                part { $0.reporterField }
                                                fields
                                            }
                                            .font(.callout)
                                        }
                                        part { $0.moreFields(columns: 1) }
                                    }
                                }
                                .frame(width: stacked ? nil : 250)
                                // One stop of its own: VoiceOver walks a page by position, and went from the body to a
                                // field and back at every line the two columns share.
                                .accessibilityElement(children: .contain)
                                .accessibilityLabel("Details")
                                .accessibilitySortPriority(1)
                            }
                            // Keep both columns in one SwiftUI container so VoiceOver follows the sort priorities.
                            // The scroll view itself orders them by position, putting Details among the lower cards.
                            .accessibilityElement(children: .contain)
                        }
                    }
                }
                .padding(.horizontal, 20).padding(.bottom, 20)
                // The preview's crumb sits on the line of the list's chips. A window's title sits 20 pt under the
                // toolbar's buttons, which end 8 pt above the toolbar's edge: as far as the page sits in from the sides.
                .padding(.top, embedded ? 10 : 12)
                .coordinateSpace(.named(PageReveal.space))
                .background(
                    PageKeys(
                        standalone: !embedded, reveal: pageReveal, shown: store.displayed,
                        refresh: { perform(.refresh) }))
            }
            // SwiftUI can scroll a second time after the thread has restored the row: in the preview, and in a window once
            // the page has a lazy stack (the child issues).
            .transaction { $0.scrollContentOffsetAdjustmentBehavior = .disabled }
            // The toolbar has no background, so blur what scrolls under it instead of letting buttons sit on text.
            .modifier(ScrolledWatch(on: embedded))
            .onGeometryChange(for: Bool.self) {
                $0.size.width < 660
            } action: {
                narrow = $0
            }
            // When the next issue is on screen, not when it was asked for: the previous one stays until then. By
            // its id too: the same key on another site is another issue.
            // From the first issue on: a preview that was empty meanwhile comes back on a new page.
            .onChange(of: store.displayed, initial: true) {
                pageReveal.open(at: embedded ? Returning.take(store.displayed) : nil)
            }
            .task(id: requestedDraft) {
                guard let request = requestedDraft else { return }
                let thread = fold("\(key)|comments")
                if thread.wrappedValue {
                    thread.wrappedValue = false
                    try? await Task.sleep(for: .milliseconds(300))
                }
                guard !Task.isCancelled, live, requestedDraft == request else { return }
                if store.draftJump != nil {
                    store.draftJump = nil
                    if request.comment, ui.replyingTo != nil { cancelReply() }
                    if !request.comment { ui.writingComment = nil }
                } else {
                    list?.draftRequest = nil
                }
                if request.comment && request.count == 1 {
                    perform(.comment)
                } else if request.comment || !request.missingParents(in: shown.comment).isEmpty {
                    reveal(.composer, .middle) {}
                } else if request.count == 1, let root = request.replies.first, ui.editingCommentID == nil {
                    beginReply(root)
                } else {
                    ui.replyRequest += 1
                }
            }
            #if DEBUG
                .task {
                    guard ProcessInfo.processInfo.environment["CONDUCTOR_SCROLL"] == "comments" else { return }
                    try? await Task.sleep(for: .seconds(1))
                    proxy.scrollTo("comments", anchor: .top)
                }
            #endif
        }
    }

    /// Everything between the description and the comments.
    @ViewBuilder private var cards: some View {
        part(descriptionFocused) { $0.descriptionCard.pageTarget(PageTarget.description, in: $0.pageReveal) }
            .accessibilitySortPriority(embedded ? 0 : 2)
        part { $0.attachmentsCard }
        part(childSorts) { $0.subtasksCard }
        part(childSorts) { $0.childrenCard }
        part { $0.linksCard }
        part { $0.worklogCard }
    }

    @ViewBuilder private var attachmentsCard: some View {
        if let atts = shown.attachment, !atts.isEmpty {
            GlassCard(title: "Attachments", hint: hint(.attach) { String(localized: "\($0) to add") }) {
                attachments(atts)
            }
        }
    }

    @ViewBuilder private var subtasksCard: some View {
        if let subs = shown.subtasks, !subs.isEmpty {
            // No Key: a subtask is always in its parent's project, so its key runs with its creation date.
            GlassCard(
                title: "Subtasks", detail: "• " + String(localized: "\(subs.count) tasks"),
                accessory: subs.count > 1 ? sortMenu(ListFilters.Sort.Field.allCases.filter { $0 != .key }) : nil,
                hint: hint(.subtask) { String(localized: "\($0) to add") },
                collapsed: fold("\(shownKey)|subtasks")
            ) { refs(ordered(subs)) }
        }
    }

    @ViewBuilder private var childrenCard: some View {
        if !store.children.isEmpty {
            // Key stays: an epic's children may come from other projects.
            let sort = childSort.wrappedValue
            GlassCard(
                title: "Child Issues", detail: "• " + String(localized: "\(store.children.count) issues"),
                accessory: store.children.count > 1 ? sortMenu(ListFilters.Sort.Field.allCases) : nil,
                hint: shown[\.isEpic] ? hint(.subtask) { String(localized: "\($0) to add") } : nil,
                collapsed: fold("\(shownKey)|children")
            ) {
                children(sort.ordered(store.children, by: sort.compare))
            }
        }
    }

    @ViewBuilder private var linksCard: some View {
        if let links = shown.issuelinks, !links.isEmpty {
            GlassCard(
                title: "Linked Issues", detail: "• " + String(localized: "\(links.count) issues"),
                hint: hint(.link) { String(localized: "\($0) to add") },
                collapsed: fold("\(shownKey)|links")
            ) { linksList(links) }
        }
    }

    /// Always there and never folded: who spent how long matters, and it is rarely more than a few lines, as each
    /// person's entries are folded under their total.
    private var worklogCard: some View {
        let logs = shown.worklog?.worklogs ?? []
        return GlassCard(
            title: "Work Log", detail: worklogTotals(logs),
            hint: hint(.logWork) { String(localized: "\($0) to log") },
            empty: logs.isEmpty && !shown[\.isPartial] ? "No work logged" : nil
        ) {
            if shown[\.isPartial] { DelayedSpinner() } else { worklogs(logs) }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            // A window carries it in its toolbar.
            if embedded { Crumb(issue: shown[\.heading], key: key, open: open, ticket: false) }
            if ui.summaryDraft != nil {
                // The field takes the title's place exactly: the padding inside the background equals the negative
                // padding outside it, so the text does not move. The title's text sizes the header, not the field: a
                // field stands a point taller than its text, and everything below dropped a point while it was open.
                // Unfocused, the field leaves out its last line when SwiftUI rounds its height a fraction of a point
                // under the text's, so until it has the keyboard the text shows through; clicks go to the field.
                Text(ui.summaryDraft ?? "")
                    .font(.system(.largeTitle, design: .rounded, weight: .semibold))
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .opacity(summaryFocused ? 0 : 1)
                    // The field, not to be seen yet, takes no click.
                    .contentShape(.rect)
                    .onTapGesture {
                        ui.editClick = NSEvent.mouseLocation
                        ui.caretPending = true
                        refocus($summaryFocused)
                    }
                    .overlay(alignment: .topLeading) {
                        namedField("Summary", text: Binding($ui.summaryDraft, or: ""), axis: .vertical)
                            .font(.system(.largeTitle, design: .rounded, weight: .semibold))
                            .textFieldStyle(.plain)
                            .lineLimit(1...)
                            .focused($summaryFocused)
                            // Leaving the field for anything else on the page saves it, as a blurred field does on
                            // the web: left open without the keyboard, it sat there frozen. A popover opening reports
                            // the field unfocused while it still has the keyboard, so the save waits a turn and looks
                            // again; an app switch keeps the focus and saves nothing.
                            .onChange(of: summaryFocused) { _, focused in
                                guard !focused else {
                                    // The page's from here on: saved, dropped, or refused into the draft again.
                                    if ui.broughtBack.remove(.summary) != nil {
                                        Drafts.shared.update(target) { $0.summary = nil }
                                    }
                                    return
                                }
                                let shown = store.displayed
                                DispatchQueue.main.async {
                                    let fr = NSApp.keyWindow?.firstResponder as? NSTextView
                                    let stillHere = fr?.isFieldEditor == true && !(fr?.delegate is NSSearchField)
                                    guard ui.summaryDraft != nil, !summaryFocused, !stillHere, store.displayed == shown,
                                        NSApp.isActive
                                    else { return }
                                    saveSummary(blurred: true)
                                }
                            }
                            .onSubmit { saveSummary() }
                            .onExitCommand {
                                ui.summaryDraft = nil
                                NSApp.keyWindow?.focusList()
                            }
                            .opacity(summaryFocused ? 1 : 0)
                    }
                    .padding(.horizontal, 8).padding(.vertical, 4)
                    .background(.quaternary.opacity(0.4), in: .rect(cornerRadius: 10))
                    .padding(.horizontal, -8).padding(.vertical, -4)
                    .help("↩ to save · esc to cancel")
                    .focusSoon($summaryFocused, if: !ui.broughtBack.contains(.summary))
                    .onReceive(NotificationCenter.default.publisher(for: NSTextView.didChangeSelectionNotification)) {
                        placeCaret(in: $0.object as? NSTextView)
                        alignSummaryEditor($0.object as? NSTextView)
                    }
                let length = ui.summaryDraft?.trimmingCharacters(in: .whitespacesAndNewlines).utf16.count ?? 0
                if length > 255 {
                    Text("A summary can be 255 characters at most; this one is \(length).")
                        .font(.callout).foregroundStyle(.red)
                }
            } else {
                // A press edits, as a click does on the web, the caret under it; held and dragged, it goes on in the
                // editor as a selection (see `placeCaret`), so a part of the title can be selected and copied. A
                // right-click is the issue's menu. Not selectable text, whose menu (Cut, Paste, Font…) treated the
                // title as a writing field.
                Text(shown.summary)
                    .font(.system(.largeTitle, design: .rounded, weight: .semibold))
                    .contentShape(.rect)
                    .gesture(
                        DragGesture(minimumDistance: 0).onChanged { _ in
                            guard ui.summaryDraft == nil, store.canEdit("summary"), live else { return }
                            ui.editClick = NSEvent.mouseLocation
                            ui.caretPending = true
                            ui.summarySession += 1
                            ui.broughtBack.remove(.summary)
                            ui.summaryDraft = store.issue?.fields.summary
                        }
                    )
                    // The press VoiceOver makes, which the tap this replaced answered.
                    .accessibilityAction { perform(.editSummary) }
                    .contextMenu {
                        part { page in
                            if let jira = page.jira, let issue = page.store.issue {
                                IssueMenu(issues: [issue], state: jira) { op in
                                    page.run(saying: nil) { _ in try await op() }  // the menu says it itself
                                }
                            }
                        }
                    }
            }
        }
        .pageTarget(PageTarget.summary, in: pageReveal)
    }

    private var descriptionCard: some View {
        GlassCard(title: "Description", hint: hint(.editDescription) { String(localized: "\($0) to edit") }) {
            if ui.descriptionDraft != nil {
                Composer(
                    text: Binding($ui.descriptionDraft, or: ""), mentions: $ui.descriptionMentions,
                    placeholder: "Description", minHeight: 140, maxHeight: 420, uploadImage: uploadPasted,
                    focus: $descriptionFocused,
                    actions: AnyView(
                        HStack(spacing: 10) {
                            Button("Cancel") { cancelDescriptionEdit() }.glassButton()
                                .keyboardShortcut(descriptionFocused ? .cancelAction : nil)
                            // ⌘↩ belongs to whichever editor has focus; the comment box has the same shortcut.
                            Button("Save") { saveDescription() }.glassButton(prominent: true)
                                .keyboardShortcut(
                                    descriptionFocused ? KeyboardShortcut(.return, modifiers: .command) : nil)
                        }),
                    keep: { draft in
                        Drafts.shared.keep(target) { if $0.description != nil { $0.description = draft } }
                    }
                )
                .id(target)
                .focusSoon($descriptionFocused, if: !ui.broughtBack.contains(.description))
                .onChange(of: descriptionFocused) { _, focused in if focused { ui.broughtBack.remove(.description) } }
                if ui.descriptionEdit.isConflict, let web = jira?.client.browseURL(key) {
                    LossyNote(
                        text:
                            "This part was changed in Jira while you were editing it. Your text is still in the editor: saving it again replaces that part of Jira's version.",
                        url: web, link: "See Jira's version…")
                }
                if ui.descriptionEdit.lossy != nil, let web = jira?.client.browseURL(key) {
                    LossyNote(
                        text:
                            "This description has images, panels or other content the editor can't keep. Saving replaces them with the text shown here; Cancel leaves the description as it is.",
                        url: web, onOpen: cancelDescriptionEdit)
                }
            } else if let d = shown.description, !(d.content ?? []).isEmpty {
                let flip: ((String) -> Void)? = store.canEdit("description") ? { toggleTask($0) } : nil
                DescriptionText(
                    node: d, attachments: shown.attachment ?? [], loadImage: loadImage, onPreview: preview,
                    client: jira?.client, toggleTask: flip, target: store.displayed
                )
                .padding(.horizontal, -TextLayout.pad)  // the view's gutter for code pills, outside the card's text
                .frame(maxWidth: .infinity, alignment: .leading)
            } else if shown[\.isPartial] {
                DelayedSpinner()
            } else if store.canEdit("description") {
                Text("Add a description…").foregroundStyle(.tertiary)
                    .frame(maxWidth: .infinity, alignment: .leading).contentShape(.rect)
                    .onTapGesture(perform: beginDescriptionEdit)
                    .accessibilityAddTraits(.isButton).accessibilityAction(.default, beginDescriptionEdit)
            } else {
                Text("No description").foregroundStyle(.tertiary)
            }
            // Labels close the description, as tags close a post. A click edits them. Shown while the edit screen is
            // still unknown, as Due is: for a type and status not seen before, the row arrived a moment late.
            let labels = shown.labels ?? []
            if !labels.isEmpty || store.canEdit("labels") || store.editMeta == nil {
                // Read so the page renders as the editor opens, and takes the side the row is on then.
                let _ = ui.showLabels
                Button {
                    ui.showLabels = true
                } label: {
                    if labels.isEmpty {
                        Label(
                            Shortcuts.hint(for: .editLabels).map { String(localized: "\($0) to add labels…") }
                                ?? String(localized: "Add labels…"), systemImage: "tag"
                        )
                        .foregroundStyle(.tertiary)
                    } else {
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Image(systemName: "tag").foregroundStyle(.tertiary)
                            Wrap {
                                ForEach(labels, id: \.self) { Chip(text: $0) }
                                if let h = hint(.editLabels, { String(localized: "\($0) to edit labels") }) {
                                    Text(h).keyHint(.caption).padding(.vertical, 3)  // the chip's, so the lines of text meet
                                }
                            }
                        }
                    }
                }
                .buttonStyle(.plain)
                .disabled(!store.canEdit("labels"))
                .pageTarget(PageTarget.labels, in: pageReveal)
                // Above the row when the whole editor (field, six matches, Save) would run past the bottom of the
                // window: opened below, it jumps up as the matches appear.
                .onGeometryChange(for: Bool.self) { p in
                    (p.bounds(of: .scrollView)?.maxY ?? .infinity) - p.size.height < 360
                } action: {
                    labelsSide.low = $0
                }
                .popover(isPresented: $ui.showLabels, arrowEdge: labelsSide.low ? .top : .bottom) {
                    LabelsEditor(labels: labels, suggestions: store.allLabels) { new in
                        ui.showLabels = false
                        // Sorted, as Jira sends them back: the chips stay put when its copy lands.
                        optimistic(\.labels, new.sorted()) {
                            try await $0.editIssue(key, fields: ["labels": .array(new.map(JSONValue.string))])
                        }
                    }
                }
            }
        }
        // The History tab, in a window of its own; grey and small, as the bin icons are. A window has it in its
        // toolbar instead.
        .overlay(alignment: .topTrailing) {
            if embedded {
                Button {
                    perform(.history)
                } label: {
                    Label("Activity History", systemImage: "clock.arrow.circlepath").labelStyle(.iconOnly)
                }
                .buttonStyle(.plain).foregroundStyle(.tertiary).help("Activity history (⌥⌘Y)").padding(18)
            }
        }
    }

    private var keyFields: some View {
        metadata {
            part { $0.statusField }
            part { $0.assigneeField }
            part { $0.priorityField }
            part { $0.reporterField }
        }
        .pageTarget(PageTarget.fields, in: pageReveal)
    }

    /// Two columns whatever the width: one would leave half the card empty, three would squeeze the values.
    private func metadata<V: View>(@ViewBuilder _ fields: () -> V) -> some View {
        GlassCard {
            LazyVGrid(
                columns: Array(repeating: GridItem(.flexible(), alignment: .topLeading), count: 2),
                alignment: .leading, spacing: 14
            ) { fields() }
            .font(.callout)
        }
    }

    @ViewBuilder private func moreFields(columns: Int) -> some View {
        if !store.moreFields.isEmpty {
            MoreFieldsCard(fields: store.moreFields, columns: columns) { doc in
                DescriptionText(
                    node: doc, attachments: shown.attachment ?? [], loadImage: loadImage, onPreview: preview,
                    client: jira?.client, toggleTask: nil
                )
                .padding(.horizontal, -TextLayout.pad)
            }
        }
    }

    /// The four values a reader wants first, above the comments.
    private var statusField: some View {
        field("Status", hint: hint(.changeStatus) { String(localized: "\($0) to change") }) {
            Menu {
                ForEach(store.transitions) { t in
                    Toggle(
                        isOn: Binding(
                            get: { t.to.id == shown.status.id },
                            set: { on in if on { transition(t.id) } })
                    ) { Text(t.name) }
                }
            } label: {
                StatusPill(status: shown.status, completion: jira?.writes.closing[key])
            }
            .menuStyle(.button).buttonStyle(.plain).fixedSize()
            .disabled(store.transitions.isEmpty)
            .editable(!store.transitions.isEmpty)
            .pageTarget(PageTarget.status, in: pageReveal)
            // The keyboard's way in (Linear's S): a menu cannot be opened from code, a popover can.
            .popover(isPresented: $ui.showStatus, arrowEdge: embedded ? .bottom : .leading) {
                PickList(items: store.transitions.map { ($0.id, $0.name, $0.to.id == shown.status.id) }) { id in
                    ui.showStatus = false
                    transition(id)
                }
            }
        }
    }

    /// Shown at once, as a status is: Jira's answer took three round trips to show it.
    private func setPriority(_ p: Priority) {
        optimistic(\.priority, p) { try await $0.editIssue(key, fields: ["priority": .object(["id": .string(p.id)])]) }
    }

    private var priorityField: some View {
        field("Priority", hint: hint(.changePriority) { String(localized: "\($0) to change") }) {
            if store.canEdit("priority"), !store.priorities.isEmpty {
                Menu {
                    ForEach(store.priorities, id: \.id) { p in
                        Button(p.name) { setPriority(p) }
                    }
                } label: {
                    priorityLabel(shown.priority)
                }
                .menuStyle(.button).buttonStyle(.plain).fixedSize()
                .editable()
                .pageTarget(PageTarget.priority, in: pageReveal)
                .popover(isPresented: $ui.showPriority, arrowEdge: embedded ? .bottom : .leading) {
                    PickList(items: store.priorities.map { ($0.id, $0.name, $0.id == shown.priority?.id) }) {
                        id in
                        ui.showPriority = false
                        if let p = store.priorities.first(where: { $0.id == id }) { setPriority(p) }
                    }
                }
            } else {
                priorityLabel(shown.priority)
            }
        }
    }

    @ViewBuilder private var assigneeField: some View {
        // I sets me on someone else's issue and unassigns my own.
        let mine = IssueActions.isMine(assignee: shown.assignee?.accountId, me: jira?.me?.accountId)
        field(
            "Assignee",
            hint: hint(.assign) { a in
                guard let i = Shortcuts.hint(for: .assignToMe) else { return String(localized: "\(a) to assign to…") }
                return mine
                    ? String(localized: "\(i) to unassign, \(a) to…")
                    : String(localized: "\(i) to set myself, \(a) to…")
            }
        ) {
            Button {
                ui.showAssign = true
            } label: {
                HStack(spacing: 6) {
                    Avatar(user: shown.assignee, size: 20).accessibilityHidden(true)  // the text beside it says the same
                    Text(shown.assignee?.displayName ?? String(localized: "Unassigned")).foregroundStyle(
                        shown.assignee == nil ? .secondary : .primary)
                }
            }
            .buttonStyle(.plain)
            .editable()
            .pageTarget(PageTarget.assignee, in: pageReveal)
            .popover(isPresented: $ui.showAssign, arrowEdge: embedded ? .bottom : .leading) {
                PeoplePicker(scope: .issue(key), current: shown.assignee) { user in
                    ui.showAssign = false
                    optimistic(\.assignee, user) { try await $0.assign(key, to: user?.accountId) }
                }
            }
        }
    }

    private var reporterField: some View {
        field("Reporter") {
            HStack(spacing: 6) {
                Avatar(user: shown.reporter, size: 20).accessibilityHidden(true)
                Text(shown.reporter?.displayName ?? "—")
            }
        }
    }

    @ViewBuilder private var fields: some View {
        part { $0.typeField }
        part { $0.parentField }
        part { $0.sprintField }
        part { $0.dueField }
        part { $0.pointsField }
        part { $0.multiValue("Components", field: "components", current: $0.shown.components ?? []) }
        part { $0.multiValue("Fix Versions", field: "fixVersions", current: $0.shown.fixVersions ?? []) }
        part { $0.watchersField }
        part { $0.datesFields }
    }

    private var typeField: some View {
        field("Type") {
            let types = store.issueTypes
            if !types.isEmpty {
                Menu {
                    ForEach(types) { t in
                        Toggle(
                            isOn: Binding(
                                get: { t.id == shown.issuetype.id },
                                set: { on in
                                    if on {
                                        optimistic(\.issuetype, t) {
                                            try await $0.editIssue(
                                                key, fields: ["issuetype": .object(["id": .string(t.id)])])
                                        }
                                    }
                                })
                        ) { Text(t.name) }
                    }
                } label: {
                    HStack(spacing: 6) {
                        RemoteImage(url: shown.issuetype.iconUrl).frame(width: 14, height: 14)
                            .accessibilityHidden(true)  // a second "Task" beside the name
                        Text(shown.issuetype.name)
                    }
                }
                .menuStyle(.button).buttonStyle(.plain).fixedSize()
                .editable()
            } else {
                Text(shown.issuetype.name)
            }
        }
    }

    private var parentField: some View {
        field("Parent") {
            Group {
                if let p = shown.parent {
                    // Click goes to the parent, ⌘-click opens it beside; changing it is on the menu.
                    Button {
                        open(p.key)
                    } label: {
                        HStack(spacing: 6) {
                            RemoteImage(url: p.fields.issuetype?.iconUrl).frame(width: 14, height: 14)
                            Text(p.key).font(.callout.monospaced())
                            Text(p.fields.summary).lineLimit(1)
                        }
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .editable()
                    .help("Open \(p.key); ⌘-click for a new window")
                    .contextMenu {
                        Button("Open", systemImage: "arrow.forward") {
                            open(IssueTarget(accountID: target.accountID, key: p.key))
                        }
                        Button("Open in New Window", systemImage: "macwindow.badge.plus") {
                            IssueWindows.open(IssueTarget(accountID: target.accountID, key: p.key))
                        }
                        if store.canEdit("parent") {
                            Divider()
                            Button("Replace…", systemImage: "arrow.triangle.2.circlepath") { ui.showParent = true }
                            Button("Remove", systemImage: "minus.circle", role: .destructive) { setParent(nil) }
                        }
                    }
                } else {
                    Button {
                        ui.showParent = true
                    } label: {
                        Text("None").foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .disabled(!store.canEdit("parent"))
                    .editable(store.canEdit("parent"))
                }
            }
            .popover(isPresented: $ui.showParent, arrowEdge: .leading) {
                ParentPicker(
                    key: key, current: shown.parent?.key,
                    jql:
                        "project = \"\(shown.project?.key ?? "")\" AND \(jira?.client.levelJQL((shown.issuetype.hierarchyLevel ?? 0) + 1) ?? "") ORDER BY updated DESC"
                ) { new in
                    ui.showParent = false
                    setParent(new)
                }
            }
        }
    }

    @ViewBuilder private var sprintField: some View {
        // Sprint, due date and points rows are there from the first frame: a site that has the field shows the
        // row, and the menu wakes up once the edit screen is known. Nothing moves when it arrives.
        if store.canEdit(jira?.client.sprintField), !store.sprints.isEmpty {
            field("Sprint") {
                Menu {
                    Button("No Sprint") { setSprint(nil) }
                    ForEach(store.sprints) { s in
                        Button {
                            setSprint(s)
                        } label: {
                            if s.id == shown[\.activeSprint]?.id {
                                Label(s.name, systemImage: "checkmark")
                            } else {
                                Text(s.name)
                            }
                        }
                    }
                } label: {
                    Text(shown[\.activeSprint]?.name ?? String(localized: "None")).foregroundStyle(
                        shown[\.activeSprint] == nil ? .secondary : .primary)
                }
                .menuStyle(.button).buttonStyle(.plain).fixedSize()
                .editable()
            }
        } else if jira?.client.sprintField != nil,
            shown.project?.projectTypeKey == "software" || shown[\.activeSprint] != nil
        {
            field("Sprint") {
                Text(shown[\.activeSprint]?.name ?? String(localized: "None")).foregroundStyle(
                    shown[\.activeSprint] == nil ? .secondary : .primary)
            }
        }
    }

    @ViewBuilder private var dueField: some View {
        let _ = store.shown  // overdue as of today, as the ages are
        let due = shown.duedate.flatMap(DueDate.parse)
        if due != nil || store.canEdit("duedate") || store.editMeta == nil {
            field("Due") {
                Button {
                    ui.showDueDate = true
                } label: {
                    let overdue =
                        due.map { $0 < Calendar.current.startOfDay(for: .now) } == true
                        && shown.status.statusCategory.key != "done"
                    Text(due?.formatted(date: .abbreviated, time: .omitted) ?? String(localized: "None"))
                        .foregroundStyle(
                            due == nil
                                ? AnyShapeStyle(.secondary) : overdue ? AnyShapeStyle(.red) : AnyShapeStyle(.primary))
                }
                .buttonStyle(.plain)
                .disabled(!store.canEdit("duedate"))
                .editable(store.canEdit("duedate"))
                .popover(isPresented: $ui.showDueDate, arrowEdge: .leading) {
                    DueDatePicker(date: due) { new in
                        ui.showDueDate = false
                        let day = new.map { DueDate.string($0) }
                        optimistic(\.duedate, day) {
                            try await $0.editIssue(key, fields: ["duedate": day.map(JSONValue.string) ?? .null])
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder private var pointsField: some View {
        if let pf = store.pointsField(jira?.client) {
            field("Story Points") {
                Menu {
                    Button("None") { set(\.points, nil) { try await $0.editIssue(key, fields: [pf: .null]) } }
                    ForEach([0, 0.5, 1, 2, 3, 5, 8, 13, 21], id: \.self) { (n: Double) in
                        Button(n.formatted()) {
                            set(\.points, n) { try await $0.editIssue(key, fields: [pf: .number(n)]) }
                        }
                    }
                } label: {
                    Text(shown[\.points]?.formatted() ?? String(localized: "None")).foregroundStyle(
                        shown[\.points] == nil ? .secondary : .primary)
                }
                .menuStyle(.button).buttonStyle(.plain).fixedSize()
                .editable()
            }
        } else if shown[\.points] != nil || !(jira?.client.pointsFields.isEmpty ?? true) {
            field("Story Points") {
                Text(shown[\.points]?.formatted() ?? String(localized: "None")).foregroundStyle(
                    shown[\.points] == nil ? .secondary : .primary)
            }
        }
    }

    @ViewBuilder private var watchersField: some View {
        if let w = shown.watches {
            field(
                "Watchers",
                hint: hint(.watch) {
                    w.isWatching ? String(localized: "\($0) to unwatch") : String(localized: "\($0) to watch")
                }
            ) {
                Button {
                    ui.showWatchers = true
                } label: {
                    Label("\(w.watchCount) watching", systemImage: w.isWatching ? "eye.fill" : "eye")
                        .foregroundStyle(w.isWatching ? Color.accentColor : .primary)
                        .inactiveDim()
                }
                .buttonStyle(.plain)
                .editable()
                .help("Who is watching; right-click to watch or unwatch")
                .contextMenu { watchToggle(w) }
                .popover(isPresented: $ui.showWatchers, arrowEdge: .leading) {
                    WatchersView(key: key) { watchToggle(w) }
                }
            }
        }
    }

    @ViewBuilder private var datesFields: some View {
        if let c = shown.created { field("Created") { Text(c.formatted(date: .abbreviated, time: .shortened)) } }
        if let u = shown.updated {
            field("Updated") { AgeText(date: u, age: relativeTime(u), store: store).help(u.formatted()) }
        }
    }

    private func watchToggle(_ w: Watches) -> some View {
        Button(
            w.isWatching ? "Unwatch" : "Watch",
            systemImage: w.isWatching ? "eye.slash" : "eye"
        ) {
            perform(.watch)
        }
    }

    /// Components and fix versions: a menu of checkable values when editable, else just the names.
    @ViewBuilder
    private func multiValue(_ name: LocalizedStringKey, field id: String, current: [NamedRef]) -> some View {
        let options = store.options(id)
        let selected = Set(current.map(\.id))
        let label = Text(
            current.isEmpty
                ? String(localized: "None") : current.map(\.name).formatted(.list(type: .and, width: .narrow))
        )
        .foregroundStyle(current.isEmpty ? .secondary : .primary)
        if !options.isEmpty {
            field(name) {
                Menu {
                    ForEach(options) { o in
                        Toggle(
                            o.name,
                            isOn: Binding(
                                get: { selected.contains(o.id) },
                                set: { on in
                                    let ids = on ? selected.union([o.id]) : selected.subtracting([o.id])
                                    optimistic(
                                        id == "components" ? \.components : \.fixVersions,
                                        on ? current + [o] : current.filter { $0.id != o.id }
                                    ) {
                                        try await $0.editIssue(
                                            key, fields: [id: .array(ids.sorted().map { .object(["id": .string($0)]) })]
                                        )
                                    }
                                }))
                    }
                } label: {
                    label
                }
                .menuStyle(.button).buttonStyle(.plain).fixedSize()
                .editable()
            }
        } else if !current.isEmpty {
            field(name) { label }
        }
    }

    private func priorityLabel(_ p: Priority?) -> some View {
        HStack(spacing: 6) {
            if let p {
                PriorityIcon(priority: p).accessibilityHidden(true)
                Text(p.name)
            } else {
                Text("None").foregroundStyle(.secondary)
            }
        }
    }

    // MARK: Sections

    private func attachments(_ atts: [Attachment]) -> some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 140), spacing: 10)], alignment: .leading, spacing: 10) {
            ForEach(atts) { a in
                AttachmentTile(attachment: a, onPreview: opening())
                    .contextMenu {
                        Button("Quick Look", systemImage: "eye") { preview(a) }
                        Button("Open", systemImage: "arrow.up.forward.app") {
                            if let c = jira?.client { Task { await AttachmentOpener.open(a, client: c) } }
                        }
                        Button("Copy", systemImage: "doc.on.doc") {
                            if let c = jira?.client { Task { await AttachmentOpener.copy(a, client: c) } }
                        }
                        Button("Save As…", systemImage: "square.and.arrow.down") { saveAs(a) }
                        Divider()
                        Button("Delete", systemImage: "trash", role: .destructive) {
                            remove(\.fields.attachment, a.id, ordered: false) {
                                try await Bin.shared.delete(a, of: key, client: $0)
                            }
                        }
                    }
            }
        }
    }

    /// One line per related issue: icon, key, title, then the status and the assignee in a column at the end,
    /// as in the list. A ref carries no assignee; the full record, once prefetched, does.
    private func relatedRow(_ key: String, icon: URL?, summary: String, status: Status?, assignee: JiraUser?)
        -> some View
    {
        Button {
            open(key)
        } label: {
            HStack(spacing: 8) {
                RemoteImage(url: icon).frame(width: 14, height: 14)
                Text(key).font(.callout.monospaced()).foregroundStyle(.secondary)
                Text(summary).lineLimit(1)
                Spacer()
                if let status { StatusPill(status: status) }
                Avatar(user: assignee, size: 16)
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
    }

    private func refs(_ refs: [IssueRef]) -> some View {
        let related = store.related  // here, for the part to follow: the rows are built apart from it
        return VStack(alignment: .leading, spacing: 6) {
            ForEach(refs) { r in
                relatedRow(
                    r.key, icon: r.fields.issuetype?.iconUrl, summary: r.fields.summary, status: r.fields.status,
                    assignee: related[r.key]?.fields.assignee)
            }
        }
    }

    /// The subtasks in the card's order. Each ref carries its status; the other fields come from the full records,
    /// and until every one has arrived the subtasks stay in Jira's order.
    private func ordered(_ subs: [IssueRef]) -> [IssueRef] {
        let (sort, records) = (childSort.wrappedValue, store.related)
        if sort.field == .status {
            return sort.ordered(subs) { Status.compare($0.fields.status, $1.fields.status) }
        }
        guard subs.allSatisfy({ records[$0.key] != nil }) else { return subs }
        return sort.ordered(subs) { sort.compare(records[$0.key]!, records[$1.key]!) }
    }

    /// "• sorted by status ↓", the list's own control, for this issue's subtasks or children.
    private func sortMenu(_ fields: [ListFilters.Sort.Field]) -> AnyView {
        let sort = childSort
        return AnyView(
            Menu {
                SortMenuItems(sort: sort, fields: fields)
            } label: {
                HStack(spacing: 2) {
                    Text(verbatim: "• " + String(localized: "sorted by \(sort.wrappedValue.field.headerTitle)"))
                    Image(systemName: sort.wrappedValue.descending ? "arrow.down" : "arrow.up")
                        .font(.caption2.weight(.bold))
                }
                .font(.subheadline).foregroundStyle(.secondary).contentShape(.rect)
            }
            .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
            .help("Sort order"))
    }

    private func children(_ issues: [Issue]) -> some View {
        // 6 apart, as part of each row: a lazy stack counts a `spacing` of its own once too many for rows not built yet,
        // and the page grew by it after a jump.
        LazyRows {
            ForEach(issues) { i in
                relatedRow(
                    i.key, icon: i.fields.issuetype.iconUrl, summary: i.fields.summary, status: i.fields.status,
                    assignee: i.fields.assignee
                )
                .padding(.bottom, 6)
            }
        }
        .padding(.bottom, -6)
    }

    private func linksList(_ links: [IssueLink]) -> some View {
        let related = store.related  // as in `refs`
        let grouped = Dictionary(grouping: links, by: \.relation)
        return VStack(alignment: .leading, spacing: 10) {
            ForEach(grouped.keys.sorted(), id: \.self) { relation in
                VStack(alignment: .leading, spacing: 4) {
                    Text(relation).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    ForEach(grouped[relation] ?? []) { link in
                        if let o = link.other {
                            relatedRow(
                                o.key, icon: o.fields.issuetype?.iconUrl, summary: o.fields.summary,
                                status: o.fields.status, assignee: related[o.key]?.fields.assignee
                            )
                            .contextMenu {
                                Button(role: .destructive) {
                                    // `link(type:from:to:)` reads "from <outward> to": this issue is `from`
                                    // when its side of the link carries the outward wording.
                                    let (from, to) = link.outwardIssue != nil ? (key, o.key) : (o.key, key)
                                    remove(\.fields.issuelinks, link.id) {
                                        try await $0.deleteLink(id: link.id)
                                        await Bin.shared.put(
                                            .link(type: link.type.name, from: from, to: to), account: $0.account,
                                            key: key)
                                    }
                                } label: {
                                    Label {
                                        Text("Remove Link")
                                    } icon: {
                                        Image(sfGiant: .link.broken)
                                    }
                                    .labelStyle(.titleAndIcon)
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    /// "• 1d 7h logged • 3h remaining", in the title's weight: the time sits with the work log, not among the
    /// fields. The total only when two or more people logged time; with one, their group shows the same sum.
    private func worklogTotals(_ logs: [Worklog]) -> String? {
        let tt = shown.timetracking
        var parts: [String] = []
        if WorklogGroup.make(logs).count > 1 {
            parts.append(String(localized: "\(LogWorkView.format(logs.reduce(0) { $0 + $1.timeSpentSeconds })) logged"))
        }
        // Remaining means something only against an estimate; without one Jira reports "0m remaining".
        if let o = tt?.originalEstimate {
            if logs.isEmpty {
                parts.append(String(localized: "\(o) estimated"))
            } else if let r = tt?.remainingEstimate {
                parts.append(String(localized: "\(r) remaining"))
            }
        }
        return parts.isEmpty ? nil : parts.map { "• " + $0 }.joined(separator: " ")
    }

    /// Grouped by person: who logged how long, each person's entries folded under it until opened.
    private func worklogs(_ logs: [Worklog]) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(WorklogGroup.make(logs)) { g in
                // Remembered as opened, since folded is where a group starts.
                let open = fold("\(shownKey)|worklog-open|\(g.id)")
                Foldable(collapsed: Binding(get: { !open.wrappedValue }, set: { open.wrappedValue = !$0 }), gap: 6) {
                    fold in
                    HStack(spacing: 10) {
                        Avatar(user: g.author, size: 26).accessibilityHidden(true)  // the comments' size
                        Text(g.author?.displayName ?? String(localized: "Unknown")).font(.callout.weight(.semibold))
                        Text(verbatim: LogWorkView.format(g.seconds)).font(.callout).foregroundStyle(.secondary)
                        Spacer()
                        Disclosure(collapsed: !open.wrappedValue, fold: fold)
                    }
                } content: {
                    // Lazy, as the comments: one person can have hundreds of entries.
                    LazyVStack(alignment: .leading, spacing: 6) { ForEach(g.logs) { w in worklogRow(w) } }
                }
            }
        }
    }

    private func worklogRow(_ w: Worklog) -> some View {
        HStack(alignment: .top, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text("logged \(w.timeSpent)").font(.callout)
                    Text(w.started.formatted(date: .abbreviated, time: .omitted)).font(.caption)
                        .foregroundStyle(.secondary)
                }
                if let c = w.comment, !c.plainText.isEmpty {
                    Text(c.plainText).font(.callout).foregroundStyle(.secondary)
                }
            }
            Spacer()
            if w.author?.accountId == jira?.me?.accountId {
                DeleteButton(help: "Delete work log") {
                    remove(\.logs, w.id) {
                        try await $0.deleteWorklog(key, id: w.id)
                        await Bin.shared.put(
                            .worklog(seconds: w.timeSpentSeconds, comment: w.comment, started: w.started),
                            account: $0.account, key: key)
                    }
                }
            }
        }
        .padding(.leading, 36)  // under the name, past the avatar
    }

    /// "Comments • M to add • 250 comments • newest first ↓". The order is a click on it, as the list's "sorted by".
    private var commentsCard: some View {
        part(newestFirst) { $0.commentsPart }.id("comments")
    }

    private var commentsPart: some View {
        let count = shown.comment?.total ?? 0
        return GlassCard(
            title: "Comments", detail: count > 0 ? "• " + String(localized: "\(count) comments") : nil,
            accessory: count > 1
                ? AnyView(
                    Button {
                        newestFirst.toggle()
                    } label: {
                        HStack(spacing: 2) {
                            Text(
                                verbatim: "• "
                                    + (newestFirst
                                        ? String(localized: "newest first") : String(localized: "oldest first")))
                            Image(systemName: newestFirst ? "arrow.down" : "arrow.up").font(.caption2.weight(.bold))
                        }
                        .font(.subheadline).foregroundStyle(.secondary).contentShape(.rect)
                    }
                    .buttonStyle(.plain).help("Sort order")) : nil,
            hint: hint(.comment) { String(localized: "\($0) to add") },
            collapsed: fold("\(shownKey)|comments")
        ) { comments }
    }

    private var comments: some View {
        VStack(alignment: .leading, spacing: 16) {
            // The composer sits at the newest end: above the thread newest first, below it oldest first.
            if newestFirst {
                part { $0.commentComposer }
                Divider()
            }
            // Keep the thread's AppKit rows for the next preview even when this issue has no comments.
            // At zero height the empty thread takes no space beside its placeholder.
            VStack(alignment: .leading, spacing: 0) {
                if shown[\.isPartial] {
                    DelayedSpinner()
                } else if shown.comment?.comments.isEmpty != false {
                    Text("No comments yet").foregroundStyle(.tertiary)
                }
                part(newestFirst) { $0.thread }
            }
            if !newestFirst {
                Divider()
                part { $0.commentComposer }
            }
        }
    }

    @ViewBuilder private var thread: some View {
        // AppKit: rows reused as they scroll, text laid out once, so a thread of a thousand comments scrolls at the
        // display's rate (see CommentThread.swift).
        let list = shown.comment?.comments ?? []
        if embedded || !list.isEmpty {
            let _ = ui.previewed
            let mark = Drafts.shared.marks[target]
            let roots = (mark?.replies ?? []).subtracting(mark?.missingParents(in: shown.comment) ?? [])
            let drafts =
                roots.isEmpty
                ? [:]
                : (Drafts.shared.issues[target]?.replies ?? [:])
                    .filter { $0.key != ui.replyingTo && roots.contains($0.key) }
                    .mapValues(\.text)
            CommentThread(
                comments: list, newestFirst: newestFirst, attachments: shown.attachment ?? [],
                meID: jira?.me?.accountId, editingID: ui.editingCommentID, replyingTo: ui.replyingTo,
                editor: { c, focus in AnyView(commentEditor(c, focus: focus)) },
                replier: { root, focus in AnyView(replyComposer(root, focus: focus)) },
                onEdit: beginCommentEdit, onDelete: deleteComment, onReply: beginReply, onPreview: preview,
                loadImage: loadImage, client: jira?.client, store: store, drafts: drafts, revealDraft: ui.replyRequest)
        }
    }

    /// The editor on one comment, hosted in its AppKit row: the environment it needs goes with it.
    private func commentEditor(_ c: Comment, focus: FocusState<Bool>.Binding) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Composer(
                text: $ui.editDraft, mentions: $ui.editMentions, placeholder: "Edit comment", uploadImage: uploadPasted,
                focus: focus,
                actions: AnyView(
                    HStack(spacing: 10) {
                        Button("Cancel") { cancelCommentEdit() }.glassButton().keyboardShortcut(
                            focus.wrappedValue ? .cancelAction : nil)
                        Button("Save") { saveCommentEdit(c) }.glassButton(prominent: true)
                            .keyboardShortcut(focus.wrappedValue ? KeyboardShortcut(.return, modifiers: .command) : nil)
                            .disabled(ui.editDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }),
                keep: { draft in
                    guard jira?.account.cacheAccess.isRemoved == false else { return }
                    Drafts.shared.keep(target) { $0.edit = draft }
                }, floatingSuggestions: false
            )
            .focusSoon(focus, if: !ui.broughtBack.contains(.comment))
            .onChange(of: focus.wrappedValue) { _, focused in if focused { ui.broughtBack.remove(.comment) } }
            if let web = jira?.client.browseURL(key).appending(
                queryItems: [URLQueryItem(name: "focusedCommentId", value: c.id)])
            {
                if ui.commentEdit.isConflict {
                    LossyNote(
                        text:
                            "This part was changed in Jira while you were editing it. Your text is still in the editor: saving it again replaces that part of Jira's version.",
                        url: web, link: "See Jira's version…")
                }
                if ui.commentEdit.lossy != nil {
                    LossyNote(
                        text:
                            "This comment has images, panels or other content the editor can't keep. Saving replaces them with the text shown here; Cancel leaves the comment as it is.",
                        url: web, onOpen: cancelCommentEdit)
                }
            }
        }
        .environment(session)
        .environment(\.jira, jira)
    }

    /// The reply composer under a thread, hosted in the AppKit thread as the comment editor is.
    private func replyComposer(_ root: String, focus: FocusState<Bool>.Binding) -> some View {
        @Bindable var draft = Drafts.shared.live(target, root: root)
        let empty = draft.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        func keep(_ text: String) {
            guard jira?.account.cacheAccess.isRemoved == false else { return }
            Drafts.shared.keep(target) {
                $0.setReply(root, text.isEmpty ? nil : .init(text: text, mentions: draft.mentions))
            }
        }
        return Composer(
            text: Binding(get: { draft.text }, set: keep), mentions: $draft.mentions, draft: draft,
            placeholder: "Reply…  ⌘↩ to send", minHeight: 44,
            uploadImage: uploadPasted, focus: focus, focusRequest: ui.replyRequest,
            actions: AnyView(
                HStack(spacing: 10) {
                    if empty {
                        Button("Cancel") { cancelReply() }.glassButton()
                            .keyboardShortcut(focus.wrappedValue ? .cancelAction : nil)
                    } else {
                        DraftActions(focused: focus.wrappedValue, collapse: cancelReply) {
                            guard ui.replyingTo == root else { return }
                            Drafts.shared.discardMessage(target, root: root)
                            cancelReply()
                        }
                    }
                    Button {
                        postReply(root)
                    } label: {
                        PostLabel(action: "Reply", account: session.postingAccount(for: target))
                    }.glassButton(prominent: true)
                        .keyboardShortcut(focus.wrappedValue ? KeyboardShortcut(.return, modifiers: .command) : nil)
                        .disabled(empty || Drafts.shared.sendingReplies.contains(target))
                }), keep: keep, floatingSuggestions: false
        )
        .focusSoon(focus, if: !ui.broughtBack.contains(.reply))
        .onChange(of: focus.wrappedValue) { _, focused in if focused { ui.broughtBack.remove(.reply) } }
        .environment(session)
        .environment(\.jira, jira)
    }

    private func loadImage(_ url: URL, maxPixels: Int) async -> NSImage? {
        guard let jira else { return nil }
        let client = jira.client
        let account = client.account
        if let hit = account.images.image(for: url) { return hit }
        if let data = await DiskCache.imageData(for: url, account: account),
            let img = await DiskCache.decodeImage(data, maxPixels: maxPixels)
        {
            guard jira.accepts(client) else { return nil }
            account.images.store(img, for: url)
            return img
        }
        guard jira.accepts(client) else { return nil }
        return await jira.downloadImage(url, maxPixels: maxPixels)
    }

    private func postComment(_ doc: ADFNode, parent: String? = nil) -> Task<Bool, Never> {
        let key = key
        let (target, issue, session) = (target, store.issue, session)
        if let pending = Outbox.shared.message(target, root: parent, body: doc) {
            session.outboxRequested = pending.id
            showMain(openWindow)
            return Task { true }  // The text already has a home. Only Retry may repeat this write.
        }
        let author = jira?.me
        // Only a text that Edit took back from Outbox has an earlier attempt, which may have reached Jira after all.
        let firstSent = Drafts.shared.issues[target]?.firstSent?[parent ?? ""]
        let sent = Sent(doc, parent: parent, author: author, among: issue?.thread ?? [])
        let land = landing(sent, in: \.thread)
        return change(\.thread, sent.draft.id, saying: .comment, { sent.show(in: &$0) }) {
            do {
                if let author, let firstSent,
                    let existing = try await $0.matchingComment(
                        key, author: author.accountId, root: parent, body: doc, firstSent: firstSent)
                {
                    await land(existing)
                    await IssueWindows.report(
                        "\u{2068}\(key)\u{2069} — \(OutboxItem.Delivery.alreadyPosted)",  // as in `refused`
                        title: String(localized: "Already posted"))
                } else {
                    await land(try await $0.addComment(key, body: doc, parentId: parent))
                }
            } catch {
                if !$0.account.cacheAccess.isRemoved {
                    await Drafts.shared.failedMessage(
                        target, root: parent, issue: issue, error: error, session: session)
                }
                throw error
            }
        }
    }

    @ViewBuilder private var commentComposer: some View {
        if let access = jira?.account.cacheAccess {
            let _ = ui.previewed
            let mark = Drafts.shared.marks[target]
            VStack(alignment: .leading, spacing: 10) {
                // A deleted parent has no row to resume under. Never silently post its reply at the top level.
                ForEach(mark?.missingParents(in: shown.comment) ?? [], id: \.self) { root in
                    if let message = Drafts.shared.issues[target]?.replies?[root] {
                        DraftPreview(text: message.text, reply: true, missingParent: true) {
                            guard live, !access.isRemoved else { return }
                            if ui.replyingTo == root { cancelReply() }
                            Drafts.shared.moveToComment(target, root: root)
                            ui.writingComment = nil
                        }
                    }
                }
                if ui.writingComment != target, mark?.comment == true,
                    let draft = Drafts.shared.issues[target]
                {
                    DraftPreview(text: draft.comment) { perform(.comment) }
                } else {
                    CommentComposer(
                        target: target, destination: session.postingAccount(for: target),
                        access: access, disabled: !live || ui.editingCommentID != nil,
                        focusRequest: ui.commentRequest, asked: { ui.commentRequest > 0 },
                        uploadImage: uploadPasted,
                        onStart: { ui.writingComment = target },
                        onCollapse: { ui.writingComment = nil }
                    ) { doc in
                        postComment(doc)
                    }
                    .id(ObjectIdentifier(store))
                }
            }
            .pageTarget(PageTarget.composer, in: pageReveal)
        }
    }

    // MARK: Toolbar

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        // The preview column's Back sits with its actions; a split view would put a .navigation item at the
        // window's leading edge, over the list. Always there, greyed with nowhere to go, as Safari's: arriving with
        // the first step to a subtask, it shoved Refresh and the centred actions sideways, and Refresh blinked out
        // for a frame.
        if embedded {
            ToolbarItem {
                Button {
                    back?()
                } label: {
                    Label("Back", systemImage: "chevron.backward")
                }
                .help("Back to the previous issue (⌘[)")
                .keyboardShortcut("[", modifiers: .command)
                .disabled(back == nil)
                .toolbarIcon(scale)
            }
        }
        // A window's title is the crumb, with Back before it (see WindowTitle).
        if !embedded {
            ToolbarItem(placement: .navigation) {
                // A new window has no issue yet: the list's copy names the parent and type, so the title is whole
                // from the first frame instead of growing a parent half a second later.
                part { page in
                    WindowTitle(
                        issue: page.store.hasIssue ? page.shown[\.heading] : page.jira?.row(page.key)?.heading,
                        key: page.key, back: page.back, forward: page.forward, open: page.open)
                }
                .id(ObjectIdentifier(store))  // a window opening has its title at once, no step from the last one's
                .toolbarZoom(scale, limit: back == nil ? AppZoom.toolbarLimit : 1.4)
                .padding(.leading, AppZoom.titleInset(scale))
            }
            .glassTitle()
        }
        ToolbarItem {
            part { $0.refreshButton }.toolbarIcon(scale)
        }
        // A window's history sits with Refresh; the preview keeps it on the Description card.
        if !embedded {
            ToolbarItem {
                Button {
                    perform(.history)
                } label: {
                    Label("Activity History", systemImage: "clock.arrow.circlepath")
                }
                .help("Activity history (⌥⌘Y)")
                .disabled(!store.hasIssue)
                .toolbarIcon(scale)
            }
        }
        // The Issue menu's actions, one click each, in one group; Copy Link and Open in Browser stay in the menu
        // (⇧⌘C, ⇧⌘O). In the preview the group sits centred between Refresh and the search field.
        if #available(macOS 26, *) {
            ToolbarSpacer(embedded ? .flexible : .fixed)
        } else if embedded {
            ToolbarItem { Spacer() }
        }
        if !embedded || list?.expandedSearch != true {
            actionItems  // the search field after it brings its own flexible space
        }
    }

    /// Apart from the toolbar around it, which would be made anew as a write starts and ends.
    private var refreshButton: some View {
        Button {
            perform(.refresh)
        } label: {
            // On a refresh or a slow write, the spinner replaces the arrow. Symbols, not a
            // ProgressView: a custom view took the button out of its glass group. Both always laid out, so the
            // button keeps the wider one's width and nothing beside it moves.
            let busy = store.showsWriteProgress || store.refreshing == target
            Label {
                if embedded { Text("Refresh List and Issue") } else { Text("Refresh Issue") }
            } icon: {
                ZStack {
                    Image(systemName: "progress.indicator").opacity(0).overlay { BusySymbol(on: busy) }
                    Image(systemName: "arrow.clockwise").opacity(busy ? 0 : 1)
                }
            }
        }
        .help(embedded ? "Refresh List and Issue (⌘R)" : "Refresh Issue (⌘R)")
    }

    /// Attach and the Issue menu's actions that open a form, one click each.
    @ToolbarContentBuilder private var actionItems: some ToolbarContent {
        ToolbarItem {
            Button {
                attachFiles()
            } label: {
                Label("Attach Files", systemImage: "paperclip")
            }
            .help("Attach files (⌥⌘A). You can also drop them anywhere or paste an image.")
            .disabled(!store.hasIssue)
            .toolbarIcon(scale)
        }
        ToolbarItem {
            Button {
                if !NSApp.isSecondClick { perform(.subtask) }
            } label: {
                if store.hasIssue && shown[\.isEpic] {
                    Label("Create Child Issue…", systemImage: "plus.square.on.square")
                } else {
                    Label("Create Subtask…", systemImage: "plus.square.on.square")
                }
            }
            .help(
                store.hasIssue && shown[\.isEpic]
                    ? "Create child issue (⇧⌘N)"
                    : store.hasIssue && shown.issuetype.isSubtask
                        ? "A subtask can't have subtasks in Jira" : "Create subtask (⇧⌘N)"
            )
            .disabled(!store.hasIssue || shown.issuetype.isSubtask)
            .toolbarIcon(scale)
        }
        ToolbarItem {
            Button {
                ui.showLink = true
            } label: {
                Label("Link Issue…", systemImage: "link")
            }
            .help("Link issue (⇧⌘L)")
            .disabled(!store.hasIssue)
            .popover(isPresented: $ui.showLink, arrowEdge: .bottom) {
                LinkIssueView(key: key, types: store.linkTypes) { type, outward, inward in
                    ui.showLink = false
                    addLink(type, from: outward, to: inward)
                }
            }
            .toolbarIcon(scale)
        }
        ToolbarItem {
            Button {
                ui.showLogWork = true
            } label: {
                Label("Log Work…", systemImage: "clock")
            }
            .help("Log work (⌥⌘L)")
            .disabled(!store.hasIssue)
            .popover(isPresented: $ui.showLogWork, arrowEdge: .bottom) {
                LogWorkView(refused: ui.refusedLog?.target == target ? ui.refusedLog?.entry : nil) {
                    seconds, comment, started in
                    ui.showLogWork = false
                    logWork(.init(seconds: seconds, comment: comment, started: started))
                }
            }
            .toolbarIcon(scale)
        }
        ToolbarItem {
            Button {
                ui.showRemind = true
            } label: {
                Label("Remind Me…", systemImage: "bell")
            }
            .help("Remind me (⌥⌘R)")
            .disabled(!store.hasIssue)
            .popover(isPresented: $ui.showRemind, arrowEdge: .bottom) {
                if let jira {
                    ReminderView(account: jira.account, key: key, summary: store.hasIssue ? shown.summary : "") {
                        ui.showRemind = false
                    }
                }
            }
            .toolbarIcon(scale)
        }
    }

    // MARK: Actions

    private var actions: IssueActions? {
        guard store.hasIssue else { return nil }
        // Nothing read off the previous issue is offered while it is on screen (`perform` refuses it too), but Back
        // and Escape keep working.
        return IssueActions(
            target: target,
            watching: live && shown.watches?.isWatching == true,
            assignedToMe: live
                && IssueActions.isMine(assignee: shown.assignee?.accountId, me: jira?.me?.accountId),
            transitions: live ? store.transitions : [],
            canEditSummary: live && store.canEdit("summary"),
            canEditDescription: live && store.canEdit("description"),
            isEpic: live && shown[\.isEpic],
            isSubtask: shown.issuetype.isSubtask,
            isEditing: ui.summaryDraft != nil && !ui.broughtBack.contains(.summary)
                || ui.descriptionDraft != nil && !ui.broughtBack.contains(.description)
                || ui.editingCommentID != nil && !ui.broughtBack.contains(.comment)
                || ui.replyingTo != nil && !ui.broughtBack.contains(.reply),
            back: back,
            embedded: embedded,
            perform: perform
        )
    }

    private func perform(_ action: IssueActions.Action) {
        // A key or menu can call an older page's actions: only what needs the key alone while another issue shows.
        guard let jira,
            live || [.openInBrowser, .openInWindow, .copyLink, .refresh, .history].contains(action)
        else { return }
        let summary = store.issue?.fields.summary ?? ""
        switch action {
        case .openInBrowser: NSWorkspace.shared.open(jira.client.browseURL(key))
        case .openInWindow: IssueWindows.open(target)
        case .copyLink: copyToPasteboard(jira.client.browseURL(key).absoluteString)
        case .assign: reveal(.assignee, .middle) { ui.showAssign = true }
        // I and W toggle from the store, so each shows its change at once: a second press then reads the first one's
        // outcome, not the issue from before it, and sends the opposite write rather than the same one again.
        case .assignToMe:
            guard let me = jira.me else { return }
            let to =
                IssueActions.isMine(assignee: store.issue?.fields.assignee?.accountId, me: me.accountId) ? nil : me
            optimistic(\.assignee, to) { try await $0.assign(key, to: to?.accountId) }
        case .changeStatus: reveal(.status, .middle) { ui.showStatus = true }
        case .changePriority: reveal(.priority, .middle) { ui.showPriority = true }
        case .editLabels: reveal(.labels, .middle) { ui.showLabels = true }
        case .watch:
            let w = store.issue?.fields.watches
            let on = w?.isWatching != true
            let me = jira.me?.accountId
            optimistic(\.watches, Watches(watchCount: max(0, (w?.watchCount ?? 0) + (on ? 1 : -1)), isWatching: on)) {
                try await $0.watch(key, on, me: me)
            }
        case .transition(let id): transition(id)
        case .remind: ui.showRemind = true
        // An editor already open keeps its draft and only takes the keyboard back: starting over dropped the typing.
        case .editSummary:
            reveal(.summary, .start) {
                guard ui.summaryDraft == nil else { return refocus($summaryFocused) }
                ui.caretPending = true
                ui.summarySession += 1
                ui.broughtBack.remove(.summary)
                ui.summaryDraft = summary
            }
        case .editDescription:
            reveal(.description, .start) {
                guard ui.descriptionDraft == nil else { return refocus($descriptionFocused) }
                beginDescriptionEdit()
            }
        case .comment:
            // A folded thread opens first, so there is a box to write in.
            let thread = fold("\(shownKey)|comments")
            let opening = thread.wrappedValue
            thread.wrappedValue = false
            Task {
                if opening { try? await Task.sleep(for: .milliseconds(300)) }
                guard live else { return }
                // The keyboard first: what is typed while the page glides there is the comment's (CON-515).
                ui.writingComment = target
                ui.commentRequest += 1
                reveal(.composer, .middle) {}
            }
        case .attach: attachFiles()
        case .link: ui.showLink = true
        case .logWork: ui.showLogWork = true
        case .subtask:
            // On an epic, a task in it.
            openWindow(
                id: "create",
                value: CreateRequest(
                    accountID: target.accountID, projectKey: store.issue?.fields.project?.key, parentKey: key,
                    parentLevel: store.issue?.fields.issuetype.hierarchyLevel))
        case .clone:
            openWindow(
                id: "create",
                value: CreateRequest(
                    accountID: target.accountID, projectKey: store.issue?.fields.project?.key, cloneKey: key))
        case .refresh:
            if embedded, let list { list.requestRefresh() } else { Task { await store.refreshIssue(jira, key: key) } }
        case .history: openWindow(id: "history", value: target)
        }
    }

    /// Return as soon as Jira accepts the write. A subsequent refresh must not hold up the editor.
    @discardableResult
    private func run(
        ordered: Bool = true, more: Bool = false, saying: Speech? = .save,
        finish: @escaping @MainActor (Bool) -> Void = { _ in },
        _ op: @escaping @Sendable (JiraClient) async throws -> Void
    ) -> Task<Bool, Never> {
        guard let jira, live else { return Task { false } }
        let key = key
        return store.perform(
            jira, key: key, ordered: ordered, more: more, saying: saying, finish: finish,
            refresh: {
                ownLoad = "\(target.accountID)|\(key)|\(session.reloadTick)|\((session.writeTicks[key] ?? 0) + 1)"
                session.touched(key)
                Task {
                    if store.holds(jira, key) { await store.load(jira, key: key, full: false) }
                }
            }, op)
    }

    @discardableResult
    private func optimistic<T>(
        _ field: WritableKeyPath<Issue.Fields, T>, _ value: T,
        _ op: @escaping @Sendable (JiraClient) async throws -> Void
    ) -> Task<Bool, Never> {
        let root: WritableKeyPath<Issue, Issue.Fields> = \.fields
        return set(root.appending(path: field), value, op)
    }

    @discardableResult
    private func set<T>(
        _ field: WritableKeyPath<Issue, T>, _ value: T, saying: Speech = .save,
        _ op: @escaping @Sendable (JiraClient) async throws -> Void
    ) -> Task<Bool, Never> {
        guard live, let issue = store.issue, let jira else { return Task { false } }
        return show({ $0[keyPath: field] = value }, jira.writes.stage(issue, field, value), saying: saying, op)
    }

    /// As `set`, for one comment, link, file or work log, by its id.
    @discardableResult
    private func change<E: Identifiable>(
        _ list: WritableKeyPath<Issue, [E]?>, _ id: E.ID, ordered: Bool = true, more: Bool = false,
        saying: Speech = .save,
        _ edit: @escaping (inout [E]) -> Void, _ op: @escaping @Sendable (JiraClient) async throws -> Void
    ) -> Task<Bool, Never> {
        guard live, let issue = store.issue, let jira else { return Task { false } }
        let (apply, finish) = jira.writes.stage(issue, list, id, edit)
        return show(apply, finish, ordered: ordered, more: more, saying: saying, op)
    }

    /// Takes one out at once; Jira's refusal puts it back.
    private func remove<E: Identifiable<String>>(
        _ list: WritableKeyPath<Issue, [E]?>, _ id: String, ordered: Bool = true,
        _ op: @escaping @Sendable (JiraClient) async throws -> Void
    ) {
        guard !PendingID.holds(id) else { return }
        change(list, id, ordered: ordered, { $0.removeAll { $0.id == id } }, op)
    }

    /// Puts Jira's copy in the draft's place, wherever the issue shows.
    private func landing<E>(_ sent: Sent<E>, in list: WritableKeyPath<Issue, [E]?>) -> @MainActor (E?) -> Void {
        let (target, session) = (target, session)
        return { receipt in
            sent.receipt = receipt
            session.announce([target]) { issue in
                guard var all = issue[keyPath: list] else { return }
                sent.show(in: &all)
                issue[keyPath: list] = all
            }
        }
    }

    private func logWork(_ entry: LogWorkView.Entry) {
        let estimated =
            store.issue?.fields.timetracking.map { $0.originalEstimate != nil || $0.remainingEstimate != nil } ?? false
        let (t, me, seconds, started) = (target, jira?.me, entry.seconds, entry.started)
        let comment: ADFNode? = entry.comment.isEmpty ? nil : .document(markdown: entry.comment)
        let sent = Sent(
            Worklog(
                id: PendingID.new(), author: me, comment: comment, started: started,
                timeSpent: LogWorkView.format(seconds), timeSpentSeconds: seconds), among: store.issue?.logs ?? []
        ) {
            $0.author?.accountId == me?.accountId && $0.timeSpentSeconds == seconds
                && abs($0.started.timeIntervalSince(started)) < 1
        }
        ui.refusedLog = nil
        let write = change(\.logs, sent.draft.id, { sent.show(in: &$0) }) {
            try await $0.addWorklog(
                key, seconds: seconds, comment: comment, started: started, adjustsEstimate: estimated)
        }
        Task { if !(await write.value) { ui.refusedLog = (t, entry) } }
    }

    /// `key` as this Mac knows it; the bare key where it is in no list.
    private func knownRef(_ key: String) -> IssueRef {
        let known = jira?.peek[key]
        return IssueRef(
            id: known?.id ?? key, key: key,
            fields: .init(
                summary: known?.fields.summary ?? "", status: known?.fields.status, issuetype: known?.fields.issuetype))
    }

    /// `from` <the type's outward wording> `to`, this issue being either: the row names the other as this Mac knows it.
    private func addLink(_ name: String, from: String, to: String) {
        let op: @Sendable (JiraClient) async throws -> Void = { try await $0.link(type: name, from: from, to: to) }
        guard let type = store.linkTypes.first(where: { $0.name == name }) else {
            run(op)
            return
        }
        let other = from == key ? to : from
        let ref = knownRef(other)
        let sent = Sent(
            IssueLink(
                id: PendingID.new(), type: type, inwardIssue: from == key ? nil : ref,
                outwardIssue: from == key ? ref : nil), among: store.issue?.fields.issuelinks ?? []
        ) { $0.other?.key == other && $0.type.id == type.id && ($0.outwardIssue != nil) == (from == key) }
        change(\.fields.issuelinks, sent.draft.id, { sent.show(in: &$0) }, op)
    }

    private func show(
        _ patch: @escaping IssueWrites.Patch, _ finish: @escaping (Bool) -> IssueWrites.Patch?, ordered: Bool = true,
        more: Bool = false, saying: Speech = .save,
        _ op: @escaping @Sendable (JiraClient) async throws -> Void
    ) -> Task<Bool, Never> {
        store.show(patch, finish, on: target, in: session) {
            run(ordered: ordered, more: more, saying: saying, finish: $0, op)
        }
    }

    private func transition(_ id: String) {
        guard let t = store.transitions.first(where: { $0.id == id }), let old = store.issue?.fields.status else {
            return
        }
        set(\.fields.status, t.to, saying: .transition(t.to.name)) {
            try await $0.transition(key, to: id)
            await Bin.shared.put(.status(old), account: $0.account, key: key)
        }
    }

    /// Sets, replaces or removes the parent; the old one goes to the Bin.
    private func setParent(_ new: String?) {
        let old = store.issue?.fields.parent?.key
        let subtask = store.issue?.fields.issuetype.isSubtask == true
        let parent = new.map { knownRef($0) }
        optimistic(\.parent, parent) {
            try await $0.editIssue(key, fields: $0.parentFields(new, subtask: subtask))
            await Bin.shared.put(.parent(old), account: $0.account, key: key)
        }
    }

    /// Puts the caret under the click that opened the editor, or at the end when a key opened it (⌘E).
    /// Focus selects everything; this runs inside that selection change, so no frame ever shows it.
    /// The editor sits where the text was, in the same font, so the character under the point is the one clicked.
    /// AppKit hangs the summary's field editor in a focus clip view whose bounds can start half a point off its frame
    /// (when SwiftUI rounded the field's height under its text's), which drew the text half a point above the title it
    /// replaced. Called on every selection change, as typing a new line lays the clip view out again.
    private func alignSummaryEditor(_ tv: NSTextView?) {
        guard ui.summaryDraft != nil, let tv, tv.isFieldEditor, tv.window?.firstResponder === tv,
            let clip = tv.superview,
            (clip.superview as? NSTextField)?.cell?.wraps == true, clip.bounds.origin != clip.frame.origin
        else { return }
        clip.setBoundsOrigin(clip.frame.origin)
    }

    private func placeCaret(in tv: NSTextView?) {
        guard ui.caretPending, let tv, let window = tv.window, window.isKeyWindow, window.firstResponder === tv,
            tv.selectedRange().length == (tv.string as NSString).length, tv.selectedRange().length > 0
        else { return }
        ui.caretPending = false
        var index = (tv.string as NSString).length
        if let at = ui.editClick {
            let local = tv.convert(window.convertPoint(fromScreen: at), from: nil)
            index = tv.characterIndexForInsertion(at: local)
        }
        let pressed = ui.editClick != nil
        ui.editClick = nil
        tv.setSelectedRange(NSRange(location: index, length: 0))
        // The button still down: the press goes on as a drag that selects from the caret, as in any text field. A
        // turn later: the loop runs until the button is let go, and this is inside the editor's selection change.
        // The editor's own `mouseDown`, given the press again, places the caret and tracks nothing.
        guard pressed else { return }
        let from = index
        DispatchQueue.main.async {
            // Not with another press waiting (a double-click that got ahead of this): the loop would take its
            // mouse-up, and the editor, given the press after it, would wait for one that had come.
            guard NSEvent.pressedMouseButtons & 1 != 0, tv.window?.firstResponder === tv,
                NSApp.nextEvent(matching: .leftMouseDown, until: .distantPast, inMode: .default, dequeue: false) == nil
            else { return }
            tv.window?.trackEvents(
                matching: [.leftMouseDragged, .leftMouseUp], timeout: NSEvent.foreverDuration, mode: .eventTracking
            ) { e, stop in
                guard let e, e.type == .leftMouseDragged else {
                    stop.pointee = true
                    return
                }
                let to = tv.characterIndexForInsertion(at: tv.convert(e.locationInWindow, from: nil))
                tv.setSelectedRange(NSRange(location: min(from, to), length: abs(to - from)))
            }
        }
    }

    /// ↩ saves and hands the keyboard back. `blurred`: the keyboard went elsewhere on the page and stays there, and an
    /// emptied field goes back to the title as it was.
    private func saveSummary(blurred: Bool = false) {
        guard let draft = ui.summaryDraft?.trimmingCharacters(in: .whitespacesAndNewlines), !draft.isEmpty else {
            if blurred { ui.summaryDraft = nil }
            return
        }
        guard draft.utf16.count <= 255 else { return }
        ui.summaryDraft = nil
        if !blurred { returnKeyboard() }
        guard draft != store.issue?.fields.summary else { return }
        let key = key
        let session = ui.summarySession
        let write = optimistic(\.summary, draft) {
            try await $0.editIssue(key, fields: ["summary": .string(draft)])
        }
        Task {
            // Reopened only where it was written: the store knows which issue the page is on now, `self.key` (this
            // copy of the view's) only which it was on.
            guard !(await write.value), jira?.account.cacheAccess.isRemoved == false else { return }
            let shown = store.key == key && store.account == target.accountID && !store.paused
            if shown, ui.summaryDraft != nil || ui.summarySession != session { return }
            Drafts.shared.update(target) { $0.summary = draft }
            guard shown else { return }
            ui.broughtBack.insert(.summary)
            ui.summaryDraft = draft
        }
    }

    /// Leaving for another issue commits an open summary edit, as Finder commits a rename and Jira a blurred field,
    /// instead of dropping it. Empty or too long is dropped: there is no page left to complain on.
    private func commitSummary(of old: IssueTarget) {
        // The old issue's own account: the page may have moved to an issue of another one.
        guard let state = session.state(old.accountID), let issue = store.issue, issue.key == old.key,
            let draft = ui.summaryDraft?.trimmingCharacters(in: .whitespacesAndNewlines), !draft.isEmpty,
            draft.utf16.count <= 255, draft != issue.fields.summary
        else { return }
        let key = old.key
        let finish = state.writes.stage(issue, \.fields.summary, draft)
        session.announce([old]) { $0.fields.summary = draft }
        _ = state.writes.enqueue([key]) {
            do {
                try await state.client.editIssue(key, fields: ["summary": .string(draft)])
                state.writes.committed(key, id: issue.id)
                _ = finish(true)
                session.touched(key)
                Speech.save.confirmed(key)
            } catch {
                if let undo = finish(false) { session.announce([old], change: undo) }
                guard !state.account.cacheAccess.isRemoved else { return }
                Drafts.shared.update(old) { $0.summary = draft }
                if !error.isCancelled { store.refused(old, error, owner: state.account.writeOwner) }
            }
        }
    }

    /// A click on a task's circle flips it, in Jira too. Cloud only: wiki markup has no task lists.
    private func toggleTask(_ localId: String) {
        guard let base = store.issue?.fields.description else { return }
        var doc = base
        doc.flipTask(localId)
        let edit = DocumentEdit(base: base, edited: doc)
        _ = optimistic(\.description, doc) { try await $0.editDescription(key, edit) }
    }

    /// Focus an editor whose focus state may be true already while the keyboard is elsewhere.
    private func refocus(_ focus: FocusState<Bool>.Binding) {
        focus.wrappedValue = false
        DispatchQueue.main.async { focus.wrappedValue = true }
    }

    /// `PageReveal.reveal` on this page; the action is dropped when another issue came in meanwhile.
    private func reveal(
        _ target: PageTarget, _ placement: PageReveal.Placement, then action: @escaping @MainActor () -> Void
    ) {
        let shown = store.displayed
        // The preview's status, assignee and priority sit in a lazy grid: off screen they have no frame, their card has.
        let card: [PageTarget] = [.status, .assignee, .priority].contains(target) ? [.fields] : []
        pageReveal.reveal([target] + card, placement) { if store.displayed == shown { action() } }
    }

    private func beginDescriptionEdit() {
        guard live, let issue = store.issue else { return }
        ui.broughtBack.remove(.description)
        var mentions: [String: String] = [:]
        let document = issue.fields.description ?? .empty
        ui.descriptionEdit = EditSession(base: document)
        ui.descriptionDraft = document.editorMarkdown(mentions: &mentions)
        ui.descriptionOriginal = ui.descriptionDraft ?? ""
        ui.descriptionMentions = mentions
    }

    /// Escape or Cancel closes at once, no question asked: a draft is only ever lost by this deliberate step,
    /// never by a switch to another issue or a relaunch.
    private func cancelDescriptionEdit() {
        ui.descriptionDraft = nil
        returnKeyboard()
    }

    /// A closed editor hands the keyboard back to where the arrows work: the list beside the preview, or the page
    /// in a window of its own. Left on the editor that just went away, it went nowhere and the arrows did nothing.
    private func returnKeyboard() {
        DispatchQueue.main.async { NSApp.keyWindow?.focusList() }
    }

    private func saveDescription() {
        Composer.handOverTyping()
        guard let draft = ui.descriptionDraft else { return }
        let (t, mentions, original) = (target, ui.descriptionMentions, ui.descriptionOriginal)
        guard draft != original else { return cancelDescriptionEdit() }
        guard let edit = ui.descriptionEdit.save(draft, mentions: mentions, over: store.issue?.fields.description)
        else { return }  // the editor says what would be lost; a second Save goes ahead
        ui.descriptionDraft = nil
        returnKeyboard()
        let clash = Clash()
        // Here, not in the task: the editor closed in this frame, over the text from before the edit.
        let write = optimistic(\.description, edit.edited) { client in
            try await clash.noting { try await client.editDescription(key, edit) }
        }
        Task {
            let saved = await write.value
            if let current = clash.current { session.announce([t]) { $0.fields.description = current } }
            // Back in its issue's editor, kept on disk, as the page may show another issue by now. One opened there
            // since keeps its text; the closed one's stash may not have caught up and still hold this very draft.
            let open = Drafts.shared[t].description
            guard !saved, jira?.account.cacheAccess.isRemoved == false, open == nil || open == draft else { return }
            Drafts.shared.update(t) {
                ($0.description, $0.descriptionMentions, $0.descriptionOriginal) = (draft, mentions, original)
                $0.descriptionBase = edit.base
            }
            if !store.paused, store.key == t.key, store.account == t.accountID { unstash(refused: true) }
        }
    }

    private func setSprint(_ selected: Sprint?) {
        guard let field = jira?.client.sprintField else { return }
        let id = selected?.id
        set(\.sprints, selected.map { [$0] }) {
            try await $0.editIssue(key, fields: [field: id.map { .number(Double($0)) } ?? .null])
        }
    }

    private func beginCommentEdit(_ c: Comment) {
        guard live, !PendingID.holds(c.id) else { return }
        ui.broughtBack.remove(.comment)
        var mentions: [String: String] = [:]
        ui.commentEdit = EditSession(base: c.body)
        ui.editDraft = c.body.editorMarkdown(mentions: &mentions)
        ui.editOriginal = ui.editDraft
        ui.editMentions = mentions
        Composer.handOverTyping()
        ui.replyingTo = nil
        ui.editingCommentID = c.id
    }

    private func cancelCommentEdit() {
        ui.editingCommentID = nil
        returnKeyboard()
    }

    private func beginReply(_ root: String) {
        guard live, !PendingID.holds(root), ui.editingCommentID == nil else { return }
        ui.broughtBack.remove(.reply)
        ui.replyRequest += 1
        ui.replyingTo = root
    }

    /// Escape closes the editor. Only the trash button explicitly discards a draft.
    private func cancelReply() {
        Composer.handOverTyping()
        ui.replyingTo = nil
        returnKeyboard()
    }

    private func postReply(_ root: String) {
        Composer.handOverTyping()
        let draft = Drafts.shared.live(target, root: root)
        let (text, mentions) = (draft.latest, draft.mentions)
        let body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard live, ui.replyingTo == root, !body.isEmpty, !Drafts.shared.sendingReplies.contains(target) else { return }
        let t = target
        Drafts.shared.sendReply(t, root: root, message: .init(text: text, mentions: mentions))
        let write = postComment(ADFNode.document(markdown: body, mentions: mentions), parent: root)
        cancelReply()
        Task {
            let saved = await write.value
            guard jira?.account.cacheAccess.isRemoved == false else { return }
            Drafts.shared.sentReply(t, ok: saved)
            guard !saved, store.key == t.key, store.account == t.accountID, !store.paused,
                !OutgoingWrites.shared.quitting,
                ui.editingCommentID == nil, ui.replyingTo == nil || ui.replyingTo == root,
                Drafts.shared[t].replies?[root] != nil
            else { return }
            if ui.replyingTo == nil { ui.broughtBack.insert(.reply) }
            ui.replyingTo = root
        }
    }

    /// Deletes at once; the comment lands in the Bin.
    private func deleteComment(_ c: Comment) {
        guard !PendingID.holds(c.id) else { return }
        if c.id == ui.replyingTo { cancelReply() }  // its thread may go with it
        remove(\.thread, c.id) {
            try await $0.deleteComment(key, id: c.id)
            await Bin.shared.put(.comment(c.body, parent: c.parentId), account: $0.account, key: key)
        }
    }

    private func saveCommentEdit(_ c: Comment) {
        Composer.handOverTyping()
        let (t, draft, mentions, original) = (target, ui.editDraft, ui.editMentions, ui.editOriginal)
        guard draft != original else { return cancelCommentEdit() }
        guard let edit = ui.commentEdit.save(draft, mentions: mentions, over: editedComment ?? c.body) else { return }
        ui.editingCommentID = nil
        returnKeyboard()
        let clash = Clash()
        func put(_ body: ADFNode) -> (inout [Comment]) -> Void {
            { all in all.indices.filter { all[$0].id == c.id }.forEach { all[$0].body = body } }
        }
        // Here, not in the task: the editor closed in this frame, over the text from before the edit.
        let write = change(\.thread, c.id, put(edit.edited)) { client in
            try await clash.noting { try await client.updateComment(key, id: c.id, edit) }
        }
        Task {
            let saved = await write.value
            if let current = clash.current {
                session.announce([t]) { issue in
                    guard var all = issue.thread else { return }
                    put(current)(&all)
                    issue.thread = all
                }
            }
            // As a failed description save: an editor opened there since keeps its text.
            let open = Drafts.shared[t]
            guard !saved, jira?.account.cacheAccess.isRemoved == false, open.editingComment == nil || open.edit == draft
            else { return }
            Drafts.shared.update(t) {
                ($0.editingComment, $0.edit, $0.editMentions, $0.editOriginal) = (c.id, draft, mentions, original)
                $0.editBase = edit.base
            }
            if !store.paused, store.key == t.key, store.account == t.accountID { unstash(refused: true) }
        }
    }

    /// Quick Look for a file of the issue on screen, once it is down: not over another issue the page moved on to.
    private func opening() -> (URL) -> Void {
        let shown = store.displayed
        return { url in
            guard store.displayed == shown else { return }
            ui.previewing = store
            store.previewURL = url
        }
    }

    private func preview(_ a: Attachment) {
        guard let c = jira?.client else { return }
        let open = opening()
        Task { if let url = await AttachmentOpener.download(a, client: c) { open(url) } }
    }

    private func saveAs(_ a: Attachment) {
        if let c = jira?.client { AttachmentOpener.saveAs(a, client: c) }
    }

    private func attachFiles() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        guard panel.runModal() == .OK else { return }
        upload(urls: panel.urls)
    }

    private func upload(urls: [URL]) {
        upload(urls.filter(\.isFileURL).map { PastedImage(source: .file($0), name: $0.lastPathComponent) })
    }

    /// Every tile at once, the files one after another. One Jira refuses takes its own tile back; the rest go on, and
    /// the issue and the list are asked for once, after the last.
    private func upload(_ files: [PastedImage]) {
        let (key, me) = (key, jira?.me)
        // By name, as Jira lists them: Finder hands over a selection in any order, and the refresh moved its tiles.
        let files = files.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        var before: Task<Bool, Never>?
        for (n, file) in files.enumerated() {
            let name = file.name
            let sent = Sent(
                Attachment(
                    id: PendingID.new(), filename: name,
                    mimeType: UTType(filenameExtension: (name as NSString).pathExtension)?.preferredMIMEType,
                    size: file.size, content: URL(filePath: name), thumbnail: nil, created: .now, author: me),
                among: store.issue?.fields.attachment ?? []
            ) { $0.filename == name && $0.author?.accountId == me?.accountId }
            let land = landing(sent, in: \.fields.attachment)
            let more = n < files.count - 1
            before = change(\.fields.attachment, sent.draft.id, ordered: false, more: more, { sent.show(in: &$0) }) {
                [before] client in
                _ = await before?.value
                await land(try await client.uploadAttachment(key, data: try await file.bytes(), filename: name).first)
            }
        }
    }

    private func pasteAttachment() {
        let pb = NSPasteboard.general
        if let urls = pb.readObjects(forClasses: [NSURL.self]) as? [URL], !urls.isEmpty {
            upload(urls: urls)
            return
        }
        guard let image = PastedImage.read() else { return }
        upload([image])
    }

    /// For composers: the pasted image becomes an attachment, and the draft links to it.
    private func uploadPasted(_ data: Data, _ name: String) async throws -> URL {
        guard let jira else { throw CancellationError() }
        let id = OutgoingWrites.shared.begin([key], owner: jira.account.writeOwner)
        let uploaded: [Attachment]
        do {
            defer { OutgoingWrites.shared.end(id) }
            uploaded = try await jira.client.uploadAttachment(key, data: data, filename: name)
        }
        // The page may show another issue by now (↓ during a large upload): loading this one pulled it back.
        if store.holds(jira, key) { await store.load(jira, key: key, full: false) }
        guard let url = uploaded.first?.content else { throw CancellationError() }
        return url
    }
}

// MARK: - Pieces

private struct PostLabel: View {
    let action: LocalizedStringKey
    let account: String?

    var body: some View {
        if let account {
            (Text(action) + Text(verbatim: " · \(account)")).lineLimit(1).help(Text(verbatim: account))
        } else {
            Text(action)
        }
    }
}

/// Follows the comment draft, so a change to it re-evaluates this small view and not the whole issue page.
struct CommentComposer: View {
    let target: IssueTarget
    var destination: String?
    let access: Account.CacheAccess
    let disabled: Bool
    let focusRequest: Int
    /// Whether the box is there for such a request, asked once it is on the page: a window's next issue is drawn before
    /// the page forgets the last one's (CON-508).
    var asked: @MainActor () -> Bool = { false }
    let uploadImage: (Data, String) async throws -> URL
    var onStart: () -> Void = {}
    var onCollapse: () -> Void = {}
    /// Shows the comment and posts it; true once Jira has it.
    let send: (ADFNode) -> Task<Bool, Never>
    /// A pristine box can follow the selection. After first use the editor belongs to one issue at a time,
    /// including its undo history and any uploads. The first use itself must not replace the focused editor.
    @State private var firstUse: IssueTarget?
    /// Its own, not the page's: ⌘↩ is on the button only while the box has the keyboard, and the page's focus changing
    /// draws no part of the page again.
    @FocusState private var focused: Bool

    var body: some View {
        @Bindable var draft = Drafts.shared.live(target)
        func keep(_ text: String) {
            guard !access.isRemoved else { return }
            used()
            Drafts.shared.keep(target) { ($0.comment, $0.commentMentions) = (text, draft.mentions) }
        }
        return Composer(
            text: Binding(get: { draft.text }, set: keep), mentions: $draft.mentions, draft: draft,
            placeholder: "Add a comment…  ⌘↩ to send", minHeight: 44,
            uploadImage: uploadImage, focus: $focused, focusRequest: focusRequest,
            actions: AnyView(
                HStack(spacing: 10) {
                    let empty = draft.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    if !empty {
                        DraftActions(
                            focused: focused,
                            collapse: {
                                Composer.handOverTyping()
                                onCollapse()
                            }
                        ) {
                            Drafts.shared.discardMessage(target, root: nil)
                        }
                    }
                    Button(action: post) { PostLabel(action: "Comment", account: destination) }
                        .glassButton(prominent: true)
                        .keyboardShortcut(focused ? KeyboardShortcut(.return, modifiers: .command) : nil)
                        .disabled(empty || disabled || Drafts.shared.sending.contains(target))
                }),
            keep: keep, onUse: used
        )
        .id(firstUse == nil || firstUse == target ? nil : target)
        .focusSoon($focused, if: asked())
    }

    private func used() {
        onStart()
        if firstUse == nil { firstUse = target }
    }

    private func post() {
        let draft = Drafts.shared.live(target)
        let (text, named) = (draft.latest, draft.mentions)
        let body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !access.isRemoved,
            !body.isEmpty, !disabled, !Drafts.shared.sending.contains(target)
        else { return }
        let t = target
        Drafts.shared.send(t, text: text, mentions: named)  // empties its boxes
        let write = send(ADFNode.document(markdown: body, mentions: named))
        // `focused` follows by itself. Set here, SwiftUI took the keyboard off the list again a moment later (CON-508).
        if focused { NSApp.keyWindow?.focusList() }
        Task {
            let saved = await write.value
            if !access.isRemoved { Drafts.shared.sent(t, ok: saved) }
        }
    }
}

/// What a key acts on, on the issue page.
private enum PageTarget: Hashable {
    case summary, description, status, priority, assignee, labels, composer
    /// The preview column's card of status, assignee, priority and reporter, a lazy grid.
    case fields
}

/// The soft edge under the toolbar, and in the preview column the toolbar's band once content has scrolled under it.
/// A window does without the watch: watched, the scroll position ran through SwiftUI's graph on every frame of a
/// scroll. The flag is this modifier's own state: as the page's, the first scroll from the top re-rendered the page.
private struct ScrolledWatch: ViewModifier {
    let on: Bool
    @State private var scrolled = false
    @ViewBuilder func body(content: Content) -> some View {
        if on {
            content.softScrollEdge(band: scrolled).onScrollGeometryChange(for: Bool.self) {
                $0.contentOffset.y + $0.contentInsets.top > 1
            } action: {
                scrolled = $1
            }
        } else {
            content.softScrollEdge()
        }
    }
}

/// Whether the labels row is too near the window's bottom for its editor to open below it. A class, as `PageReveal`
/// is: as state it flipped while the row passed mid-scroll, and every flip re-rendered the page.
@MainActor private final class LabelsSide {
    var low = false
}

/// Loads the page, and again for Refresh or a write to its issue in any window; takes a change announced from
/// elsewhere. A view of its own, as `IssueKeyMonitor` is: read by the page's body, `writeTicks` and issue announcements
/// re-rendered every open page on every write to any issue, and the scene's phase the whole page as its window
/// opened, closed or came back.
private struct PageLoader: View {
    let target: IssueTarget
    let store: IssueDetailStore
    @Environment(IssueListStore.self) private var list: IssueListStore?
    @Binding var ownLoad: String
    @Environment(Session.self) private var session
    @Environment(\.jira) private var jira
    @Environment(\.scenePhase) private var scenePhase
    @State private var checks = 0
    @State private var checkChildren = false
    @State private var answered = 0
    /// When a page with nothing to show loads again by itself, and when it last did.
    @State private var due: ContinuousClock.Instant?
    @State private var reloaded: ContinuousClock.Instant?
    /// It has asked for its issue, and has nothing to show.
    private var isEmpty: Bool { store.displayed == target && !store.hasIssue && !store.paused }
    private var loadID: String? {
        store.paused
            ? nil : "\(target.accountID)|\(target.key)|\(session.reloadTick)|\(session.writeTicks[target.key] ?? 0)"
    }

    var body: some View {
        Color.clear
            // The ages on a page in sight move on with the clock (CON-515). One from Drafts counts Jira's first answer.
            .background {
                TimelineView(.everyMinute) { now in
                    Color.clear.onChange(of: now.date) {
                        if !store.paused, !store.fromDrafts || store.shown > 0 { store.shown += 1 }
                    }
                }
            }
            .onChange(of: list?.previewRefreshesAsked) {
                if let jira { Task { await store.refreshIssue(jira, key: target.key) } }
            }
            .onReceive(session.issueChanges) { c in
                if c.targets.contains(target) { store.apply(c) }
            }
            // Whichever request got through first: a page with nothing to show does not wait for the next round.
            // At that round's pace at most: an answer to the page's own other requests counts as one that got through,
            // and with the issue alone lost on the way each of them loaded the page anew.
            .onReceive(Connectivity.shared.reconnected) { host in
                if host == jira?.host, isEmpty { due = max(.now, reloaded.map { $0 + .seconds(20) } ?? .now) }
            }
            // No round follows a request lost while the site answers others. A busy Mac hears of one from before the site
            // was back only after that: it must not put off the load due at once.
            .onChange(of: store.lost) {
                guard let next = store.lost.map({ $0 + .seconds(20) }) else { return }
                due = min(due ?? next, next)
            }
            .task(id: due) {
                guard let due else { return }
                try? await Task.sleep(until: due, clock: .continuous)
                guard !Task.isCancelled else { return }
                self.due = nil
                guard isEmpty, let jira, jira.account.oauth == nil || NSApp.isActive,
                    !Connectivity.shared.offlineHosts.contains(jira.host)
                else { return }
                reloaded = .now
                Task { await store.load(jira, key: target.key) }
            }
            // A write to this issue in another window bumps its tick, so this page follows it.
            .task(id: [loadID, "\(ObjectIdentifier(store))"]) {
                if let loadID, let jira, !store.holds(jira, target.key) || loadID != ownLoad {
                    await store.load(jira, key: target.key)
                }
            }
            // SwiftUI can reopen a closed main window from the background without running its task again.
            .onChange(of: scenePhase) { old, new in
                if old == .background, new != .background, store.issue != nil, store.asking != target, let jira,
                    jira.account.oauth == nil
                {
                    Task { await store.load(jira, key: target.key) }
                }
            }
            .modifier(
                WindowRefresh(
                    surface: .issue, hasOAuth: jira?.account.oauth != nil, cycle: loadID.map { "\($0)|\(checks)" },
                    manual: store.manualRefreshes
                ) { scope in
                    guard let jira, scope.includes(jira.account), !store.paused else { return }
                    checkChildren = scope.returning
                    checks += 1
                }
            )
            .task(id: [loadID, "\(ObjectIdentifier(store))", "\(checks)"]) {
                guard checks != answered else { return }
                answered = checks
                guard loadID != nil, let jira, jira.account.oauth == nil || NSApp.isActive,
                    !Connectivity.shared.offlineHosts.contains(jira.host)
                else { return }
                await store.check(jira, key: target.key, children: checkChildren)
            }
    }
}

/// "3 minutes ago". A view of its own, as `PageLoader` is: a page laid out ahead comes on screen with its ages as of now,
/// and nothing else of it drawn again.
struct AgeText: View {
    let date: Date
    /// As of the last pass of the page's part: a new one brings the text up to date too.
    let age: String
    let store: IssueDetailStore

    var body: some View {
        let _ = store.shown
        Text(relativeTime(date))
    }
}

/// A title leaving or arriving: a few points of travel, a little blur, and a fade.
private struct CrumbStep: ViewModifier {
    let dx: CGFloat
    let away: Bool
    func body(content: Content) -> some View {
        // The travel as a drawing effect: a toolbar item applied `.offset` at once, so the old title jumped its 10 pt
        // in one frame and only then blurred out where it landed.
        content.visualEffect { [away, dx] c, _ in c.offset(x: away ? dx : 0) }.blur(radius: away ? 3 : 0)
            .opacity(away ? 0 : 1)
    }
}

extension AnyTransition {
    @MainActor fileprivate static func crumb(_ dx: CGFloat) -> AnyTransition {
        Motion.reduced
            ? .opacity
            : .modifier(active: CrumbStep(dx: dx, away: true), identity: CrumbStep(dx: dx, away: false))
    }
}

/// One person's work on an issue: their entries in the order Jira lists them, and the time they add up to.
struct WorklogGroup: Identifiable {
    let id: String
    let author: JiraUser?
    var logs: [Worklog]
    var seconds: Int { logs.reduce(0) { $0 + $1.timeSpentSeconds } }

    /// By author, in the order each first appears.
    static func make(_ logs: [Worklog]) -> [WorklogGroup] {
        var groups: [WorklogGroup] = []
        for w in logs {
            let id = w.author?.accountId ?? w.author?.displayName ?? "unknown"
            if let i = groups.firstIndex(where: { $0.id == id }) {
                groups[i].logs.append(w)
            } else {
                groups.append(WorklogGroup(id: id, author: w.author, logs: [w]))
            }
        }
        return groups
    }
}

extension IssueDetailView: @MainActor Equatable {
    /// By the issue alone. Its closures can't be compared, so without this every render of the window around it
    /// (three per step along the trail) rebuilt the whole page. The closures reach only `@State` and bindings, which
    /// an older copy still reads and writes live. `forward` and `back` change only with the target, but a pass
    /// before it: the window's own state updates first, its scene value a pass later.
    static func == (a: Self, b: Self) -> Bool {
        a.target == b.target && a.embedded == b.embedded && a.given === b.given
    }
}

/// Parent → key. A click on the parent opens it (⌘-click beside); a click on the key copies it. Not selectable
/// text: a double-click selected "CON" of "CON-7", and the parent is a link, not a quotation.
/// Built from one issue's `Heading` as a whole: the key, its parent and its icon change together. Read off a store that had
/// moved on, the new key showed beside the old issue's parent for as long as the new issue took to load.
private struct Crumb: View {
    @Environment(Session.self) private var session
    @Environment(\.jira) private var jira
    let issue: Issue.Heading?
    /// Shown while there is no issue yet.
    let key: String
    let open: (String) -> Void
    /// The account's ticket after the key. Without it VoiceOver still says the account, with the key (CON-589).
    var ticket = true
    /// The key was just copied; a tick shows beside it for a moment.
    @State private var copied = false

    var body: some View {
        let key = issue?.key ?? self.key
        let account = session.accounts.count > 1 ? jira : nil
        HStack(spacing: 6) {
            if let p = issue?.parent {
                Button {
                    open(p.key)
                } label: {
                    // The same gap as between the issue's own icon and key: a parent keeps its look when it becomes
                    // the title one step back.
                    HStack(spacing: 6) {
                        RemoteImage(url: p.fields.issuetype?.iconUrl).frame(width: 14, height: 14)
                        Text(p.key).monospaced()  // the key alone: the summary is in the tooltip and on the parent field
                    }
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(verbatim: "\(p.key) \(p.fields.summary)"))
                .help("\(p.fields.summary)\n\(String(localized: "Open \(p.key); ⌘-click for a new window"))")
                Image(systemName: "chevron.forward").font(.caption2.weight(.bold)).foregroundStyle(.tertiary)
                    .accessibilityHidden(true)  // a separator, not "Forward"
            }
            // Decorative: the Type field names the type, and in a toolbar the icon's label became the copy button's.
            RemoteImage(url: issue?.icon, placeholder: "circle").frame(width: 14, height: 14)
                .accessibilityHidden(true)
            Button {
                copyToPasteboard(key)
                withAnimation(.easeOut(duration: 0.15)) { copied = true }
                Task {
                    try? await Task.sleep(for: .seconds(1.2))
                    withAnimation(.easeOut(duration: 0.3)) { copied = false }
                }
            } label: {
                Text(key).monospaced().contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Copy \(key)")
            .accessibilityValue(ticket ? "" : account?.title ?? "")
            .help("Click to copy \(key)")
            if let account, ticket {
                SiteBadge(name: account.title, color: account.color).frame(maxWidth: 140).fixedSize()
                    .padding(.leading, 4)
            }
        }
        // The tick hangs off the end, keeping the key and toolbar still.
        .overlay(alignment: .trailing) {
            if copied {
                Image(systemName: "checkmark").font(.caption.weight(.bold)).foregroundStyle(.green)
                    .offset(x: 18).transition(.opacity)
                    .accessibilityLabel("Copied")
            }
        }
        .font(.callout).foregroundStyle(.secondary)
        .fixedSize()  // two keys and two icons: never "CON…"
    }
}

/// A window's title: the crumb, with Back before it once there is somewhere to go back to. One item, so Back can
/// arrive and leave with the title's motion instead of shoving it sideways in a single frame. A view of its own
/// with its own state, so a step re-renders the title alone, not the page.
private struct WindowTitle: View {
    let issue: Issue.Heading?
    let key: String
    let back: (() -> Void)?
    let forward: Bool
    let open: (String) -> Void
    /// The issue the title shows: it follows `issue` only once the next issue's page is on screen.
    @State private var shown: Issue.Heading?
    /// Whether that title carries a Back: set with it, so Back comes and goes with the title it belongs to.
    @State private var hasBack = false

    var body: some View {
        // A step along the trail: the old title, with its Back, blurs out a few points towards where it went, then
        // the new one blurs in from the side it came from. Back belongs to the title it came with, so it arrives and
        // leaves with it, and nothing ever slides under anything: the toolbar resizes its item at once, which put a
        // sliding title under a fading Back.
        let title = shown ?? issue
        ZStack(alignment: .leading) {
            HStack(spacing: 10) {
                if hasBack { GlassBackButton { back?() } }
                Crumb(issue: title, key: key, open: open)
            }
            .id("\(title?.key ?? key)|\(hasBack)")
            .transition(
                .asymmetric(
                    insertion: .crumb(forward ? 10 : -10).animation(.smooth(duration: 0.22).delay(0.09)),
                    removal: .crumb(forward ? -10 : 10).animation(.easeIn(duration: 0.09))))
        }
        .frame(height: 36)  // Back's height either way, so nothing shifts up or down
        .padding(.trailing, 28)  // room for the "copied" tick, which hangs off the key's end
        .padding(.leading, 4)
        // One element holding the three: in a toolbar item, every child read out the first one's label, so the
        // key button was "QA-18 [QA] Parent" too.
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(verbatim: title?.key ?? key))
        .onChange(of: issue, initial: true) {
            guard let issue else { return }
            let b = back != nil
            // A step to another issue. Started in the update that builds the next page, which blocks the main thread
            // on a long issue, the animation spent its time inside that frame and only its last few frames showed.
            // One turn later the page is on screen and the title moves in light frames.
            if let shown, shown.key != issue.key {
                Task {
                    self.shown = issue
                    hasBack = b
                }
            } else {
                shown = issue
                hasBack = b
            }
        }
    }
}

/// The window toolbar's Back, drawn inside the title item so it can move with the title: a glass circle.
private struct GlassBackButton: View {
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Image(systemName: "chevron.backward").font(.system(size: 14, weight: .semibold))
                .frame(width: 36, height: 36).contentShape(.circle)
        }
        .buttonStyle(.plain)
        .modifier(GlassCircle())
        .help("Back to the previous issue (⌘[)")
        .keyboardShortcut("[", modifiers: .command)
        .accessibilityLabel("Back")
    }
}

private struct GlassCircle: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 26, *) {
            content.glassEffect(.regular.interactive(), in: .circle)
        } else {
            content.background(.regularMaterial, in: .circle)
        }
    }
}

/// The symbol `progress.indicator` with its variable colour running round it, as `symbolEffect` draws it, but turned by
/// the window server. As a symbol effect each frame of it was drawn on the main thread, which then waited until the last
/// one was on screen: for as long as a write ran, a key was answered up to two frames late (CON-349).
struct BusySymbol: NSViewRepresentable {
    let on: Bool
    @Environment(\.font) private var font
    @Environment(\.imageScale) private var scale
    @Environment(\.appearsActive) private var active
    func makeNSView(context: Context) -> BusySymbolView { BusySymbolView() }
    func updateNSView(_ v: BusySymbolView, context: Context) {
        (v.font, v.scale, v.active) = (font, scale, active)
        v.draw()
        v.on = on
    }
}

final class BusySymbolView: NSView {
    // How SwiftUI draws the symbol here.
    var font: Font?
    var scale = Image.Scale.medium
    var active = true
    var on = false {
        didSet {
            guard on != oldValue else { return }
            isHidden = !on
            if on { turn() } else { spokes.forEach { $0.removeAllAnimations() } }
        }
    }
    private let spokes = (0..<8).map { _ in CALayer() }

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        isHidden = true
        for l in spokes {
            l.opacity = Self.dim
            layer?.addSublayer(l)
        }
    }
    required init?(coder: NSCoder) { fatalError() }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func layout() {
        super.layout()
        still { $0.frame = bounds }
    }
    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        draw()
    }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        draw()
    }

    private func still(_ change: (CALayer) -> Void) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        spokes.forEach(change)
        CATransaction.commit()
    }

    private struct Look: Hashable {
        let font: Font?
        let scale: Image.Scale
        let pixels: CGFloat
        let ink: CGColor
    }
    private var look: Look?
    private static var drawn: [Look: [CGImage]] = [:]

    func draw() {
        guard let pixels = window?.backingScaleFactor else { return }
        // As the toolbar's other symbols: the label's colour, faint behind another window.
        var ink = CGColor.black
        effectiveAppearance.performAsCurrentDrawingAppearance {
            ink = (active ? NSColor.labelColor : .tertiaryLabelColor).cgColor
        }
        let look = Look(font: font, scale: scale, pixels: pixels, ink: ink)
        guard look != self.look else { return }
        self.look = look
        let images = Self.drawn[look] ?? Self.spokes(look)
        Self.drawn[look] = images
        var next = images.makeIterator()
        still { $0.contents = next.next() }
    }

    /// The symbol in eight, by the eighth of the circle round each spoke: the first at twelve o'clock, on clockwise.
    private static func spokes(_ look: Look) -> [CGImage] {
        let symbol = ImageRenderer(
            content: Image(systemName: "progress.indicator").font(look.font).imageScale(look.scale)
                .foregroundStyle(Color(cgColor: look.ink)))
        symbol.scale = look.pixels
        guard let whole = symbol.cgImage else { return [] }
        let box = CGRect(x: 0, y: 0, width: whole.width, height: whole.height)
        return (0..<8).compactMap { k in
            guard
                let ctx = CGContext(
                    data: nil, width: whole.width, height: whole.height, bitsPerComponent: 8, bytesPerRow: 0,
                    space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else { return nil }
            let (c, a) = (CGPoint(x: box.midX, y: box.midY), .pi / 2 - CGFloat(k) * .pi / 4)
            ctx.move(to: c)
            ctx.addArc(center: c, radius: box.width, startAngle: a + .pi / 8, endAngle: a - .pi / 8, clockwise: true)
            ctx.clip()
            // Turned over: the renderer fits the symbol to the pixels from the bottom up, a toolbar from the top down.
            // As it came, it stood a pixel too high at 1x, with the soft edge of each spoke on the wrong side.
            ctx.translateBy(x: 0, y: box.height)
            ctx.scaleBy(x: 1, y: -1)
            ctx.draw(whole, in: box)
            return ctx.makeImage()
        }
    }

    // `symbolEffect`'s own times and opacities, read off its frames: every spoke fades to `dim` as it starts, then one
    // after another lights up and fades again.
    private static let dim: Float = 0.301
    private static let fade: [Float] = [1, 0.978, 0.93, 0.855, 0.76, 0.655, 0.549, 0.455, 0.374, 0.322, 0.301]
    private static let light: [Float] = [
        0.301, 0.37, 0.569, 0.773, 0.935, 1, 0.995, 0.986, 0.977, 0.963, 0.94, 0.917, 0.884, 0.861, 0.829, 0.796, 0.759,
        0.722, 0.683, 0.648, 0.611, 0.579, 0.532, 0.5, 0.468, 0.44, 0.407, 0.38, 0.356, 0.338, 0.319, 0.31, 0.301,
        0.301,
        0.301, 0.301, 0.301, 0.301, 0.301, 0.301, 0.301,
    ]

    private func turn() {
        let turn = 0.784
        for (k, spoke) in spokes.enumerated() {
            let now = spoke.convertTime(CACurrentMediaTime(), from: nil)
            let fade = CAKeyframeAnimation(keyPath: "opacity")
            (fade.values, fade.duration, fade.beginTime) = (Self.fade, 0.335, now)
            let light = CAKeyframeAnimation(keyPath: "opacity")
            (light.values, light.duration, light.repeatCount) = (Self.light, turn, .infinity)
            light.beginTime = now + 0.43 + turn * Double(k) / 8
            spoke.add(fade, forKey: "fade")
            spoke.add(light, forKey: "light")
        }
    }
}

/// A part of the issue page, drawn again when something it reads changes: a field of the issue (`ShownIssue`), the
/// store, the page's `PageState`, or `also`, which carries what the page holds in properties of its own (a focus, a
/// default). The parts around it stay as they are. Read in the page's body, every field made every card, menu and
/// button of the page anew: 30 ms for a W (CON-349).
private struct Part<Also: Equatable, Content: View>: View, @MainActor Equatable {
    let page: IssuePage
    let state: AccountState?
    let also: Also
    let content: @MainActor (IssuePage) -> Content
    // No `.equatable()`: its wrapper is one view to a stack, and an empty part (no subtasks) then took a gap. SwiftUI
    // compares by `==` without it, as this holds references.
    var body: some View { content(page) }
    /// Not by `content`: every part has one of its own, and the same at every pass.
    static func == (a: Self, b: Self) -> Bool { a.page == b.page && a.state === b.state && a.also == b.also }
}

extension Issue {
    /// What a title shows of its issue.
    fileprivate struct Heading: Equatable {
        let key: String
        let parent: IssueRef?
        let icon: URL?
    }
    fileprivate var heading: Heading { Heading(key: key, parent: fields.parent, icon: fields.issuetype.iconUrl) }
    /// A row from a list has the summary and status but no description or comments yet.
    fileprivate var isPartial: Bool { fields.comment == nil }
}

/// Rows built as they come into the window: an epic's thousand held the page for over a second. All at once for
/// VoiceOver, which finds only the rows that are built.
private struct LazyRows<Rows: View>: View {
    @ViewBuilder let rows: Rows
    @Environment(\.accessibilityVoiceOverEnabled) private var spoken
    var body: some View {
        if spoken {
            VStack(alignment: .leading, spacing: 0) { rows }
        } else {
            LazyVStack(alignment: .leading, spacing: 0) { rows }
        }
    }
}

/// A small spinner that shows only once a wait has lasted: the full record of an issue usually lands within a
/// few frames, and a spinner that flashes for 40 ms reads as a glitch. Its space is kept, so nothing moves.
private struct DelayedSpinner: View {
    var size: ControlSize = .small
    @State private var shown = false
    var body: some View {
        ProgressView().controlSize(size).opacity(shown ? 1 : 0).accessibilityHidden(!shown)
            .task {
                try? await Task.sleep(for: .milliseconds(300))
                withAnimation(.easeOut(duration: 0.15)) { shown = true }
            }
    }
}
