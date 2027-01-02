import AppKit
import SFGiant
import SwiftUI

/// One row of a list: the issue and the account it came from. A class: every pass over a list of thousands (its
/// merge, its nesting, each refresh's comparison) copied each row's whole issue, and a row the pass did not change
/// is the same object, so the comparison skips it.
final class ListRow: Identifiable, Sendable {
    let issue: Issue
    let state: AccountState
    /// Made once: every pass over the list (its diff, the nesting, each row) asked for it, a UUID printed each time.
    let id: String
    /// An epic keeps its Jira ID when it moves to another project. Subtask disclosures are temporary.
    let foldID: String
    init(issue: Issue, state: AccountState) {
        (self.issue, self.state, id) = (issue, state, "\(state.id)|\(issue.key)")
        foldID = issue.isEpic ? "\(state.id)|epic|\(issue.id)" : id
    }
    var target: IssueTarget { IssueTarget(accountID: state.id, key: issue.key) }
}

struct DisplayRow: Identifiable, Equatable {
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.row === rhs.row && lhs.continues == rhs.continues
            && lhs.children.elementsEqual(rhs.children, by: { $0 === $1 })
    }

    var row: ListRow
    var children: [ListRow] = []
    /// One entry per visible ancestor. A later sibling at that level keeps its line
    /// going through this row, including when this row is itself a subtask.
    var continues: [Bool] = []
    var depth: Int { continues.count }
    static let indent: CGFloat = 24
    var indentation: CGFloat { CGFloat(depth) * Self.indent }
    var id: String { row.id }
    var parentCrumb: IssueRef? { depth == 0 ? row.issue.fields.parent : nil }

    /// The set records departures from the defaults. Epics start open, subtasks folded.
    func isOpen(_ toggled: Set<String>) -> Bool { row.issue.isEpic != toggled.contains(row.foldID) }

    static func nest(
        _ rows: [ListRow], toggled: Set<String>, sort: ListFilters.Sort, stale: Set<String> = []
    ) -> [DisplayRow] {
        let present = Dictionary(rows.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var children: [String: [ListRow]] = [:]
        var top: [ListRow] = []
        func level(_ row: ListRow) -> Int {
            let type = row.issue.fields.issuetype
            return type.isSubtask ? -1 : type.hierarchyLevel ?? 0
        }
        for r in rows {
            // Require a higher level even with stale cache data: no self links or cycles.
            if let key = r.issue.fields.parent?.key, let parent = present["\(r.state.id)|\(key)"],
                level(parent) > level(r)
            {
                children[parent.id, default: []].append(r)
            } else {
                top.append(r)
            }
        }

        // Updated order follows the latest activity in the whole branch, folded or not.
        // Ties and all other sorts keep Jira's order within each set of siblings.
        func latest(_ r: ListRow) -> Date {
            var date = r.issue.fields.updated ?? .distantPast
            if let kids = children[r.id] {
                for child in kids where !stale.contains(child.id) { date = max(date, latest(child)) }
            }
            return date
        }
        func ordered(_ siblings: [ListRow]) -> [ListRow] {
            guard sort.field == .updated, siblings.count > 1 else { return siblings }
            var above = sort.descending ? Date.distantFuture : .distantPast
            let dated = siblings.map { r -> (row: ListRow, date: Date) in
                // An edit that took a selected row out of the list must not move it to the top (CON-245).
                if stale.contains(r.id) { return (r, above) }
                above = r.issue.fields.updated ?? .distantPast
                return (r, latest(r))
            }
            return dated.sorted { sort.descending ? $0.date > $1.date : $0.date < $1.date }.map(\.row)
        }
        var out: [DisplayRow] = []
        out.reserveCapacity(rows.count)
        func append(_ r: ListRow, continues: [Bool]) {
            let d = DisplayRow(row: r, children: children[r.id] ?? [], continues: continues)
            out.append(d)
            guard !d.children.isEmpty, d.isOpen(toggled) else { return }
            let kids = ordered(d.children)
            // Share the same guides across all but the last sibling.
            let through = continues + [true]
            for child in kids.dropLast() { append(child, continues: through) }
            if let last = kids.last { append(last, continues: continues + [false]) }
        }
        for r in ordered(top) { append(r, continues: []) }
        return out
    }
}

/// A list as `IssueListStore.load` tells lists apart: the accounts it spans and its JQL, the order included. A typed
/// search is a list too, but none whose place is kept (see `ScrollMemory`).
struct ListKey: Hashable, Codable, Sendable {
    /// Without the sidebar's order: the rows do not follow it, so a list stays itself as an account is dragged there.
    var accounts: Set<UUID>
    var jql: String
    var typed = false
}

@MainActor @Observable
final class IssueListStore {
    var expandedSearch = false
    /// Only a press on a pencil asks the preview to scroll and take the keyboard.
    var draftRequest: IssueTarget?
    private static let collapsedEpics = "collapsedEpics"
    private let defaults: UserDefaults
    private var folds: Set<String>
    private var searchFolds: Set<String> = []
    var toggled: Set<String> { shown.text.isEmpty ? folds : searchFolds }

    init(defaults: UserDefaults = .conductor) {
        self.defaults = defaults
        folds = Set(defaults.stringArray(forKey: Self.collapsedEpics) ?? [])
    }

    func toggleFold(_ row: ListRow) {
        let id = row.foldID
        guard shown.text.isEmpty else {
            searchFolds.formSymmetricDifference([id])
            return
        }
        folds.formSymmetricDifference([id])
        guard row.issue.isEpic else { return }
        // Change just this epic. Another window may have folded a different one since this list opened.
        var saved = Set(defaults.stringArray(forKey: Self.collapsedEpics) ?? [])
        if folds.contains(id) { saved.insert(id) } else { saved.remove(id) }
        defaults.set(Array(saved), forKey: Self.collapsedEpics)
    }

    var rows: [ListRow] = [] { didSet { nested = nil } }
    /// `DisplayRow.nest` of `rows`, until they, the unfolded parents or the order change: the body, each arrow press
    /// and each fold asked for it again, a pass over every row each time.
    @ObservationIgnored private var nested: (toggled: Set<String>, sort: ListFilters.Sort, rows: [DisplayRow])?
    /// In the order of the list the rows are of (`shown`): from a click on another list to its rows landing, the
    /// chips have its order already, and the rows on screen sorted by it moved for a few frames.
    func displayRows(toggled: Set<String>) -> [DisplayRow] {
        let (rows, sort) = (rows, shown.sort)  // read either way: the caller redraws when they change
        if let n = nested, n.toggled == toggled, n.sort == sort { return n.rows }
        let out = DisplayRow.nest(rows, toggled: toggled, sort: sort, stale: stale)
        nested = (toggled, sort, out)
        return out
    }
    /// Ids of selected rows a reload no longer brings (an edit took them out of the list): they stay where they
    /// were, greyed, until the selection leaves them, so the preview's issue keeps its place for the arrows.
    private(set) var stale: Set<String> = [] { didSet { nested = nil } }
    /// The list's selection, as `keep` was last told.
    private var kept: Set<IssueTarget> = []
    /// Issues with a write on its way to Jira.
    private(set) var pending: [IssueTarget: Int] = [:]
    func begin(_ targets: [IssueTarget]) {
        for t in targets { pending[t, default: 0] += 1 }
    }
    func end(_ target: IssueTarget) -> Bool {
        guard let n = pending[target] else { return false }
        pending[target] = n > 1 ? n - 1 : nil
        return n == 1
    }
    /// The row under the pointer, the one with tooltips. Not watched: read by every row, a pointer crossing one row's
    /// border redrew them all; the table shows the two rows it changes again (see `IssueTable.Coordinator.hover`).
    @ObservationIgnored var hovered: String?
    /// The row a held ↓ or ↑ is on, ahead of the window's selection and its preview (see `IssueListView.step`). Read
    /// by the rows alone: the toolbar, the chips and the page sit out the steps.
    var travelling: IssueTarget?

    /// What another key does while ↓ or ↑ is held: Escape lets the row go; ↩, Space and an arrow act on it. Any other
    /// is used up: the page still shows the issue the hold began on, and I or a menu's key would have written to that
    /// one. Nil for the held arrow's own repeats.
    enum Travel { case escape, again, usedUp }
    static func keyWhileTravelling(_ e: NSEvent) -> Travel? {
        switch e.keyCode {
        case 125, 126: e.isARepeat ? nil : .again
        case 53: .escape
        case 36, 76, 49, 123, 124: .again
        default: .usedUp
        }
    }
    /// One account's share of the list: its rows so far and where its next page starts.
    private struct Page {
        let state: AccountState
        var rows: [ListRow] { didSet { ids = nil } }
        /// The part of the list (see `ListFilters.jqlParts`) the next page comes from, and the page's token.
        var part = 0
        var token: String?
        /// How many of `rows` this load fetched; the rest are the last load's, kept below them (see `fetchPage`).
        var fetched = 0 { didSet { ids = nil } }
        /// The ids of the rows fetched, as the last page left them; nil once anything else changed the rows. Made anew
        /// from the rows for every page, a long download hashed every row fetched so far again each page.
        var ids: Set<String>?
        /// More rows to load: a next page, or a part not started. A page not fetched yet (cached, or kept from the
        /// last load) is taken to have more when it is a full page, so the merge holds the same rows back.
        var more: Bool
        /// The rows run to the list's end, or to `cap`: fetched to there, or the whole list from disk. A refresh
        /// brings them up to date (see `sync`) rather than fetching them again.
        var full = false
        /// The rows are current from then on: when the download or the sync that brought them started, or the date
        /// of the whole list on disk. Nil before a download has started.
        var since: Date?
        fileprivate var saved: DiskCache.ListSnapshot?

        @MainActor mutating func saveWhole(_ name: String) {
            guard let since, !state.writes.hasPending else { return }
            let next = DiskCache.ListSnapshot(rows: rows, date: since)
            next.saveAsync(account: state.account, name: name, replacing: saved)
            saved = next
        }

        /// The file holds `rows` as of `date`, just read: saved as they are again (the first sync of every launch),
        /// only its date moves, where a list of five thousand was encoded and written whole, 8 MB of it.
        mutating func onDisk(_ rows: [ListRow], asOf date: Date?) {
            saved = date.map { DiskCache.ListSnapshot(rows: rows, date: $0) }
        }

        init(state: AccountState, rows: [ListRow], more: Bool? = nil, full: Bool = false, since: Date? = nil) {
            (self.state, self.rows, self.more, self.full, self.since) =
                (state, rows, more ?? (rows.count >= 50), full, since)
        }
        /// A refresh brings the rows up to date rather than fetching them: they are whole, run past the first page,
        /// and are known to be current from some time on.
        var syncs: Bool { full && more && since != nil }
    }
    /// Not watched: a page fetched again with the same rows (a reload refreshes them all) redrew the whole list.
    /// What the screen shows of them is `rows` and `hasMore`.
    @ObservationIgnored private var pages: [UUID: Page] = [:] {
        didSet {
            let more = pages.values.contains(where: \.more)
            if more != hasMore { hasMore = more }
            let all = !pages.values.contains { $0.more && !$0.full }
            if all != complete { complete = all }
            if all, endPending { endPending = false }
        }
    }
    /// The lists this store was on last, as they were left, the newest last. A list come back to is whole, on its
    /// place, in the pass that opens it: its first page from memory stood in for it until the disk gave the rest, a
    /// few frames later for a place past that page (see `ScrollMemory`).
    @ObservationIgnored private var left: [(key: ListKey, pages: [UUID: Page])] = []
    /// The list `pages` are of: ahead of `shownKey` while a list opens on a place it reads the disk for.
    @ObservationIgnored private var pagesOf: ListKey?
    private var query: (jql: String, parts: [String], cache: Bool)?
    private(set) var hasMore = false
    /// Every row of the list is here (up to `cap` an account): End can go to the last one.
    private(set) var complete = true
    /// End was pressed before every row was here: the spinner shows under the rows, and the list stays on it until
    /// the last row is in, then lands there.
    var endPending = false
    /// Rows fetched behind the screen since it last showed them (see `fill`).
    @ObservationIgnored private var unshown = false
    /// What the load under way was asked for (see `load`).
    @ObservationIgnored private var asked: AnyHashable?
    @ObservationIgnored private var refreshSeen = 0
    private(set) var refreshesAsked = 0
    private(set) var previewRefreshesAsked = 0

    func requestRefresh() {
        previewRefreshesAsked += 1
        if !isLoading { refreshesAsked += 1 }
    }

    /// The list whose whole copy on disk has been taken in (see `restoreWhole`).
    @ObservationIgnored private var restored: ListKey?

    /// Rows prefetched per account. Scrolling to them requests the next batch.
    static let cap = 5000
    /// How many issues the query matches on the server, every account summed: the last count from the cache until
    /// this load's own answers. Nil when no count is known yet.
    var total: Int?
    /// The subtitle's number: the rows once the whole list is loaded, else the server's count.
    var count: Int {
        let n = rows.count - stale.count
        guard let total, total > n else { return n }
        return query != nil && !hasMore && !isLoading ? n : total
    }
    /// The rows the count says are still to come while the list loads its pages, up to `cap` an account: the table
    /// keeps room for them (see `IssueTable.toCome`). None before the first rows, once all are here or the load
    /// stopped, or with no count.
    var toCome: Int {
        guard !complete, isLoading, !rows.isEmpty, let total else { return 0 }
        return max(0, min(total, Self.cap * pages.count) - (rows.count - stale.count))
    }
    /// True from the start: a new list is always about to load, and must not flash "No issues" first.
    var isLoading = true
    /// The next page is on its way: the only load that shows a spinner under rows already on screen.
    var isLoadingMore = false
    /// The last row that has been on screen. The spinner waits for it: the next page starts ten rows before the end,
    /// and a spinner row put in and taken out below the screen cost the table a pass over every row, twice a page.
    var lastShown: String?
    var error: String?
    /// The filters restrict nothing, which Jira refuses; the list explains instead of asking.
    var unbounded = false
    /// Jira rejected a typed query (half-written JQL, usually). Shown in the list, never as an alert.
    var queryError: String?
    private var generation = 0
    @ObservationIgnored private var editVersion = 0
    /// The query whose rows (cached or fresh) are on screen.
    private(set) var shownKey: ListKey?
    /// The filters whose rows are on screen.
    private(set) var shown = ListFilters() {
        didSet { if oldValue.text != shown.text { searchFolds.removeAll() } }
    }
    /// The list on screen in an order only Jira can give, until that order lands: the rows stay the old list's until
    /// then, in its nesting and on its place, so they move once (see `show`).
    @ObservationIgnored private var ordering: (key: ListKey, filters: ListFilters)?
    private var sort = ListFilters.Sort()

    /// One page of a query for one account, remembered as peeks for the issue page. With `cache` on, the rows that
    /// changed since the app last saw them go to Spotlight, and a first page is saved to disk unless `remembers` is
    /// off (a query no list opens). Shared by the list and the launch prefetch.
    static func fetch(
        jql: String, state: AccountState, nextPageToken: String? = nil, cache: Bool, size: Int = 50,
        remembers: Bool = true
    ) async throws -> SearchPage {
        let client = state.client
        guard state.accepts(client) else { throw CancellationError() }
        let page = try await client.search(
            jql: jql, nextPageToken: nextPageToken, maxResults: size, written: state.writes.recent)
        // The rows' icons and avatars from disk into memory on other threads, before any row is made: a row's first
        // layout read and decoded each on the main thread. One not on disk yet is still the row's to fetch.
        let urls = AccountState.imageURLs(page.issues, projects: [], me: nil)
        await Task.detached(priority: .userInitiated) { ImageCache.warm(urls, account: client.account) }.value
        guard state.accepts(client) else { throw CancellationError() }
        // Any change Jira makes moves `updated`: a row seen at the same one is already in Spotlight as it is.
        let changed = page.issues.filter { state.peek[$0.key]?.fields.updated != $0.fields.updated }
        for issue in page.issues { state.rememberRow(issue) }
        state.warmTransitions(page.issues)
        if cache {
            if nextPageToken == nil, remembers { remember(page.issues, jql: jql, state: state) }
            Spotlight.index(changed, account: state.account)
        }
        return page
    }

    /// A list's first page, kept in memory and on disk under its query for the next time it opens.
    static func remember(_ issues: [Issue], jql: String, state: AccountState) {
        let name = "list-" + DiskCache.hash(jql)
        state.lists[name] = issues
        DiskCache.saveAsync(issues, account: state.account, name: name)
    }

    /// One page's worth of a list made of parts: a part used up is followed at once by the next while the page is
    /// short, so the rows arrive together and nothing is added under them a moment later. The first page of a
    /// list of parts is cached whole, under the list's own query.
    static func pageWorth(
        _ parts: [String], part: Int, token: String?, state: AccountState, cache: Bool,
        size: Int = 50
    ) async throws -> (issues: [Issue], part: Int, token: String?) {
        var (issues, part, token) = ([Issue](), part, token)
        while true {
            // A part's own first page is not a list anyone opens: only the whole is cached, below.
            let page = try await fetch(
                jql: parts[part], state: state, nextPageToken: token, cache: cache, size: size,
                remembers: false)
            issues += page.issues
            token = page.isLast == true ? nil : page.nextPageToken
            guard token == nil, part + 1 < parts.count else { break }
            part += 1
            if issues.count >= size { break }
        }
        return (issues, part, token)
    }

    /// Fetches full details for the top rows in one request per account and saves each as `issue-KEY`,
    /// so opening one shows description and comments from disk. Rows unchanged since the last prefetch are skipped.
    static func prefetchDetails(_ rows: [ListRow]) {
        let stale = rows.prefix(50).filter { $0.state.prefetched[$0.issue.key] != $0.issue.fields.updated }
        for group in Dictionary(grouping: stale, by: \.state.id).values {
            guard let st = group.first?.state else { continue }
            Task { @MainActor in await st.fetchDetails(group.map(\.issue.key)) }
        }
    }

    /// Takes a change announced from elsewhere (a card moved on a board): the row shows it before any reload.
    func apply(_ c: Session.IssueChange) {
        edit(c.targets) { c.change?(&$0) }
    }

    /// On a single edit, check the key first. Building and hashing each target took milliseconds
    /// on a long list, once for its rows and again for the pages behind them.
    private func edit(_ targets: Set<IssueTarget>, _ change: (inout Issue) -> Void) {
        if targets.count == 1, let t = targets.first {
            edit({ $0.issue.key == t.key && $0.state.id == t.accountID }, change)
        } else if !targets.isEmpty {
            edit({ targets.contains($0.target) }, change)
        }
    }

    /// Changes issues in place, on screen and in the pages behind the screen, keeping their order until the next
    /// load re-sorts. A row left equal is not reassigned: nothing redraws for a change that reached no row. Only the
    /// rows `picks` names are copied and compared: every row's whole issue, the screen's and again the pages', made
    /// an edit two of the passes that took 11 ms on 2,500 rows (see `IssueTable.Coordinator.RowKey`).
    private func edit(_ picks: (ListRow) -> Bool, _ change: (inout Issue) -> Void) {
        func run(_ rows: inout [ListRow]) -> Bool {
            var changed = false
            for i in rows.indices where picks(rows[i]) {
                var issue = rows[i].issue
                change(&issue)
                guard issue != rows[i].issue else { continue }
                rows[i] = ListRow(issue: issue, state: rows[i].state)
                changed = true
            }
            return changed
        }
        var shown = rows
        if run(&shown) { replaceEditedRows(shown) }
        for (id, page) in pages {
            var page = page
            if run(&page.rows) {
                editVersion += 1
                pages[id] = page
            }
        }
    }

    /// A watch or assignment changes the issue, but leaves its branch and sort position intact.
    /// Only edits that preserve every input to DisplayRow.nest can reuse the current outline.
    private func replaceEditedRows(_ edited: [ListRow]) {
        let previous = rows
        let cached = nested
        rows = edited
        guard var outline = cached else { return }
        var changes: [ObjectIdentifier: ListRow] = [:]
        for i in edited.indices where previous[i] !== edited[i] {
            let old = previous[i].issue
            let new = edited[i].issue
            guard old.key == new.key, old.fields.parent?.key == new.fields.parent?.key,
                old.fields.issuetype == new.fields.issuetype, old.fields.updated == new.fields.updated
            else { return }
            changes[ObjectIdentifier(previous[i])] = edited[i]
        }
        // Replace the parent's copy too, even if the child itself is folded out of sight.
        for i in outline.rows.indices {
            if let row = changes[ObjectIdentifier(outline.rows[i].row)] { outline.rows[i].row = row }
            for j in outline.rows[i].children.indices {
                if let child = changes[ObjectIdentifier(outline.rows[i].children[j])] {
                    outline.rows[i].children[j] = child
                }
            }
        }
        nested = outline
    }

    /// A closed window cannot start another page from a response that was already in flight.
    func stopLoading() {
        generation += 1
        asked = nil
        isLoading = false
        isLoadingMore = false
        endPending = false
    }

    /// Reopen on the in-memory first pages during the window's initial layout. If even one
    /// account needs disk, or the reader was past page one, load gathers the right rows together.
    func reopen(_ f: ListFilters, accounts: [AccountState]) {
        guard generation == 0 || !isLoading, shownKey == nil, query == nil, f.isBounded, f.text.isEmpty else { return }
        let states = accounts.filter { f.includes($0.id) }
        let jql = f.jql
        let key = ListKey(accounts: Set(states.map(\.id)), jql: jql, typed: false)
        let place = ScrollMemory.place(key)
        guard !states.isEmpty, place?.deep != true else { return }
        let name = "list-" + DiskCache.hash(jql)
        var cached: [UUID: Page] = [:]
        for st in states {
            guard let issues = st.lists[name] else { return }
            let rows = issues.map { ListRow(issue: $0, state: st) }
            cached[st.id] = Page(state: st, rows: Self.showingEdits(rows, state: st))
        }
        if let anchors = place?.anchors, !anchors.isEmpty {
            let ids = cached.values.flatMap { $0.rows.map(\.id) }
            guard case .row = IssueTable.Coordinator.restored(anchors, in: ids) else { return }
        }
        unbounded = false
        sort = f.sort
        pages = cached
        pagesOf = key
        shownKey = key
        shown = f
        show(merged(), keep: false)
    }

    /// Loads the filters: one account with pagination, or every account merged in the chosen order.
    /// `request`: what the caller's task runs for. SwiftUI starts the list's task again with the same one while it
    /// puts the window together (75 ms into every launch): the load under way is that request's already, and started
    /// again it asked every site for its first page twice and showed the fresh rows that much later.
    /// `refresh`: a number that changes when the user asks for a refresh. VoiceOver hears what such a load changed,
    /// and nothing of the reloads that follow a write, which has its own sentence.
    func load(
        _ f: ListFilters, accounts: [AccountState], request: AnyHashable? = nil, refresh: Int = 0,
        automatic: WindowRefresh.Scope? = nil
    ) async {
        // A unified list keeps every account's pages. Only the accounts due on this tick go to Jira.
        let states = accounts.filter { f.includes($0.id) }
        let due = Set(states.filter { automatic?.includes($0.account) ?? true }.map(\.id))
        if automatic != nil {
            // A load already in flight is as fresh as a new one. Do not restart it on activation at launch.
            guard !isLoading, shown == f, query != nil, !due.isEmpty,
                shownKey?.accounts == Set(states.map(\.id))
            else { return }
        }
        let request = request.map { AnyHashable([$0, AnyHashable(accounts.map(\.id))]) }
        if let request, request == asked { return }
        let wanted = refresh != refreshSeen
        refreshSeen = refresh
        generation += 1
        let gen = generation
        asked = request
        defer { if gen == generation { asked = nil } }
        // Every row of the list is here: the last page is in, or the rows reach the count.
        let complete = self.complete && !rows.isEmpty
        sort = f.sort
        unbounded = !f.isBounded
        queryError = nil
        if unbounded {
            rows = []
            stale = []
            pages = [:]
            pagesOf = nil
            query = nil
            total = nil
            shownKey = nil
            shown = f
            isLoading = false
            return
        }
        let queries: [(AccountState, String)] = states.map { ($0, f.jql) }
        // Typed searches are not cached: they change with every keystroke and would litter the disk.
        let cacheable = f.text.isEmpty
        // The count goes by the issues, not their order: another order of the list on screen keeps its number.
        var resorted = shown
        resorted.sort = f.sort
        let initialCount =
            queries.reduce(0 as Int?) { sum, q in
                // ponytail: also the name before CON-282 (the whole query), for counts of older builds; drop later.
                guard let sum,
                    let c = q.0.listCounts[Self.countName(q.1)] ?? q.0.listCounts["list-" + DiskCache.hash(q.1)]
                else { return nil }
                return sum + c
            } ?? (resorted == f ? total : nil)
        isLoading = true
        isLoadingMore = false
        let queryKey = ListKey(accounts: Set(states.map(\.id)), jql: f.jql, typed: !cacheable)
        let opening = shownKey != queryKey || ordering != nil
        ordering = nil
        let manual = wanted && !opening
        let before = manual ? rows : nil
        // Each account's rows stay put (from cache on a new query, else what is shown) until its own fresh
        // page lands, so the list never collapses to the fastest site and then grows back.
        var sorted = false
        if opening {
            endPending = false
            lastShown = nil
            if let k = pagesOf, !k.typed, !pages.isEmpty, !pages.values.contains(where: { $0.state.writes.hasPending })
            {
                left.removeAll { $0.key == k }
                left.append((k, pages))
                if left.count > 4 { left.removeFirst() }
            }
            var kept: [UUID: Page]?
            var byAccount = pages.mapValues(\.rows)
            let since = pages.mapValues(\.since)
            var waits = resorted == f && !rows.isEmpty
            if waits {
                // Only the order changed. A list that is all here changes places at once, and its sync confirms it
                // with no first page over it, which would reorder its top a second time. Jira orders types and
                // statuses by the site's own sequence, so one account keeps its order until Jira's lands. A longer
                // list would sort only the rows it has, and the server's first page would swap them for others a
                // moment later: it shows the new order's cached page if there is one, else keeps the old order until
                // the server answers, so the rows reorder once.
                if complete {
                    if pages.count > 1 || ![.type, .status].contains(f.sort.field) {
                        waits = false
                        let inOrder = pages.count > 1 ? f.sort.areInOrder : f.sort.areInJirasOrder
                        // Sorting thousands of keys or due dates can take several frames. If a
                        // write lands during the sort, take its values into the new order too.
                        if rows.count >= 500 {
                            while true {
                                let version = editVersion
                                let sortedRows = await Task.detached(priority: .userInitiated) { [byAccount] in
                                    byAccount.mapValues { $0.sorted { inOrder($0.issue, $1.issue) } }
                                }.value
                                guard gen == generation else { return }
                                if version == editVersion {
                                    byAccount = sortedRows
                                    break
                                }
                                byAccount = pages.mapValues(\.rows)
                            }
                        } else {
                            byAccount = byAccount.mapValues { $0.sorted { inOrder($0.issue, $1.issue) } }
                        }
                    }
                    sorted = true
                } else if cacheable {
                    let cached = await Self.cachedRows(queries)
                    guard gen == generation else { return }
                    if !cached.isEmpty { (byAccount, waits) = (cached, false) }
                }
            } else if let back = left.last(where: { $0.key == queryKey })?.pages {
                kept = back
            } else {
                byAccount = cacheable ? await Self.cachedRows(queries) : [:]
                guard gen == generation else { return }
            }
            pages = Dictionary(
                uniqueKeysWithValues: states.map { st in
                    // As it was left, a whole list still whole and current from when it was: the load brings it up
                    // to date as it does the list on screen. A download left half-way starts again.
                    if let k = kept?[st.id] {
                        var page = Page(
                            state: st, rows: Self.showingEdits(k.rows, state: st), more: k.more, full: k.full,
                            since: k.full ? k.since : nil)
                        page.saved = k.saved  // or its first sync wrote the whole list again, changed or not
                        return (st.id, page)
                    }
                    return (
                        st.id,
                        Page(
                            state: st, rows: Self.showingEdits(byAccount[st.id] ?? [], state: st), full: sorted,
                            since: sorted ? since[st.id] ?? nil : nil)
                    )
                })
            pagesOf = queryKey
            // The last list's rows behind the screen are not this one's: none goes on screen under its name meanwhile.
            unshown = false
            // Its place past the rows of its first pages (see `ScrollMemory`): the whole list first, so that the list's
            // first frame stands on it.
            if let place = ScrollMemory.place(queryKey)?.anchors, !place.isEmpty,
                [nil, .end].contains(IssueTable.Coordinator.restored(place, in: merged().map(\.id)))
            {
                await restoreWhole(queries, gen: gen, shows: false)
                guard gen == generation else { return }
            }
            if waits, !unshown {
                ordering = (queryKey, f)
            } else {
                // Another query: a row it lacks was never in it. Another order of the same list: a selected row the new
                // order's first rows lack stays, greyed, until a page brings it, or the sort dropped the preview's row.
                show(merged(), keep: resorted == f)
                // Only now: a load superseded before its rows reached the screen must not let the next one skip them.
                shownKey = queryKey
            }
        }
        if ordering == nil { shown = f }
        // Not `opening` alone: a load superseded before the whole list was read (a second one right behind the first, at
        // every launch) left the next one without it, and the list was downloaded whole, five thousand rows, though
        // the disk had them.
        let restore = opening || restored != queryKey
        query = (f.jql, f.jqlParts, cacheable)
        total = initialCount
        let count = Task { await countIssues(queries, gen: gen, cache: cacheable, due: due) }
        let started = Date()
        let whole =
            restore && cacheable && !sorted
            ? Task {
                await restoreWhole(queries, gen: gen)
                if gen == generation { restored = queryKey }
            } : nil
        // A whole OAuth list longer than one page already has a baseline. Its key sweep and delta
        // cover the first 50 rows too. Downloading them first paid for those issues twice.
        let syncOnly = due.filter { id in
            guard automatic != nil || manual, let page = pages[id], page.state.account.oauth != nil else {
                return false
            }
            return page.full && page.since != nil && (page.more || page.rows.count > 50)
        }
        let tasks = due.subtracting(syncOnly).filter { !sorted || pages[$0]?.syncs != true }.map { id in
            Task { @MainActor in try await self.fetchPage(id, gen: gen, first: true) }
        }
        for t in tasks {
            let result = await t.result
            guard gen == generation else { return }
            // Of several sites, a failed one keeps what it had; alone, it says what went wrong, unless its check failed:
            // the sidebar's mark and the empty list say so. A rejected token marks the account as its check would,
            // which at launch can come after the list's first page.
            if case .failure(let e) = result, let id = f.account {
                if e.isRejectedSignIn {
                    states.first { $0.id == id }?.error = e
                } else if states.first(where: { $0.id == id })?.error == nil {
                    fail(e, cacheable: cacheable)
                }
            }
        }
        await whole?.value
        guard gen == generation else { return }
        if cacheable && !manual {
            Self.prefetchDetails(rows.prefix(50).filter { due.contains($0.state.id) })
        }
        let returning = automatic?.returning == true && !manual && states.count == 1
        await fill(gen: gen, started: started, due: due, syncOnly: syncOnly, returnCount: returning ? count : nil)
        guard gen == generation else { return }
        if ordering != nil { show(merged()) }  // Jira gave no order: the list is the new one all the same
        if let before, !Self.same(before, rows) { Speech.refreshed(rows.count) }
        isLoading = false
        endPending = false  // a site that failed on the way: the spinner goes, the list stays where it is
        if automatic == nil || due.count == states.count, let lastShown, lastShown == rows.last?.id { loadMore() }
    }

    /// One count request per account, in parallel with the page fetch; a failed site leaves the last count standing.
    private func countIssues(_ queries: [(AccountState, String)], gen: Int, cache: Bool, due: Set<UUID>) async -> Int? {
        let tasks = queries.map { st, jql in
            Task {
                if !due.contains(st.id) { return st.listCounts[Self.countName(jql)] }
                return try? await st.client.approximateCount(jql: jql)
            }
        }
        var (sum, failed) = (0, false)
        for ((st, jql), t) in zip(queries, tasks) {
            // The total stands, but the sites after the failed one still keep their counts.
            guard let c = await t.value else {
                failed = true
                continue
            }
            if cache, due.contains(st.id) {
                st.listCounts[Self.countName(jql)] = c
                DiskCache.saveAsync(st.listCounts, account: st.account, name: "listCounts")
            }
            sum += c
        }
        if !failed, gen == generation, total != sum { total = sum }
        return failed ? nil : sum
    }

    /// Last known first pages: from memory when this session has them (no suspension, so a list opened from the
    /// sidebar draws its rows in the same frame), else from disk, every account at once.
    private static func cachedRows(_ queries: [(AccountState, String)]) async -> [UUID: [ListRow]] {
        var out: [UUID: [ListRow]] = [:]
        var missing: [(AccountState, String)] = []
        for (st, jql) in queries {
            if let hit = st.lists["list-" + DiskCache.hash(jql)] {
                out[st.id] = hit.map { ListRow(issue: $0, state: st) }
            } else {
                missing.append((st, jql))
            }
        }
        guard !missing.isEmpty else { return out }
        let reads = missing.map { st, jql in
            let name = "list-" + DiskCache.hash(jql)
            return (
                st, name,
                Task.detached(priority: .userInitiated) { [account = st.account] in
                    DiskCache.load([Issue].self, account: account, name: name)
                }
            )
        }
        for (st, name, read) in reads {
            guard let issues = await read.value else { continue }
            st.lists[name] = issues
            for i in issues where st.peek[i.key] == nil { st.rememberRow(i) }
            out[st.id] = issues.map { ListRow(issue: $0, state: st) }
        }
        return out
    }

    /// The whole list as it was last loaded to its end ("listfull-<hash of JQL>"), decoded at launch only for a place
    /// past its first page (see `Session.prepare`).
    nonisolated static func wholeName(_ jql: String) -> String { "listfull-" + DiskCache.hash(jql) }

    /// Each account's whole list from disk, read off the main thread (from memory when launch decoded it), under the
    /// rows this load already has: a list opened again is whole at once, and a sync brings it up to date from the
    /// file's date. A first page that ends the list, or rows fetched to the end already, need nothing from disk.
    private func restoreWhole(_ queries: [(AccountState, String)], gen: Int, shows: Bool = true) async {
        var changed = false
        func take(_ st: AccountState, _ issues: [Issue], _ date: Date?) {
            guard let p = pages[st.id], p.more, !p.full else { return }
            let read = issues.map { ListRow(issue: $0, state: st) }
            pages[st.id]!.rows = Self.refreshed(Self.showingEdits(read, state: st), fetched: p.rows, more: true)
            pages[st.id]!.full = true
            pages[st.id]!.since = date
            pages[st.id]!.onDisk(read, asOf: date)
            unshown = true  // until the `show` below, or the next load's if this one was superseded meanwhile
            changed = true
        }
        var reads: [(AccountState, Task<([Issue], Date?)?, Never>)] = []
        for (st, jql) in queries where pages[st.id].map({ $0.more && !$0.full }) == true {
            let name = Self.wholeName(jql)
            if let hit = Session.launchWhole(name, account: st.id) {
                take(st, hit, DiskCache.modified(account: st.account, name: name))
                continue
            }
            let read = Task.detached(priority: .userInitiated) { [account = st.account] in
                DiskCache.load([Issue].self, account: account, name: name).map {
                    ($0, DiskCache.modified(account: account, name: name))
                }
            }
            reads.append((st, read))
        }
        for (st, read) in reads {
            guard let (issues, date) = await read.value, gen == generation else { continue }
            take(st, issues, date)
        }
        if changed, shows { show(merged()) }
    }

    /// Every account's rows to the list's end (or `cap`) behind its first page: a list whole already is brought up to
    /// date (see `sync`); any other is fetched one page after another per account, accounts side by side, each page
    /// the largest the site serves, once.
    /// The pages go on screen when the list is whole, or as they come while the reader is at the end of the rows
    /// showing: each time, the rows are merged, nested and compared whole, which a page of rows per second of a long
    /// Cloud list made a stall a second. End waits for the last one, on the spinner.
    private func fill(
        gen: Int, started: Date, due: Set<UUID>, syncOnly: Set<UUID>, returnCount: Task<Int?, Never>?
    ) async {
        isLoadingMore = !complete  // a list all here is only brought up to date: no spinner comes in under its rows
        defer { if gen == generation { isLoadingMore = false } }
        let tasks = due.map { id in
            Task { @MainActor in
                if syncOnly.contains(id) {
                    await self.sync(id, gen: gen, started: started, returnCount: returnCount)
                } else {
                    await self.fill(id, gen: gen, started: started)
                }
            }
        }
        for t in tasks { await t.value }
        if gen == generation, unshown { show(merged()) }  // a site that failed on the way
    }

    private func fill(_ id: UUID, gen: Int, started: Date) async {
        guard gen == generation, let start = pages[id] else { return }
        if start.syncs { return await sync(id, gen: gen, started: started) }
        // A download an edit's reload took over goes on from its page, then catches up with what changed meanwhile.
        let resumed = start.since != nil && !start.full
        if start.since == nil { pages[id]!.since = started }
        let size = start.state.client.largestPage
        while gen == generation, let p = pages[id], p.more, p.fetched < Self.cap {
            do { try await fetchPage(id, gen: gen, size: min(size, Self.cap - p.fetched), shows: false) } catch {
                return
            }
            if pages[id]?.fetched == p.fetched { return }  // an empty page that still says "more"
            if !endPending, lastShown == rows.last?.id { show(merged()) }
        }
        guard gen == generation, let q = query, var p = pages[id] else { return }
        if p.more { p.rows = Array(p.rows.prefix(Self.cap)) }  // the last load's rows past the cap go
        p.full = true
        pages[id] = p
        show(merged())
        if q.cache, p.fetched > 50 { pages[id]!.saveWhole(Self.wholeName(q.jql)) }
        if resumed, p.syncs { await sync(id, gen: gen, started: started) }
    }

    /// One account's whole list brought up to date without fetching it again: its keys in the server's order, the
    /// rows changed since it was last current (its query narrowed to them, with five minutes of slack for the clocks
    /// and for what changed while that pass ran), and by key the few it lists that neither has (an issue viewed on the
    /// web joins Recently Viewed unchanged). A failure leaves the rows as they are, for the next pass.
    private func sync(
        _ id: UUID, gen: Int, started: Date, extending: Bool = false, returnCount: Task<Int?, Never>? = nil
    ) async {
        guard gen == generation, let q = query, let p = pages[id], let since = p.since else { return }
        let st = p.state
        let versions = st.writes.versions
        let minutes = Int(started.timeIntervalSince(since) / 60) + 5
        // A refresh keeps the reach of a list already read past the prefetch limit. After a restore
        // there is no paging token, so extend the key sweep and ask only for the rows we lack.
        let limit = max(Self.cap, p.rows.count) + (extending ? max(500, st.client.largestPage) : 0)
        // Page after page only while this load stands: the window can close, or another list open, meanwhile.
        let going: @MainActor () -> Bool = { self.generation == gen }
        async let delta = Self.all(
            Self.changed(q.jql, minutes: minutes), state: st, cache: q.cache, limit: limit, while: going)
        // A return to a whole project list can ask for just the changed keys across the project.
        // A row that left the filter is among those keys but absent from the matching changes.
        // Keep the full pass's date: repeated returns must not put off checking deletions and moves.
        if let returnCount, let project = shown.project, !p.more, q.cache, shown.jiraFilter == nil,
            shown.scope == .all, shown.updated == .any, sort == .init(),
            (0..<600).contains(started.timeIntervalSince(since)),
            !st.writes.hasPending
        {
            let revision = editVersion
            let recent = "project = \"\(project)\" AND updated >= -\(minutes)m"
            if let touched = try? await st.client.keys(jql: recent, limit: 50, written: st.writes.recent),
                !touched.more, let changed = try? await delta, let expected = await returnCount.value, gen == generation
            {
                if touched.keys.isEmpty, changed.isEmpty, expected == p.rows.count, revision == editVersion,
                    versions == st.writes.versions, !st.writes.hasPending
                {
                    return
                }
                let old = p.rows
                let rows = await Task.detached(priority: .userInitiated) { [sort] in
                    var seen = Set<String>()
                    let fresh = changed.filter { seen.insert($0.key).inserted }.map { ListRow(issue: $0, state: st) }
                    seen.formUnion(touched.keys)
                    let kept = old.filter { !seen.contains($0.issue.key) }
                    return Self.merge([fresh, kept], bound: nil, sort: sort)
                }.value
                guard gen == generation else { return }
                if rows.count == expected, rows.count < Self.cap, editVersion == revision,
                    versions == st.writes.versions, !st.writes.hasPending
                {
                    guard !Self.same(old, rows) else { return }
                    pages[id]!.rows = rows
                    pages[id]!.fetched = rows.count
                    show(merged(), animated: true)
                    pages[id]!.saveWhole(Self.wholeName(q.jql))
                    Self.remember(rows.prefix(50).map(\.issue), jql: q.jql, state: st)
                    return
                }
            }
            guard gen == generation else { return }
        }
        async let sweep = Self.keys(q.parts, state: st, limit: limit)
        guard let (keys, more) = try? await sweep, let changed = try? await delta, gen == generation,
            let now = pages[id]
        else { return }
        let have = Set(now.rows.map(\.issue.key)).union(changed.map(\.key))
        let missing = keys.filter { !have.contains($0) }
        var found: [Issue] = []
        for start in stride(from: 0, to: missing.count, by: 100) {
            let batch = missing[start..<min(start + 100, missing.count)].map { "\"\($0)\"" }
            guard
                let got = try? await Self.all(
                    "issuekey in (\(batch.joined(separator: ",")))", state: st, cache: q.cache, while: going)
            else { return }
            guard gen == generation else { return }
            found += got
        }
        guard gen == generation, let now = pages[id] else { return }
        // Off the main thread: thousands of rows, keyed and compared, held a frame of a sort change.
        let fresh = (changed + found).filter { versions[$0.key] == st.writes.versions[$0.key] }
            .map { ListRow(issue: $0, state: st) }
        let (sort, rawJQL) = (sort, shown.isRawJQL)
        var rows = await Task.detached(priority: .userInitiated) {
            Self.synced(keys, rows: now.rows, changed: fresh, sort: sort, rawJQL: rawJQL)
        }.value
        guard gen == generation, let after = pages[id] else { return }
        // An edit landed meanwhile: the rows it changed are taken again, here.
        if after.rows.count != now.rows.count || zip(after.rows, now.rows).contains(where: { $0 !== $1 }) {
            let recent = fresh.filter { versions[$0.issue.key] == st.writes.versions[$0.issue.key] }
            rows = Self.synced(keys, rows: after.rows, changed: recent, sort: sort, rawJQL: rawJQL)
        }
        rows = Self.showingEdits(rows, state: st)
        pages[id]!.rows = rows
        pages[id]!.fetched = rows.count
        pages[id]!.more = more
        pages[id]!.token = nil  // the first page's token does not follow a key sweep
        pages[id]!.since = started
        show(merged(), animated: true)
        guard q.cache, !st.writes.hasPending, versions == st.writes.versions else { return }
        pages[id]!.saveWhole(Self.wholeName(q.jql))
        Self.remember(rows.prefix(50).map(\.issue), jql: q.jql, state: st)
    }

    /// Reapply the provisional values after an asynchronous restore or merge, never before
    /// a suspension where a newer edit or its rollback could land.
    private static func showingEdits(_ rows: [ListRow], state: AccountState) -> [ListRow] {
        guard state.writes.hasPending else { return rows }
        return rows.map { row in
            guard state.writes.hasEdits(row.issue.key) else { return row }
            var value = row.issue
            state.writes.overlay(&value)
            return ListRow(issue: value, state: state)
        }
    }

    /// The keys of a list made of parts, in order, up to `limit`, and whether it runs past it.
    private static func keys(_ parts: [String], state: AccountState, limit: Int) async throws -> (
        keys: [String], more: Bool
    ) {
        var keys: [String] = []
        for (n, part) in parts.enumerated() {
            let got = try await state.client.keys(
                jql: part, limit: limit - keys.count, written: state.writes.recent)
            keys += got.keys
            if got.more || keys.count >= limit { return (keys, got.more || n + 1 < parts.count) }
        }
        return (keys, false)
    }

    /// Every row `jql` matches for one account, up to `limit`, in pages of the largest the site serves.
    private static func all(
        _ jql: String, state: AccountState, cache: Bool, limit: Int = cap, while going: @MainActor () -> Bool
    ) async throws -> [Issue] {
        var (issues, token) = ([Issue](), nil as String?)
        repeat {
            let page = try await fetch(
                jql: jql, state: state, nextPageToken: token, cache: cache, size: state.client.largestPage,
                remembers: false)
            issues += page.issues
            token = page.isLast == true ? nil : page.nextPageToken
        } while token != nil && issues.count < limit && going()
        return issues
    }

    /// A list's query narrowed to the issues changed, or viewed on the web, in the last `minutes`, newest first.
    /// Relative dates are the server's own clock and zone.
    static func changed(_ jql: String, minutes: Int) -> String {
        let recent = "(updated >= -\(minutes)m OR lastViewed >= -\(minutes)m)"
        let rest = unordered(jql)
        return (rest.isEmpty ? recent : "(\(rest)) AND \(recent)") + " ORDER BY updated DESC"
    }

    /// A query without its ORDER BY: which issues it matches, whatever their order.
    static func unordered(_ jql: String) -> String {
        let clause = jql.ranges(of: /(?i)\border\s+by\b/).last.map { jql[..<$0.lowerBound] } ?? jql[...]
        return clause.trimmingCharacters(in: .whitespaces)
    }

    /// The name a list's count is kept under in `AccountState.listCounts`: its query without the order, so every
    /// order of a list opens with the number counted in any of them, not "5 000+" (CON-282).
    static func countName(_ jql: String) -> String { "list-" + DiskCache.hash(unordered(jql)) }

    /// One account's rows brought up to date: `keys` in their order (the server's, each once), each the newest copy
    /// there is, a changed row's, else the row as it stands; a key neither has is left out. Where the app's sort
    /// asks Jira for key order among ties, the sweep already has that order. Other ties can keep their places.
    nonisolated static func synced(
        _ keys: [String], rows: [ListRow], changed: [ListRow], sort: ListFilters.Sort, rawJQL: Bool = false
    ) -> [ListRow] {
        var known = Dictionary(rows.map { ($0.issue.key, $0) }, uniquingKeysWith: { a, _ in a })
        for r in changed where known[r.issue.key]?.issue != r.issue { known[r.issue.key] = r }
        var seen = Set<String>()
        var out = keys.compactMap { seen.insert($0).inserted ? known[$0] : nil }
        guard rawJQL || !sort.breaksTiesByKey else { return out }
        let place = Dictionary(rows.enumerated().map { ($1.issue.key, $0) }, uniquingKeysWith: { a, _ in a })
        // Each row's place as it stands, new ones last; already in that order (a refresh, mostly), nothing to keep.
        let at = out.map { place[$0.issue.key] ?? .max }
        let old = at.filter { $0 != .max }
        guard zip(old, old.dropFirst()).contains(where: { $0 > $1 }) else { return out }
        var i = 0
        while i < out.count {
            var j = i + 1
            while j < out.count, sort.compare(out[j - 1].issue, out[j].issue) == .orderedSame { j += 1 }
            if j - i > 1 {
                let run = (i..<j).sorted { (at[$0], $0) < (at[$1], $1) }.map { out[$0] }
                out.replaceSubrange(i..<j, with: run)
            }
            i = j
        }
        return out
    }

    /// Replaces the rows unless nothing changed: a refresh that brings the same page back must not redraw the list.
    /// `animated` for fresh rows replacing ones on screen: an edited issue glides to its new place, as in Mail,
    /// instead of every row jumping at once.
    private func show(_ new: [ListRow], animated: Bool = false, keep: Bool = true) {
        unshown = false
        var animated = animated
        if let list = ordering {
            // A list that opens, opens on its place: animated, it glided there from the old one's.
            (shownKey, shown, ordering, animated) = (list.key, list.filters, nil, false)
        }
        let (new, stale) = Self.keeping(keep ? kept : [], of: rows, in: new)
        let gone = stale.subtracting(self.stale)
        if stale != self.stale { self.stale = stale }  // unchanged, nothing reading it redraws
        if !gone.isEmpty { Task { await refetch(gone) } }
        guard !Self.same(new, rows) else { return }
        if animated, !rows.isEmpty {
            withAnimation(Motion.animation(.smooth(duration: 0.35))) { rows = new }
        } else {
            rows = new
        }
    }

    /// The rows `ids` names, kept greyed though a reload no longer brings them (see `keeping`), as Jira has them now,
    /// by key: the edit that took them out of the list was the preview's (Issue › Change Status), which reaches no
    /// row, so the greyed row went on showing the issue from before it, "To Do" and "5 days ago" (CON-265).
    private func refetch(_ ids: Set<String>) async {
        for group in Dictionary(grouping: rows.filter { ids.contains($0.id) }, by: \.state.id).values {
            let st = group[0].state
            let keys = group.map { "\"\($0.issue.key)\"" }.joined(separator: ",")
            let versions = st.writes.versions
            guard let page = try? await Self.fetch(jql: "issuekey in (\(keys))", state: st, cache: false) else {
                continue
            }
            // Keep a write made during the request, as `fetchPage` does.
            let current = rows.filter { $0.state === st && ids.contains($0.id) }.map(\.issue)
            let issues = st.writes.reconcile(page.issues, since: versions, current: current)
            let fresh = Dictionary(issues.map { ($0.key, $0) }, uniquingKeysWith: { a, _ in a })
            edit({ $0.state === st && ids.contains($0.id) && fresh[$0.issue.key] != nil }, { $0 = fresh[$0.key]! })
            // One accepted meanwhile kept its row as it was, and no reload brings the row again: ask once more.
            let written = group.filter { versions[$0.issue.key] != st.writes.versions[$0.issue.key] }
            if !written.isEmpty { await refetch(Set(written.map(\.id))) }
        }
    }

    /// `new` with the rows of `old` that `kept` selects and `new` lacks, each after the row above it that `new` still
    /// has, and their ids.
    static func keeping(_ kept: Set<IssueTarget>, of old: [ListRow], in new: [ListRow]) -> ([ListRow], Set<String>) {
        var (new, stale) = (new, Set<String>())
        guard !kept.isEmpty else { return (new, stale) }
        var present = Set(new.map(\.id))
        for (i, r) in old.enumerated() where kept.contains(r.target) && !present.contains(r.id) {
            let above = old[..<i].last { present.contains($0.id) }
            new.insert(r, at: above.flatMap { a in new.firstIndex { $0.id == a.id } }.map { $0 + 1 } ?? 0)
            present.insert(r.id)
            stale.insert(r.id)
        }
        return (new, stale)
    }

    /// Every account's rows in the chosen order, up to the last row of the account that is furthest behind: an
    /// account with a page still to come can only add rows that sort after its own last one, so everything from
    /// the others before that is final and nothing lands between rows already on screen. The others' rows that tie
    /// with that last row on the sort field wait too, as its next page can bring more of the tie. Ties keep Jira's
    /// order inside an account, so the waiting account's own rows all show: a site that dates to the second (Server)
    /// and a bulk edit made hundreds of rows tie, and the list opened on the dozen before them.
    /// One account shows as Jira sent it.
    private func merged() -> [ListRow] {
        if pages.count == 1 { return pages.values.first!.rows }
        return Self.merge(
            pages.keys.sorted { $0.uuidString < $1.uuidString }.map { pages[$0]!.rows },
            bound: waiting.flatMap { pages[$0]?.rows.last }, sort: sort)
    }

    /// `merged` for accounts' rows in a fixed order, `bound` the last row of the account the merge waits on.
    nonisolated static func merge(_ accounts: [[ListRow]], bound: ListRow?, sort: ListFilters.Sort) -> [ListRow] {
        let parts = accounts.map { own in
            guard let bound, own.first?.state !== bound.state else { return own }
            return own.filter {
                sort.compare($0.issue, bound.issue) != .orderedSame && sort.areInOrder($0.issue, bound.issue)
            }
        }
        // Stable, on the field alone: ties stay in Jira's order within an account, and in account order across them.
        let first: ComparisonResult = sort.descending ? .orderedDescending : .orderedAscending
        func before(_ a: ListRow, _ b: ListRow) -> Bool { sort.compare(a.issue, b.issue) == first }
        // Each account's rows come in that order already, as Jira sent them: merged in one pass, a tie going to the
        // earlier account, they are what the stable sort of them all gave, at a sixth of its comparisons (five
        // thousand rows were sorted whole on the main thread for every page and reload). An account out of order
        // (an edit shown ahead of its reload) takes the sort.
        guard parts.allSatisfy({ p in zip(p, p.dropFirst()).allSatisfy { !before($1, $0) } }) else {
            return parts.flatMap { $0 }.sorted(by: before)
        }
        return parts.dropFirst().reduce(parts.first ?? []) { a, b in
            guard !a.isEmpty, !b.isEmpty else { return a + b }
            var out: [ListRow] = []
            out.reserveCapacity(a.count + b.count)
            var (i, j) = (0, 0)
            while i < a.count, j < b.count {
                if before(b[j], a[i]) {
                    out.append(b[j])
                    j += 1
                } else {
                    out.append(a[i])
                    i += 1
                }
            }
            out.append(contentsOf: a[i...])
            out.append(contentsOf: b[j...])
            return out
        }
    }

    /// The same rows in the same order: the same objects, or equal issues of the same ids.
    static func same(_ a: [ListRow], _ b: [ListRow]) -> Bool {
        a.count == b.count && !zip(a, b).contains { $0 !== $1 && ($0.id != $1.id || $0.issue != $1.issue) }
    }

    /// The account the merge waits on: the one with more pages whose last row comes first. One whose rows already run
    /// to its end waits for nothing, so lists all whole merge as one plain sort.
    private var waiting: UUID? {
        pages.values.filter { $0.more && !$0.full }.min(by: {
            guard let a = $0.rows.last else { return true }
            guard let b = $1.rows.last else { return false }
            return sort.areInOrder(a.issue, b.issue)
        })?.state.id
    }

    /// Keep the order of the user’s picks across a sort or refresh. A range arrives as a set, so append
    /// its new tickets in outline order. The preview can ask before or after keep runs in the same pass.
    @ObservationIgnored private var ticketOrder: [IssueTarget] = []

    func orderedSelection(_ selection: Set<IssueTarget>) -> [IssueTarget] {
        guard selection.count > 1 else { return Array(selection) }
        var added = selection
        var result = ticketOrder.filter { added.remove($0) != nil }
        if added.count > 1 {
            for item in displayRows(toggled: toggled) where added.remove(item.row.target) != nil {
                result.append(item.row.target)
            }
        }
        // A restored selection can arrive a pass before its rows.
        result.append(contentsOf: added.sorted { ($0.key, $0.accountID) < ($1.key, $1.accountID) })
        return result
    }

    /// The list's selection changed: a greyed row it left goes, the rows under it gliding up, as in Mail. A turn
    /// later, as the selection then stands, and both changes in the animation: called from the list's onChange, the
    /// removal landed in the selection's own pass, whose transaction has none, and the rows jumped up in one frame.
    func keep(_ selection: Set<IssueTarget>) {
        ticketOrder = orderedSelection(selection)
        kept = selection
        guard !stale.isEmpty else { return }  // or each arrow press went through every row
        DispatchQueue.main.async { [self] in
            let gone = Set(rows.filter { stale.contains($0.id) && !kept.contains($0.target) }.map(\.id))
            guard !gone.isEmpty else { return }
            withAnimation(Motion.animation(.smooth(duration: 0.35))) {
                stale.subtract(gone)
                rows.removeAll { gone.contains($0.id) }
            }
        }
    }

    /// The reader is near the end of the rows showing: the ones the whole list's load has fetched since (see `fill`)
    /// go on screen. End waits for the last row instead.
    @discardableResult func loadMore() -> Task<Void, Never>? {
        if unshown, !endPending { show(merged()) }
        guard !isLoading, hasMore, complete else { return nil }
        let ids = pages.filter { $0.value.syncs }.keys
        guard !ids.isEmpty else { return nil }
        let gen = generation
        isLoading = true
        isLoadingMore = true
        return Task {
            defer {
                if gen == generation {
                    isLoadingMore = false
                    isLoading = false
                }
            }
            for id in ids {
                guard gen == generation, let page = pages[id] else { return }
                if page.token == nil {
                    await sync(id, gen: gen, started: Date(), extending: true)
                } else {
                    do {
                        try await fetchPage(id, gen: gen, size: page.state.client.largestPage)
                    } catch {
                        if gen == generation { fail(error, cacheable: true) }
                    }
                }
            }
        }
    }

    /// One account's next page into its `Page` and onto the screen. A page from the start replaces the rows it
    /// covers, and the rows of the last load below them stay until a fresh page reaches them: a reload (the app
    /// coming to the front, an edit, the timer) took a long list back to its first page, and a merged one to the
    /// few rows before the furthest-behind account's 50th, then grew it back under the reader. `first`: the list's
    /// first page, else the page after the last one fetched.
    private func fetchPage(_ id: UUID, gen: Int, first: Bool = false, size: Int = 50, shows: Bool = true) async throws {
        guard let q = query, let p = pages[id] else { return }
        let writes = p.state.writes
        let versions = writes.versions
        let page = try await Self.pageWorth(
            q.parts, part: first ? 0 : p.part, token: first ? nil : p.token, state: p.state,
            cache: q.cache, size: size)
        // The rows as they are now: the whole list from disk can have landed under them meanwhile.
        guard gen == generation, let now = pages[id] else { return }
        if first, q.cache, versions == writes.versions {
            Self.remember(page.issues, jql: q.jql, state: p.state)
        }
        // Keep a write accepted during the request, even if the answer predates it.
        let current = versions == writes.versions ? [] : now.rows.map(\.issue)
        let new = writes.reconcile(page.issues, since: versions, current: current)
            .map { ListRow(issue: $0, state: p.state) }
        let more = page.token != nil || page.part + 1 < q.parts.count
        if first, more, !now.full, now.fetched > new.count {
            // A download under way (an edit reloaded the list): the top is fresh at once, and the download goes on
            // from its own page rather than from the first again.
            pages[id]!.rows = Self.refreshed(now.rows, fetched: new, more: true)
        } else {
            // A row a page brings again (it moved down the list since the page above it came) counts once.
            let above = first ? [] : Array(now.rows.prefix(p.fetched))
            var ids = first ? [] : (now.fetched == p.fetched ? now.ids : nil) ?? Set(above.map(\.id))
            let fetched = above + new.filter { !ids.contains($0.id) }
            ids.formUnion(new.map(\.id))
            pages[id]!.rows = Self.refreshed(now.rows, fetched: fetched, more: more, keys: ids)
            pages[id]!.fetched = fetched.count
            pages[id]!.ids = ids
            (pages[id]!.part, pages[id]!.token) = (page.part, page.token)
            pages[id]!.more = more
        }
        if shows, !unshown, ordering == nil, let after = pages[id], after.more == now.more, after.full == now.full,
            Self.same(after.rows, now.rows)
        {
            // A reload that brings this account's rows back as they were (the app come forward, the timer, an edit
            // elsewhere) changes nothing on screen: the rows it had stay, the same objects, and the list is not
            // merged, nested and compared whole to find that out.
            pages[id]!.rows = now.rows
        } else if shows {
            show(merged(), animated: !isLoadingMore)
        } else {
            unshown = true
        }
        LaunchProbe.once("list.fresh")
    }

    /// One account's rows during a load: what it fetched so far, then the last load's rows from where those end,
    /// less any the fresh pages already hold; none once the list has no more. Each fresh row the old ones had only
    /// further down (an edited issue gone to the top) or never had pushes one of them past the page's end: that row
    /// stays too, or the row above an edited one vanished until the next page brought it back.
    /// `keys`: the ids of `fetched`, when the caller has them.
    static func refreshed(_ old: [ListRow], fetched: [ListRow], more: Bool, keys: Set<String>? = nil) -> [ListRow] {
        guard more else { return fetched }
        let keys = keys ?? Set(fetched.map(\.id))
        let covered = Set(old.prefix(fetched.count).map(\.id))
        let pushed = fetched.count { !covered.contains($0.id) }
        return fetched + old.dropFirst(fetched.count - pushed).filter { !keys.contains($0.id) }
    }

    private func fail(_ error: Error, cacheable: Bool) {
        guard !error.isQuiet else { return }
        // A 400 on a typed search is the query itself; an alert would steal the keystrokes that fix it.
        if !cacheable, (error as? JiraError)?.status == 400 {
            queryError = error.localizedDescription
            rows = []
            stale = []
        } else {
            self.error = error.localizedDescription
        }
    }
}

struct IssueListView: View {
    @Binding var filters: ListFilters
    /// The selected rows; the main window owns them so Escape can clear them from anywhere. One row is the preview.
    @Binding var selection: Set<IssueTarget>
    /// The toolbar title item's width, for the main window to size the column by.
    @Binding var titleWidth: CGFloat
    @Environment(Session.self) private var session
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.colorScheme) private var colorScheme
    @Bindable var store: IssueListStore
    var sidebarFocused: FocusState<Bool>.Binding
    var compactSearchWidth: CGFloat?
    var main: MainWindow? = nil
    var folder: FolderList? = nil
    @Environment(\.interfaceScale) private var scale
    @State private var suggestingFor: Set<UUID>?
    @State private var matches: [(display: String, completion: String)] = []
    @State private var savingFilter = false
    /// The search text the list last loaded for: only a change to it is typing, and waits out the debounce.
    @State private var debouncedText = ""
    @State private var chipMenus = ChipMenuController()
    /// The project's assignable people, by name: the Assignee chip's people where the site hides its own.
    @State private var assignable: [JiraUser] = []
    /// The chip Choose person… was picked under, which its picker hangs from: Assignee, or Filter while it is unset.
    @State private var choosingUnder: String?
    @FocusState private var searchFocused: Bool
    /// The row last moved to a window of its own; the arrows carry on from it while nothing is selected.
    @State private var opened: IssueTarget?
    /// The one selected row, kept live for the arrows: in their handler `selection` reads as of the pass that made
    /// it, and a held key's repeats all go to the handler that took the first press.
    @State private var cursor: IssueTarget?
    /// The wait for a held arrow to stop (see `step`).
    @State private var settling: Task<Void, Never>?
    /// The keyboard is in the preview beside the list: the selection goes grey, as Mail's does.
    @State private var previewFocused = false
    /// Right can arrive before the new view has replaced the previous view's rows.
    @State private var enteringWindow: Int?
    /// A plain press on one row of a multi-selection, and where: the mouse-up narrows the selection to it.
    @State private var pressed: (Int, NSPoint)?
    /// The chip strip's height: the rows start under it, and scroll under it.
    @State private var chipsHeight: CGFloat = 0
    private var displayRows: [DisplayRow] { store.displayRows(toggled: store.toggled) }

    /// The account the chips describe; the first one stands in for unified lists (search assist, issue types).
    private var state: AccountState? {
        if let id = filters.account { return session.state(id) }
        return session.states.first { filters.includes($0.id) } ?? session.states.first
    }
    private var waitingForSearch: Bool { !filters.text.isEmpty && filters.text != debouncedText }

    /// Keep a background refresh from rebuilding the toolbar, search field and filters.
    private struct ListLoad: ViewModifier {
        let filters: ListFilters
        let store: IssueListStore
        @Binding var debouncedText: String
        @Environment(Session.self) private var session

        private struct LoadKey: Hashable {
            let filters: ListFilters
            let reload: Int
            let list: Int
            let refresh: Int
        }

        func body(content: Content) -> some View {
            let key = LoadKey(
                filters: filters, reload: session.reloadTick, list: session.listTick, refresh: store.refreshesAsked)
            content.task(id: key) {
                // Only typing waits. A chip, refresh or write with the same search goes straight to Jira.
                if !filters.text.isEmpty && filters.text != debouncedText {
                    try? await Task.sleep(for: .milliseconds(350))
                }
                guard !Task.isCancelled else { return }
                debouncedText = filters.text
                await store.load(filters, accounts: session.states, request: key, refresh: key.refresh)
            }
            .modifier(
                WindowRefresh(
                    surface: .list,
                    hasOAuth: session.states.contains { filters.includes($0.id) && $0.account.oauth != nil },
                    manual: key.refresh
                ) { scope in
                    Task {
                        await store.load(
                            filters, accounts: session.states, refresh: key.refresh, automatic: scope)
                    }
                })
        }
    }

    /// What the clear button goes back to: the sidebar entry the list came from, or the bare project; the search
    /// and the sort order stay. It shows only once the chips differ from that. `preset`: the one the list came from.
    private func cleared(_ preset: Preset?) -> ListFilters {
        var f = preset?.filters ?? ListFilters()
        f.account = filters.account
        f.project = filters.project
        f.text = filters.text
        f.sort = filters.sort
        return f
    }

    private var windowToolbarScheme: ColorScheme? {
        guard #unavailable(macOS 27) else { return nil }
        // Tahoe's list toolbar can keep the appearance it opened in after the window changes.
        if #available(macOS 26, *) { return colorScheme }
        return nil
    }

    var body: some View {
        let _ = LaunchProbe.tick("list.body")
        // The sidebar entry the list came from, found here once a pass (and by `title(for:)` once more): each look
        // builds every entry of every account, reading the Hide Done default for each, and the title, the clear
        // button and Save Filter looked six times on every arrow press.
        let preset = session.preset(matching: filters)
        let cleared = self.cleared(preset)
        let canSave = canSaveFilter(preset)
        let title =
            folder?.title
            ?? (store.shownKey != nil && store.shown != filters
                ? session.title(for: store.shown) : session.title(for: filters, preset: preset))
        // A single toolbar and search field survive the switch. Replacing the customizable toolbar
        // while AppKit lays out its item viewers can crash on returning from Drafts.
        let query = folder?.$search ?? $filters.text
        Group {
            if let folder { folder } else { issueRows(cleared: cleared, canSave: canSave) }
        }
        // An inset, as on the issue page and the board: in a stack, the split view took the strip's height at no
        // width for the column's least height and grew past the window.
        .safeAreaInset(edge: .bottom, spacing: 0) {
            QuotaBanners(inOutbox: folder?.kind == .outbox) { id in
                guard let folder else { return filters.includes(id) }
                return folder.kind == .outbox && Outbox.shared.items.contains { $0.accountID == id }
            }
        }
        // The split view asks the column for its least size at almost no width, where the strip's text wraps into a
        // tower: without this the column, and the window's content with it, grew past the window.
        .frame(minHeight: 0, maxHeight: .infinity)
        .navigationTitle(title)  // the Window menu; the toolbar draws its own, with the sort
        .toolbar(removing: .title)
        .toolbarColorScheme(windowToolbarScheme, for: .windowToolbar)
        .background(ToolbarRelayout())
        .searchable(
            text: query, placement: .toolbar,
            prompt: folder?.prompt ?? Text("Search, JQL, or paste a Jira link")
        )
        .onChange(of: folder?.kind) { searchFocused = false }
        // A prompt wider than the field (German, or the window at its 1100 pt minimum) ends in "…" rather than being
        // cut mid-word (CON-270); see `SearchFieldTruncation`. SwiftUI's updates of the field keep this mode, and
        // without one put clipping back (CON-505).
        .truncationMode(.tail)
        .background(
            SearchFieldTruncation(compactWidth: compactSearchWidth, focused: searchFocused, query: query.wrappedValue) {
                expanded in
                withAnimation(Motion.animation(.easeInOut(duration: 0.18))) { store.expandedSearch = expanded }
            }
        )
        .searchFocused($searchFocused)
        .onChange(of: compactSearchWidth != nil) { _, compact in
            store.expandedSearch = compact && searchFocused
        }
        .searchSuggestions {
            // With nothing typed the list is the recent searches, and says so. Nothing at all (not even an
            // empty section) when there is nothing to offer, or an empty panel hangs under the field.
            if !suggestions.isEmpty {
                if filters.text.isEmpty {
                    Section("Recent Searches") { suggestionRows }
                } else {
                    suggestionRows
                }
            }
        }
        .onSubmit(of: .search) {
            guard folder == nil else { return }
            if filters.isKey { openKey() } else { session.recordSearch(filters.text, for: searchAccounts) }
        }
        // A pasted Jira link becomes its key at once, on the account of the link's site when one is signed in.
        .onChange(of: filters.text) { _, text in
            guard let link = Session.issueLink(text) else { return }
            if let st = session.state(host: link.host), filters.account != st.id { setAccounts([st.id]) }
            filters.text = link.key
            // A turn later: the main window drops the selection when the account changes, and this lands after it.
            DispatchQueue.main.async { openKey() }
        }
        .modifier(
            ListToolbar(
                id: main?.toolbarID ?? "list", scale: scale, store: store, title: title, drafts: folder != nil,
                boardTarget: folder == nil ? boardTarget : nil, canSave: canSave,
                titleWidth: $titleWidth, sort: $filters.sort, savingFilter: $savingFilter)
        )
        .sheet(isPresented: $savingFilter) { FilterEditor(filters: filters) }
        .onChange(of: enteringWindow != nil && store.shown == filters && (!store.rows.isEmpty || !store.isLoading)) {
            _, ready in
            guard ready, let number = enteringWindow else { return }
            enteringWindow = nil
            if let list = NSApp.window(withWindowNumber: number)?.firstResponder as? IssueOutline {
                selectOnEntry(list)
            }
        }
        // Again as the field gains or loses the keyboard: it offers rows only while it has it (see `updateSuggestions`).
        .task(id: SuggestionsKey(text: filters.text, focused: searchFocused && folder == nil, accounts: searchAccounts))
        {
            guard folder == nil else { return }
            await updateSuggestions()
        }
        // Another list (a sidebar click, a chip): the search field lets the keyboard go, whatever it held. Text
        // typed or cleared in it is the same list, and keeps it there.
        .onChange(of: filters) { old, new in
            enteringWindow = nil
            var sameButText = old
            sameButText.text = new.text
            if sameButText != new { searchFocused = false }
            // The issue of a key search that found nothing (`QA-9999` ↩) was never a row: it goes with the search, or
            // the preview went on saying "Can't find" over the list the search gave back (CON-268). A key it found is
            // a row and stays, as an issue picked before the search does (see `RootView`'s onChange of the filters).
            let key = old.text.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
            if old.isKey, new.text.isEmpty, !selection.isEmpty, selection.allSatisfy({ $0.key == key }),
                !store.rows.contains(where: { selection.contains($0.target) })
            {
                selection = []
            }
        }
        // Escape while the Recent Searches strip shows never reaches the window's key monitors (`RootView.escape`):
        // the strip takes it below them (AppKit's suggestions dismissal interaction) and only closes, so the field
        // kept the keyboard and ↓ did nothing (CON-259). Such an Escape is known by its effect: the strip went with
        // rows still to show (typing that matches nothing empties it first), this list's field kept the keyboard,
        // the app is in front, and no key press or click of the app's own (a pick, ↩, a click elsewhere) came just
        // before. It then does what Escape does in the field: the text clears and the list takes the keyboard.
        // macOS 27 orders the strip out with no change of occlusion, so its going is heard by that too (CON-345).
        .onReceive(
            NotificationCenter.default.publisher(for: NSWindow.didChangeOcclusionStateNotification).merge(
                with: NotificationCenter.default.publisher(
                    for: Notification.Name("NSWindowDidOrderOffScreenNotification")))
        ) { n in
            guard searchFocused, !suggestions.isEmpty, let strip = n.object as? NSWindow, !strip.isVisible,
                NSStringFromClass(type(of: strip)).contains("Suggestions"), NSApp.isActive,
                NSEvent.pressedMouseButtons == 0, let tv = NSApp.keyWindow?.firstResponder as? NSTextView,
                tv.isFieldEditor, tv.delegate is NSSearchField
            else { return }
            if let e = NSApp.currentEvent,
                Self.stripClosedByOwnEvent(
                    e.type, keyCode: e.type == .keyDown ? e.keyCode : nil, inStrip: e.window === strip,
                    age: ProcessInfo.processInfo.systemUptime - e.timestamp)
            {
                return
            }
            // A turn later: the strip goes inside SwiftUI's own update.
            DispatchQueue.main.async {
                if !filters.text.isEmpty { filters.text = "" }
                searchFocused = false
                NSApp.keyWindow?.focusList()
            }
        }
        .onChange(of: session.focusSearchRequested, initial: true) { _, on in
            guard on, main?.isFront != false else { return }
            session.focusSearchRequested = false
            // Find may have just opened the window. Wait for its toolbar to attach before focusing the field.
            DispatchQueue.main.async { searchFocused = true }
        }
        // A click on a row selects it but leaves the keyboard where it was (the search field, or nowhere);
        // as in Mail, the list takes it. A row picked with the arrows already has it.
        .onChange(of: selection, initial: true) { _, new in
            if store.travelling == nil { cursor = new.count == 1 ? new.first : nil }
            store.keep(new)
            let returned = Returning.selection
            Returning.selection = false
            guard folder == nil, !new.isEmpty, !returned else { return }
            searchFocused = false  // or SwiftUI hands the keyboard straight back to the search field
            (main?.window ?? NSApp.keyWindow)?.focusList()
        }
        // ↓ in the search field goes on to the results, as in Spotlight, unless completions are showing. A click
        // on the rows takes the keyboard from the search field before the table sees it, so a click on the row
        // that is already selected takes it too (the selection does not change, so onChange above never fires).
        .background(
            WindowEventMonitor(mask: [.keyDown, .keyUp, .flagsChanged, .leftMouseDown, .leftMouseUp]) { e in
                guard folder == nil else { return e }
                // The held arrow let go, a click, or a modifier, which comes before the key it is for: the selection
                // catches up (any other key: see `IssueListStore.keyWhileTravelling`).
                if e.type == .keyDown || e.type == .leftMouseDown { enteringWindow = nil }
                if e.type != .keyDown { settle() }
                if e.type == .keyUp || e.type == .flagsChanged { return e }
                if e.type != .keyDown {
                    guard let w = e.window, let table = w.contentView.flatMap(firstTable),
                        table.convert(table.bounds, to: nil).contains(e.locationInWindow)
                    else { return e }
                    let row = table.row(at: table.convert(e.locationInWindow, from: nil))
                    if e.type == .leftMouseDown {
                        // Not with no rows: the click is the "No matches" card's over the table, and a keyboard
                        // taken from the search field under the press lost the Clear Search button its first click
                        // (CON-304). The button gives the list the keyboard itself.
                        if w.firstResponder !== table, table.numberOfRows > 0 {
                            searchFocused = false
                            w.makeFirstResponder(table)
                        }
                        // A plain click on one row of a multi-selection: AppKit narrows the selection to that row
                        // on the mouse-up (the press may start a drag instead); SwiftUI's list leaves it as it is.
                        // Done on the table, not the binding: the binding reaches the table a turn later and would
                        // then undo the arrows pressed in between.
                        let plain = e.modifierFlags.intersection([.command, .shift]).isEmpty
                        pressed =
                            plain && row >= 0 && table.selectedRowIndexes.count > 1 && table.isRowSelected(row)
                            ? (row, e.locationInWindow) : nil
                    } else if let (r, at) = pressed {
                        pressed = nil
                        if hypot(e.locationInWindow.x - at.x, e.locationInWindow.y - at.y) < 3 {
                            table.selectRowIndexes(IndexSet(integer: r), byExtendingSelection: false)
                        }
                    }
                    return e
                }
                // On launch the window itself can hold the keyboard until the first click.
                if e.keyCode == 123 || e.keyCode == 124,
                    e.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty,
                    let window = e.window
                {
                    let forward = e.keyCode == (layoutDirection == .leftToRight ? 124 : 123)
                    if !forward, window.firstResponder === window {
                        sidebarFocused.wrappedValue = true
                        return nil
                    }
                    if forward, sidebarFocused.wrappedValue, window.firstResponder is NSTableView {
                        window.focusList()
                        if let list = window.firstResponder as? IssueOutline { selectOnEntry(list) }
                        return nil
                    }
                }
                // The window's one field editor serves the search and the page's summary editor alike: the search,
                // where JQL goes, gets no text replacement or autocorrection; the others what the system says.
                if let tv = e.window?.firstResponder as? NSTextView, tv.isFieldEditor {
                    let search = tv.delegate is NSSearchField
                    tv.isAutomaticTextReplacementEnabled = !search && NSSpellChecker.isAutomaticTextReplacementEnabled
                    tv.isAutomaticSpellingCorrectionEnabled =
                        !search && NSSpellChecker.isAutomaticSpellingCorrectionEnabled
                    // Nor ". " for two spaces: the input context adds it, and no switch on the text view turns it
                    // off, so a space goes in directly.
                    if search, e.keyCode == 49, e.modifierFlags.intersection([.command, .option, .control]).isEmpty,
                        !tv.hasMarkedText()
                    {
                        tv.insertText(" ", replacementRange: tv.selectedRange())
                        return nil
                    }
                }
                // Arrows carry the function and numeric-pad flags, so only the real modifiers count.
                guard e.keyCode == 125, e.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty,
                    let tv = e.window?.firstResponder as? NSTextView, tv.isFieldEditor, tv.delegate is NSSearchField,
                    suggestions.isEmpty, let first = displayRows.first?.row.target
                else { return e }
                if selection.isEmpty { selection = [first] }
                searchFocused = false
                NSApp.keyWindow?.focusList()
                return nil
            }
        )
        .errorAlert($store.error)
    }

    private func issueRows(cleared: ListFilters, canSave: Bool) -> some View {
        IssueRows(
            store: store, selection: $selection,
            previewFocused: $previewFocused, sidebarFocused: sidebarFocused.wrappedValue, chips: $chipsHeight,
            waitingForSearch: waitingForSearch,
            menu: { targets in
                // Over a selected row the menu acts on the whole selection, else on the row under the pointer.
                let rows = store.rows.filter { targets.contains($0.target) }
                guard let state = rows.first?.state, rows.allSatisfy({ $0.state === state }) else { return nil }
                return NSHostingMenu(
                    rootView: IssueMenu(
                        issues: rows.map(\.issue), state: state, write: { act(rows, $0) }
                    )
                    // Titles alone, as the List's context menu had: a hosting menu draws the icons too.
                    .labelStyle(.titleOnly)
                    .environment(session))
            },
            open: { openWindows($0) },
            key: listKey
        )
        .modifier(FollowsOtherWindows(main: main, store: store, selection: $selection, opened: $opened))
        .safeAreaInset(edge: .top, spacing: 0) {
            chips(cleared: cleared).onGeometryChange(for: CGFloat.self) {
                $0.size.height
            } action: {
                chipsHeight = $0
            }
        }
        .overlay {
            // Clear Search does what Escape in the field does: the text goes and the list takes the keyboard, so the
            // field lets go and no Recent Searches strip opens under it.
            ListOverlay(store: store, filters: $filters, cleared: cleared) {
                filters.text = ""
                searchFocused = false
                NSApp.keyWindow?.focusList()
            }
        }
        .focusedSceneValue(
            \.listActions,
            ListActions(
                saveFilter: canSave ? { savingFilter = true } : nil,
                board: boardTarget,
                sort: $filters.sort
            )
        )
        .onDisappear { store.stopLoading() }
        .modifier(ListLoad(filters: filters, store: store, debouncedText: $debouncedText))
    }

    /// A key opens its issue at once: the list shows the row and the preview shows the page. The list's account
    /// decides, else the one account with that project; with several, no guess: the list shows a row per account
    /// and the keyboard goes to it, so ↓ picks one.
    private func openKey() {
        searchFocused = false
        if let target = filters.targetForKey(in: session.states) {
            selection = [target]
        } else {
            NSApp.keyWindow?.focusList()
        }
    }

    private var suggestionRows: some View {
        ForEach(suggestions, id: \.completion) { s in Text(s.display).searchCompletion(s.completion) }
    }

    /// Keep a restored selection. Otherwise start at the top of the visible rows, below the filter chips.
    private func selectOnEntry(_ list: IssueOutline) {
        guard selection.isEmpty else { return }
        guard store.shown == filters, !store.rows.isEmpty else {
            if store.shown != filters || store.isLoading { enteringWindow = list.window?.windowNumber }
            return
        }
        let rows = displayRows
        guard let scroll = list.enclosingScrollView else { return }
        let top = list.convert(scroll.contentView.bounds, from: scroll.contentView).minY + scroll.contentInsets.top
        let index = list.row(at: NSPoint(x: list.bounds.midX, y: top + 1))
        if let first = rows.indices.contains(index) ? rows[index].row.target : rows.first?.row.target {
            selection = [first]
        }
    }

    /// The keys the list acts on before its table: ↓ and ↑ (see `step`), → and ← (see `fold`), and Space, which
    /// opens the selection as ↩ and a double-click do. True when one acted.
    private func listKey(_ e: NSEvent) -> Bool {
        switch e.keyCode {
        case 125, 126:
            let plain = e.modifierFlags.intersection([.shift, .option, .command, .control]).isEmpty
            return step(by: e.keyCode == 125 ? 1 : -1, plain: plain, repeating: e.isARepeat)
        // → unfolds a parent's subtasks; with nothing to unfold it moves the keyboard into the preview, whose ←
        // brings it back (the other way round right to left).
        case 123, 124:
            let forward = e.keyCode == (layoutDirection == .leftToRight ? 124 : 123)
            if fold(open: forward) { return true }
            if forward { return selection.count == 1 && e.window?.focusPreviewPage() == true }
            guard e.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty else { return false }
            sidebarFocused.wrappedValue = true
            return true
        case 49:
            guard !selection.isEmpty else { return false }
            openWindows(selection)
            return true
        default: return false
        }
    }

    /// Double-click, ↩ or Space moves the issue to a window of its own, like a message in Mail: the preview lets it go,
    /// so the same page is never open twice. Once the window is up: letting go redraws this window, and done first
    /// that held the new one back 100 ms.
    private func openWindows(_ targets: some Sequence<IssueTarget>) {
        let targets = Array(targets)
        let picked = selection
        for t in targets { IssueWindows.open(t) }
        Task {
            await IssueWindows.opening?.value
            guard selection == picked else { return }  // let go already, or the user moved on
            opened = targets.first
            selection = []
        }
    }

    /// A plain ↓ or ↑ steps from the one selected row, or, back from an issue opened in its own window, from that
    /// issue rather than the top of the list. Here, not in the table: the selection reaches the table a pass late,
    /// and steps the table took in between were undone. Shift and the other arrows stay the table's, as does a
    /// multi-selection.
    private func step(by delta: Int, plain: Bool, repeating: Bool) -> Bool {
        let shown = displayRows  // not the body's: a held key reaching the end goes on into the next page
        let current = cursor.map { [$0] } ?? selection
        guard let row = current.isEmpty ? opened : (plain && current.count == 1 ? current.first : nil),
            let i = shown.firstIndex(where: { $0.row.target == row })
        else { return false }
        let target = shown[max(0, min(shown.count - 1, i + delta))].row.target
        let from = shown[i].row.target
        cursor = target
        // The rows first, the page in the pass after: laid out in one pass with the page, the highlight reached the
        // screen 100 ms after the key, where the rows alone take 45. A millisecond is that pass: the run loop makes it
        // before it comes back to the task. Under a held key only the rows follow, as in Mail: the page of every
        // issue on the way, thirty a second, was more than the frames could hold. It comes when the key is let go,
        // or as the repeats pause.
        settling?.cancel()
        store.travelling = target
        settling = Task {
            try? await Task.sleep(for: .milliseconds(repeating ? 150 : 1))
            if !Task.isCancelled { settle() }
        }
        opened = nil
        // The list glides after the row with room to spare, for as long as the arrows stay on it, finding it again
        // each time. A held key moves at once: a glide begun again on every repeat lagged rows behind the selection.
        if let table = NSApp.keyWindow?.contentView.flatMap(firstTable), let sv = table.enclosingScrollView {
            sv.reveal(
                { [list = store.shownKey] in
                    let rows = displayRows
                    guard store.shownKey == list, cursor == target,
                        let j = rows.firstIndex(where: { $0.row.target == target }),
                        j < table.numberOfRows
                    else { return nil }
                    // The row it left too, while beside it: after an edit sent that row to the top, ↓ goes to the top.
                    var r = table.rect(ofRow: j)
                    if let k = rows.firstIndex(where: { $0.row.target == from }), abs(k - j) == 1,
                        k < table.numberOfRows
                    {
                        r = r.union(table.rect(ofRow: k))
                    }
                    return sv.contentView.convert(r, from: table)
                }, room: 12, animated: !repeating)
        }
        return true
    }

    /// The window's selection, and its preview, on the row a held arrow reached.
    private func settle() {
        settling?.cancel()
        guard let t = store.travelling else { return }
        store.travelling = nil
        if displayRows.contains(where: { $0.row.target == t }) {
            selection = [t]
        } else {
            cursor = selection.count == 1 ? selection.first : nil  // its row left the list meanwhile
        }
    }

    /// → unfolds the selected row's children, ← folds them, as in an outline (the other way round right to left).
    /// ← on a child goes to its parent, as in the Finder's list view, and the next ← folds it. The row is the one
    /// `step` moves from: `selection` reads as of the pass that made this handler.
    private func fold(open: Bool) -> Bool {
        let current = cursor.map { [$0] } ?? selection
        let rows = displayRows
        guard current.count == 1, let sel = current.first, let i = rows.firstIndex(where: { $0.row.target == sel })
        else { return false }
        let d = rows[i]
        if !d.children.isEmpty, d.isOpen(store.toggled) != open {
            withAnimation(.snappy(duration: 0.25)) { store.toggleFold(d.row) }
            return true
        }
        // Children follow their parent (see `DisplayRow.nest`): it is the nearest row above that sits less deep.
        guard !open, d.depth > 0, let p = rows[..<i].lastIndex(where: { $0.depth < d.depth }) else { return false }
        return step(by: p - i, plain: true, repeating: false)
    }

    /// There is something to save once the list differs from every sidebar entry, built-in, saved or project.
    /// `preset`: the one the list came from.
    private func canSaveFilter(_ preset: Preset?) -> Bool {
        guard filters.isActive else { return false }
        if !filters.text.isEmpty { return true }
        var projectRow = ListFilters()
        projectRow.account = filters.account
        projectRow.project = filters.project
        // A subset can inherit the title of an All Accounts entry and still be saved separately.
        return (preset.map { $0.filters.accounts != filters.accounts } ?? true)
            && filters != projectRow
    }

    private var boardTarget: BoardTarget? {
        guard let id = filters.account, let key = filters.project else { return nil }
        return BoardTarget(accountID: id, projectKey: key)
    }

    // MARK: Row actions

    /// Runs a write with its rows marked busy, then reloads the list and the open issue so both show the result;
    /// the rows already show what the menu patched in, so the reload only confirms and re-sorts.
    private func act(_ rows: [ListRow], _ op: @escaping () async throws -> Void) {
        guard let id = rows.first?.state.id, rows.allSatisfy({ $0.state.id == id }), let state = session.state(id)
        else { return }
        store.begin(rows.map(\.target))
        _ = state.writes.enqueue(rows.map(\.issue.key)) {
            do { try await op() } catch {
                OutgoingWrites.shared.refused(rows.map(\.issue.key), error, owner: state.account.writeOwner)
                store.error = error.localizedDescription
            }
            for row in rows {
                state.writes.committed(row.issue.key, id: row.issue.id)
                if store.end(row.target) { session.touched(row.issue.key) }
            }
        }
    }

    // MARK: Chips

    /// One account is its own sidebar section; a few stay a unified list; all of them is the plain one.
    private func setAccounts(_ ids: Set<UUID>) {
        let all = session.states.allSatisfy { ids.contains($0.id) }
        filters.account = ids.count == 1 ? ids.first : nil
        filters.accounts = all || ids.count == 1 ? nil : ids
        // Projects, favourite filters and issue types belong to one site.
        filters.project = nil
        filters.jiraFilter = nil
        filters.type = nil
    }

    /// One filter: its chip, shown while the filter is set, and its submenu under the Filter chip while it is not.
    private struct Chip {
        let id: String
        let name: String
        let title: String
        let active: Bool
        /// Made when the menu opens: the list's body runs on every arrow press, and the Assignee chip's items ran to
        /// 500 people, an item and a closure each, every time.
        let items: () -> [ChipItem]
        init(id: String, name: String, title: String, active: Bool, items: @autoclosure @escaping () -> [ChipItem]) {
            (self.id, self.name, self.title, self.active, self.items) = (id, name, title, active, items)
        }
    }

    /// The people the Assignee chip offers inside one account: the site's, else, where the site hides them, the
    /// project's assignable ones; none in a list of several accounts, since ids belong to one site.
    private var people: [JiraUser] {
        let everyone = filters.account.flatMap(session.state)?.people?.users ?? []
        return everyone.isEmpty ? assignable : everyone
    }

    /// Up to this many people the Assignee chip's menu names them all; a menu of thousands is unusable.
    static let peopleInMenu = 500

    /// What the Assignee chip lists after its built-ins: everyone up to `peopleInMenu`, past it only Choose person…,
    /// which searches them all. The chosen person is listed whatever the count, even one no longer among the people,
    /// so the check mark always shows whom the chip filters by.
    static func assigneeMenu(_ people: [JiraUser], chosen: ListFilters.Person?) -> (
        listed: [ListFilters.Person], picker: Bool
    ) {
        let picker = people.count > peopleInMenu
        let listed = picker ? [] : people.map { ListFilters.Person(id: $0.accountId, name: $0.displayName) }
        guard let chosen, !listed.contains(where: { $0.id == chosen.id }) else { return (listed, picker) }
        return ([chosen] + listed, picker)
    }

    /// True while Choose person…'s picker hangs from the chip `id`.
    private func choosing(_ id: String) -> Binding<Bool> {
        Binding(get: { choosingUnder == id }, set: { if !$0 { choosingUnder = nil } })
    }

    /// Choose person…'s picker: the chip's people, searched on this Mac as you type.
    private var personPicker: some View {
        PeoplePicker(scope: .people(people), current: nil) { u in
            choosingUnder = nil
            guard let u else { return }
            filters.assignee = .any
            filters.assignedTo = .init(id: u.accountId, name: u.displayName)
        }
        .environment(\.jira, filters.account.flatMap(session.state))
    }

    /// Accounts decide which sites receive even a raw query or issue key. Keep the selector available
    /// when every site is selected and when the query overrides the other filters.
    private var accountChip: some View {
        let states = session.states
        let picked = states.filter { filters.includes($0.id) }
        let title =
            picked.count == states.count
            ? String(localized: "All accounts")
            : picked.count == 1
                ? picked[0].title
                : String(
                    localized: "\(picked.count) accounts",
                    comment: "Account filter chip: some of the signed-in accounts")
        return FilterChip(id: "account", title: title, active: true, menus: chipMenus) {
            let ids = Set(picked.map(\.id))
            return [
                ChipItem(String(localized: "All accounts"), selected: picked.count == states.count) {
                    setAccounts(Set(states.map(\.id)))
                }, .separator,
            ]
                + states.map { st in
                    ChipItem(st.title, selected: ids.contains(st.id)) {
                        let next = ids.symmetricDifference([st.id])
                        if !next.isEmpty { setAccounts(next) }
                    }
                }
        }
    }

    private var chipList: [Chip] {
        var list: [Chip] = []
        if let st = filters.account.flatMap(session.state) {
            list.append(
                Chip(
                    id: "project", name: String(localized: "Project"),
                    title: st.projects.first { $0.key == filters.project }?.name ?? filters.project
                        ?? String(localized: "Any project"), active: filters.project != nil,
                    items: [
                        ChipItem(String(localized: "Any project"), selected: filters.project == nil) {
                            filters.project = nil
                        }, .separator,
                    ]
                        + (st.starredProjects + st.projects.filter { !st.starred.contains($0.key) }).map { p in
                            ChipItem(p.name, selected: filters.project == p.key) { filters.project = p.key }
                        }))
        }
        if let f = filters.jiraFilter {
            list.append(
                Chip(
                    id: "jiraFilter", name: f.name, title: f.name, active: true,
                    items: [ChipItem(String(localized: "Clear filter"), selected: false) { filters.jiraFilter = nil }]))
        }
        list.append(
            Chip(
                id: "scope", name: String(localized: "Scope"), title: filters.scope.title,
                active: filters.scope != .all,
                items: ListFilters.Scope.allCases.map { s in
                    ChipItem(s.title, selected: filters.scope == s) { filters.scope = s }
                }))
        list.append(
            Chip(
                id: "status", name: String(localized: "Status"), title: filters.status.title,
                active: filters.status != .any,
                items: ListFilters.Status.allCases.map { s in
                    ChipItem(s.title, selected: filters.status == s) { filters.status = s }
                }))
        let assigneeSet = filters.assignee != .any || filters.assignedTo != nil
        list.append(
            Chip(
                id: "assignee", name: String(localized: "Assignee"),
                title: filters.assignedTo?.name ?? filters.assignee.title,
                active: assigneeSet,
                items: assigneeItems(set: assigneeSet)))
        list.append(
            Chip(
                id: "reporter", name: String(localized: "Reporter"), title: filters.reporter.title,
                active: filters.reporter != .any,
                items: ListFilters.Reporter.allCases.map { r in
                    ChipItem(r.title, selected: filters.reporter == r) { filters.reporter = r }
                }))
        // Issue types differ per site, so the chip only makes sense inside one account.
        if let st = filters.account.flatMap(session.state) {
            list.append(
                Chip(
                    id: "type", name: String(localized: "Type"), title: filters.type ?? String(localized: "Any type"),
                    active: filters.type != nil,
                    items: [
                        ChipItem(String(localized: "Any type"), selected: filters.type == nil) { filters.type = nil },
                        .separator,
                    ]
                        + st.issueTypeNames.map { t in ChipItem(t, selected: filters.type == t) { filters.type = t } }))
        }
        list.append(
            Chip(
                id: "updated", name: String(localized: "Updated"), title: filters.updated.title,
                active: filters.updated != .any,
                items: ListFilters.Updated.allCases.map { u in
                    ChipItem(u.title, selected: filters.updated == u) { filters.updated = u }
                }))
        return list
    }

    /// The Assignee chip's menu: its built-ins, then its people (see `assigneeMenu`). `set`: the chip filters, so
    /// Choose person…'s picker hangs from it rather than from Filter.
    private func assigneeItems(set: Bool) -> [ChipItem] {
        let menu = Self.assigneeMenu(people, chosen: filters.assignedTo)
        return ListFilters.Assignee.allCases.map { a in
            ChipItem(a.title, selected: filters.assignedTo == nil && filters.assignee == a) {
                filters.assignee = a
                filters.assignedTo = nil
            }
        }
            + (menu.listed.isEmpty && !menu.picker ? [] : [ChipItem.separator])
            + menu.listed.map { p in
                ChipItem(p.name, selected: filters.assignedTo?.id == p.id) {
                    filters.assignee = .any
                    filters.assignedTo = p
                }
            }
            + (menu.picker
                ? [
                    ChipItem(String(localized: "Choose person…"), selected: false) {
                        choosingUnder = set ? "assignee" : "add"
                    }
                ] : [])
    }

    /// After the account selector, show only active filters. The rest wait under Filter.
    private func chips(cleared: ListFilters) -> some View {
        let all = chipList
        let more = all.filter { !$0.active }
        let muted = filters.isRawJQL || filters.isKey
        return HStack(spacing: 0) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    if session.states.count > 1 { accountChip }
                    Group {
                        ForEach(all.filter(\.active), id: \.id) { c in
                            FilterChip(
                                id: c.id, title: c.title, active: true, menus: chipMenus, items: c.items
                            )
                            .popover(isPresented: choosing(c.id), arrowEdge: .bottom) { personPicker }
                        }
                        if !more.isEmpty {
                            FilterChip(
                                id: "add", title: String(localized: "Filter"), symbol: "plus", active: false,
                                menus: chipMenus,
                                items: { more.map { ChipItem($0.name, children: $0.items()) } }
                            )
                            .help("Add a filter")
                            .popover(isPresented: choosing("add"), arrowEdge: .bottom) { personPicker }
                        }
                        if filters != cleared {
                            Button {
                                filters = cleared
                            } label: {
                                Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain).help("Clear filters").accessibilityLabel("Clear filters")
                        }
                    }
                    .disabled(muted)
                    .help(
                        filters.isRawJQL
                            ? "Filters don't apply to raw JQL"
                            : filters.isKey ? "A key opens that issue whatever the filters" : "")
                }
                .padding(.horizontal, 10).padding(.top, 8 - toolbarGap).padding(.bottom, 8)
            }
            .padding(.top, toolbarGap)
        }
        .background(.bar)
        .overlay(alignment: .bottom) { Divider() }
        // Inside one project of a site that hides its people, the ones the assignee picker keeps: the cached list at
        // once, the fresh one behind.
        .task(id: [filters.account?.uuidString, filters.project]) {
            assignable = []
            guard let st = filters.account.flatMap(session.state), let key = filters.project,
                st.people?.users.isEmpty ?? true
            else { return }
            let c = st.client
            let byName = { (l: [JiraUser]) in
                l.sorted { $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending }
            }
            let (now, fresh) = st.memo("assignable-\(key)") { try await c.assignableUsers(project: key, query: "") }
            assignable = byName(now ?? [])
            if let list = await fresh.value, !Task.isCancelled { assignable = byName(list) }
        }
    }

    // MARK: Search assist

    /// The five newest issues in memory whose key starts with `needle` or whose summary holds it, a key once. Kept
    /// as it goes, with no copy of every issue and no sort of every match: it runs on each keystroke.
    ///
    /// Over each account's issues by key, off the main thread: they are every issue any list, search or warm pass
    /// has brought, and a scan of tens of thousands of summaries held each keystroke.
    nonisolated static func newestKnown(matching needle: String, in peeks: [[String: Issue]]) -> [Issue] {
        let key = needle.uppercased()
        var (seen, top) = (Set<String>(), [Issue]())
        for (index, peek) in peeks.enumerated() {
            let last = index == peeks.count - 1
            for i in peek.values {
                guard !Task.isCancelled else { return [] }
                let updated = i.fields.updated ?? .distantPast
                // An older match cannot displace the fifth. Earlier sites still need to claim its
                // key, or a duplicate on the next site could take its place.
                if last, top.count == 5, updated <= (top[4].fields.updated ?? .distantPast) { continue }
                guard i.key.hasPrefix(key) || i.fields.summary.localizedCaseInsensitiveContains(needle),
                    seen.insert(i.key).inserted
                else { continue }
                let at = top.firstIndex { ($0.fields.updated ?? .distantPast) < updated } ?? top.endIndex
                guard at < 5 else { continue }
                top.insert(i, at: at)
                if top.count > 5 { top.removeLast() }
            }
        }
        return top
    }

    /// The event current as the Recent Searches strip went was one of the app's own (a pick, ↩, typing, a click),
    /// which closed it for a reason of its own. Not Escape: that is the press the strip takes and only closes on, and
    /// it stays the current event until the next one, so the strip's notification found it there whenever it came
    /// within the quarter second, and the field kept the keyboard, its ring and ↓ (CON-304). `keyCode`: key events'.
    nonisolated static func stripClosedByOwnEvent(
        _ type: NSEvent.EventType, keyCode: UInt16?, inStrip: Bool, age: TimeInterval
    ) -> Bool {
        guard [.keyDown, .leftMouseDown, .leftMouseUp, .rightMouseDown].contains(type) else { return false }
        if type == .keyDown, keyCode == 53 { return false }
        return inStrip || age < 0.25
    }

    private struct SuggestionsKey: Hashable {
        let text: String
        let focused: Bool
        let accounts: Set<UUID>
    }

    private var searchAccounts: Set<UUID> { session.searchAccounts(for: filters) }

    /// Never offer the last selection’s suggestions while a new lookup starts. Read history directly
    /// so clearing it in Settings also empties an open search field’s suggestions.
    private var suggestions: [(display: String, completion: String)] {
        guard folder == nil, searchFocused, let suggestingFor, suggestingFor == searchAccounts else { return [] }
        if filters.text.isEmpty { return session.recentSearches(for: suggestingFor).map { ($0, $0) } }
        return matches
    }

    /// The window's search field is being edited: its field editor has the keyboard.
    static func searchFieldEditing(_ responder: NSResponder?) -> Bool {
        guard let tv = responder as? NSTextView else { return false }
        return tv.isFieldEditor && tv.delegate is NSSearchField
    }

    /// A pick closes the strip, by keyboard or mouse, and only a change made in the field opens it again: a space typed
    /// and taken back does, and leaves the text as it was (CON-540). Not once the user has gone on.
    static func reopenStrip(_ responder: NSResponder?, for text: String) {
        guard searchFieldEditing(responder), let editor = responder as? NSTextView, editor.string == text,
            editor.selectedRange().length == 0, !editor.hasMarkedText()
        else { return }
        editor.insertText(" ", replacementRange: editor.selectedRange())
        editor.deleteBackward(nil)
    }

    /// The clause being typed, and the query before it: what follows the last AND or OR outside quotes.
    nonisolated static func lastClause(_ query: String) -> (done: String, clause: String) {
        guard let m = query.prefixMatch(of: /(?:[^"]|"[^"]*")*\s(?:and|or)\s+/.ignoresCase()) else {
            return ("", query)
        }
        return (String(m.output), String(query[m.range.upperBound...]))
    }

    /// What the search field offers for a text. Each `head` is the text a picked row keeps before its own word.
    enum Completion: Equatable {
        /// Plain text: the issues that match it, then the fields that start with its one word.
        case issues(fieldPrefix: String, head: String)
        case fields(prefix: String, head: String)
        case keywords([String], head: String)
        /// The site is asked. `tail` follows a picked value.
        case values(field: String, partial: String, head: String, tail: String)
        case nothing
    }

    /// JQL is what `ListFilters` runs as JQL, or a known field with an operator begun after it ("status i"): that one
    /// runs as JQL once the operator is whole. "login and logout" and "project is late" stay plain text (CON-505).
    nonisolated static func completion(for query: String, fields: [JQLAutocomplete.Field]) -> Completion {
        func keywords(_ words: [String], startingWith typed: Substring, head: String) -> Completion? {
            let hits = words.filter { $0.lowercased().hasPrefix(typed.lowercased()) }
            return hits.isEmpty ? nil : .keywords(Array(hits.prefix(8)), head: head)
        }
        let rawJQL = ListFilters.looksLikeJQL(query)
        let order = /((?:[^"]|"[^"]*")*?\border\s+by\s+(?:.*,\s*)?)(.*)/.ignoresCase()
        if rawJQL, let m = query.wholeMatch(of: order) {
            let head = String(m.1)
            guard let by = m.2.wholeMatch(of: /((?:"[^"]*"|[^\s"]+)\s+)(\w*)/) else {
                return .fields(prefix: String(m.2), head: head)
            }
            return keywords(["ASC", "DESC"], startingWith: by.2, head: head + by.1) ?? .nothing
        }
        let (done, clause) = rawJQL ? lastClause(query) : ("", query)
        let plain = Completion.issues(fieldPrefix: "", head: "")
        // NOT and brackets, the field, and what follows it.
        let parts = /((?:[\s(]|not\b)*)("[^"]*"?|[\w.\[\]]+)(.*)/.ignoresCase()
        guard let m = clause.wholeMatch(of: parts) else { return rawJQL ? .nothing : plain }
        let (lead, name, rest) = (done + m.1, String(m.2), m.3)
        if rest.isEmpty {
            if rawJQL { return .fields(prefix: name, head: lead) }
            // One word of two letters or more; "not" in small letters is a plain word too.
            return name.count >= 2 && lead == lead.uppercased() ? .issues(fieldPrefix: name, head: lead) : plain
        }
        let known = fields.first { $0.value.caseInsensitiveCompare(name) == .orderedSame }
        guard rawJQL || known != nil else { return plain }
        let other = rawJQL ? Completion.nothing : plain
        let operation = /\s*(!=|!~|>=|<=|=|~|>|<|(?:not\s+in|is\s+not|in|is)\b)\s*(.*)/.ignoresCase()
        guard let o = rest.wholeMatch(of: operation) else {
            guard rest.first?.isWhitespace == true else { return other }
            let all = ["=", "!=", "~", "!~", ">", ">=", "<", "<=", "in", "not in", "is", "is not"]
            return keywords(
                all.filter { known?.operators?.contains($0) ?? true },
                startingWith: rest.drop(while: \.isWhitespace), head: lead + name + " ") ?? other
        }
        let (head, value) = (lead + name + " " + o.1 + " ", o.2)
        // A whole value and a space: quoted, a list, a function or one word, then the brackets it closes.
        let whole =
            /(?:"[^"]*"|\((?:[^"()]|"[^"]*"|\([^()]*\))*\)|[^\s"()]+(?:\([^()]*\))?)\s*\)*\s+(.*)/
        if rawJQL, let next = value.wholeMatch(of: whole)?.1,
            let found = keywords(
                ["AND", "OR", "ORDER BY"], startingWith: next, head: String(query.dropLast(next.count)))
        {
            return found
        }
        if o.1.lowercased().hasPrefix("is") {
            return keywords(
                ["EMPTY", "NULL"] + (o.1.count == 2 ? ["NOT EMPTY"] : []), startingWith: value, head: head) ?? other
        }
        // In a list, the value after the last comma.
        let item = /((?:\((?:(?:[^"()]|"[^"]*"|\([^()]*\))*,)?\s*)?)("[^"]*|[^"()]*)/
        guard let v = value.wholeMatch(of: item), rawJQL || !v.2.contains(where: \.isWhitespace) else { return other }
        let list = o.1.lowercased().hasSuffix("in")
        return .values(
            field: name.filter { $0 != "\"" }, partial: v.2.filter { $0 != "\"" },
            head: head + (list && v.1.isEmpty ? "(" : v.1), tail: list ? "" : " ")
    }

    /// The rows of issues and field names: up to five issues, and eight rows in all.
    nonisolated static func suggestionRows(
        _ issues: [Issue], _ fields: [JQLAutocomplete.Field], startingWith prefix: String, head: String
    ) -> [(display: String, completion: String)] {
        let word = prefix.lowercased().drop { $0 == "\"" }
        // A name with a space has quotes ("Story Points"), which need not be typed.
        let names = ["", "\""].flatMap { quote in
            fields.filter { !word.isEmpty && $0.value.lowercased().hasPrefix(quote + word) }
        }
        let rows = issues.prefix(5).map { (display: "\($0.key)  \($0.fields.summary)", completion: $0.key) }
        return rows + names.prefix(8 - rows.count).map { ($0.displayName, head + $0.value + " ") }
    }

    private func updateSuggestions() async {
        // Rows only while the field has the keyboard. Fed while it had not, the strip opened under the field all
        // the same: a sidebar click that cleared the search put the recent searches there, and they stayed while
        // the sidebar had the keyboard (CON-313). Both the focus state and AppKit's say so: the focus state alone
        // can lag a click elsewhere.
        if searchFocused { await Task.yield() }
        guard !Task.isCancelled else { return }
        guard searchFocused, Self.searchFieldEditing(NSApp.keyWindow?.firstResponder) else {
            suggestingFor = nil
            return
        }
        let q = filters.text
        let accounts = searchAccounts
        if suggestingFor != accounts || q.isEmpty {
            if !matches.isEmpty { matches = [] }
            suggestingFor = accounts
        }
        guard !q.isEmpty else { return }
        let fields = state?.jqlFields ?? []
        let picked = !filters.isKey && matches.contains { $0.completion == q }
        var rows: [(display: String, completion: String)] = []
        switch Self.completion(for: q, fields: fields) {
        case .issues(let prefix, let head):
            // Issues the app has seen whose key or summary matches, newest first: picking one puts its key in the
            // field, and ↩ opens it.
            let needle = q.trimmingCharacters(in: .whitespaces)
            let peeks = session.states.filter { filters.includes($0.id) }.map(\.peek)
            // The next key cancels this scan as well as the suggestions that asked for it.
            async let scan = Self.newestKnown(matching: needle, in: peeks)
            let hits = await scan
            guard !Task.isCancelled else { return }
            rows = Self.suggestionRows(hits, fields, startingWith: prefix, head: head)
        case .fields(let prefix, let head):
            rows = Self.suggestionRows([], fields, startingWith: prefix, head: head)
        case .keywords(let words, let head):
            rows = words.map { ($0, head + $0 + " ") }
        case .values(let field, let partial, let head, let tail):
            // Rows of the text before this value (issues, operators) go now, not when the site answers.
            if matches.contains(where: { !$0.completion.hasPrefix(head) }) { matches = [] }
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled, let c = state?.client else { return }
            let values = (try? await c.jqlSuggestions(field: field, value: partial)) ?? []
            guard !Task.isCancelled else { return }
            rows = values.prefix(8).map {
                (
                    $0.displayName.replacingOccurrences(of: "<b>", with: "").replacingOccurrences(of: "</b>", with: ""),
                    head + $0.value + tail
                )
            }
            rows.removeAll { $0.completion == q }  // picked, or typed whole
        case .nothing: break
        }
        // Tuples are not Equatable, so SwiftUI cannot tell [] from []; a write here redraws the list per keystroke.
        if !(rows.isEmpty && matches.isEmpty) { matches = rows }
        // A turn later: on macOS 27 the field has the picked text only then.
        if picked, !rows.isEmpty {
            DispatchQueue.main.async { Self.reopenStrip(NSApp.keyWindow?.firstResponder, for: q) }
        }
    }
}

/// Keep the toolbar items intact while the search text changes but their titles and actions do not.
private struct ListToolbar: ViewModifier {
    let id: String
    let scale: CGFloat
    let store: IssueListStore
    let title: String
    let drafts: Bool
    let boardTarget: BoardTarget?
    let canSave: Bool
    @Binding var titleWidth: CGFloat
    @Binding var sort: ListFilters.Sort
    @Binding var savingFilter: Bool
    @Environment(Session.self) private var session
    @Environment(\.openWindow) private var openWindow

    func body(content: Content) -> some View {
        content.zoomableToolbar(id: id, scale: scale) { scale in
            ToolbarItem(id: "title") {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.headline).lineLimit(1)
                        .frame(maxWidth: AppZoom.titleLimit - 14, alignment: .leading)
                    if !drafts {
                        HStack(spacing: 4) {
                            ListCount(store: store)
                            Menu {
                                SortMenuItems(sort: $sort)
                            } label: {
                                HStack(spacing: 2) {
                                    Text("sorted by \(sort.field.headerTitle)")
                                    Image(systemName: sort.descending ? "arrow.down" : "arrow.up")
                                        .font(.caption2.weight(.bold))
                                        .accessibilityLabel(sort.field.direction(descending: sort.descending))
                                }
                                .accessibilityElement(children: .combine)
                            }
                            .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
                            .help("Sort order")
                        }
                        .font(.subheadline).foregroundStyle(.secondary)
                    }
                }
                .fixedSize(horizontal: true, vertical: false)  // never "47 issue…": the toolbar fits around it
                .padding(.leading, 14)
                .onGeometryChange(for: CGFloat.self) {
                    $0.size.width
                } action: {
                    // Only what moves the column's minimum: each write runs the whole window's body again.
                    if max(420, $0 + 150) != max(420, titleWidth + 150) { titleWidth = $0 }
                }
                // A slot of the room the column's minimum leaves the title (420 - 150), so a title that fits never
                // changes the item's width: one that did sat centred in the old slot, up to 7 pt off its place,
                // until the toolbar's next layout.
                // ponytail: a title wider than 270 still resizes the item and leans on ToolbarRelayout.
                .frame(minWidth: 270, alignment: .leading)
                .toolbarZoom(scale)
            }
            .glassTitle()
            ToolbarItem(id: "new") {
                Button {
                    if !NSApp.isSecondClick { session.createIssueRequested = true }
                } label: {
                    Label("New Issue", systemImage: "square.and.pencil")
                }
                .help("New issue (⌘N)")
                .toolbarIcon(scale)
            }
            ToolbarItem(id: "board") {
                if let b = boardTarget {
                    Button {
                        openWindow(id: "board", value: b)
                    } label: {
                        Label("Board", systemImage: "rectangle.split.3x1")
                    }
                    .help("Open the project board (⇧⌘B)")
                    .toolbarIcon(scale)
                }
            }
            ToolbarItem(id: "saveFilter") {
                if !drafts {
                    Button {
                        savingFilter = true
                    } label: {
                        Label("Save Filter", systemImage: "bookmark")
                    }
                    .help("Keep these filters and search in the sidebar (⌘S)")
                    .disabled(!canSave)
                    .toolbarIcon(scale)
                }
            }
        }
    }
}

/// Read the same snapshot as the rows. Copying the number back through onChange kept the
/// preceding list's count under the new title for a frame, or longer on a cold open.
private struct ListCount: View {
    let store: IssueListStore
    var body: some View {
        if !store.rows.isEmpty || store.total != nil || !store.isLoading {
            Text(verbatim: "\(issues(store.count, more: store.total == nil && store.hasMore)) ·")
        }
    }
}

/// The rows and what reads them. A view of its own, so a page landing redraws the table, not the list's toolbar,
/// chips and search around it.
private struct IssueRows: View {
    @Environment(\.interfaceScale) private var scale
    let store: IssueListStore
    @Binding var selection: Set<IssueTarget>
    @Binding var previewFocused: Bool
    let sidebarFocused: Bool
    @Binding var chips: CGFloat
    let waitingForSearch: Bool
    let menu: (Set<IssueTarget>) -> NSMenu?
    let open: (Set<IssueTarget>) -> Void
    let key: (NSEvent) -> Bool
    @Environment(Session.self) private var session
    @Environment(\.appearsActive) private var active

    private func toggle(_ d: DisplayRow) {
        withAnimation(.snappy(duration: 0.25)) {
            store.toggleFold(d.row)
            let next = store.toggled
            guard !d.isOpen(next), !selection.isEmpty else { return }
            // Never leave hidden descendants selected for a subsequent keyboard or bulk action.
            let visible = store.displayRows(toggled: next)
            let remaining = Set(visible.lazy.map(\.row.target).filter { selection.contains($0) })
            if remaining != selection {
                withAnimation(Motion.animation(.snappy(duration: 0.25))) {
                    selection = remaining.isEmpty ? [d.row.target] : remaining
                }
            }
        }
    }

    var body: some View {
        let toggled = store.toggled
        let shown = store.displayRows(toggled: toggled)
        let selection = store.travelling.map { [$0] } ?? selection
        // As the list the rows are of, until another list's rows land.
        let of = store.shown
        let _ = LaunchProbe.once("list.rows", when: !shown.isEmpty)
        // Observe loading only where it changes the footer. A refresh behind a full list
        // does not need to update the table when it starts and again when it ends.
        let spinner =
            store.rows.isEmpty || store.endPending
            || store.hasMore && store.isLoadingMore && store.lastShown == shown.last?.id
        let caption = of.scope == .recent && !store.rows.isEmpty
        IssueTable(
            rows: shown,
            footer: spinner && store.isLoading
                ? .spinner : caption && (!store.isLoading || store.complete) ? .caption : nil,
            selection: Binding(
                get: { store.travelling.map { [$0] } ?? self.selection },
                set: { new in
                    // One row picked with the mouse: the rows first, the page in the pass after, as for an arrow
                    // (see `step`). Until then the row is where a held arrow's is, and the next key or click settles it.
                    guard new.count == 1, let picked = new.first, new != self.selection else {
                        store.travelling = nil
                        self.selection = new
                        return
                    }
                    store.travelling = picked
                    Task {
                        try? await Task.sleep(for: .milliseconds(1))
                        guard store.travelling == picked else { return }
                        store.travelling = nil
                        self.selection = [picked]
                    }
                }),
            chips: scale > 1 ? 0 : chips,
            content: { i in
                let d = shown[i]
                let row = d.row
                let selected = selection.contains(row.target)
                return ListRowView(
                    d: d, site: session.accounts.count > 1, sort: of.sort,
                    selected: selected, emphasized: selected && active && !previewFocused && !sidebarFocused,
                    above: i > 0 && selection.contains(shown[i - 1].row.target),
                    below: i + 1 < shown.count && selection.contains(shown[i + 1].row.target),
                    expanded: d.isOpen(toggled), pending: store.pending[row.target] != nil,
                    stale: store.stale.contains(row.id), tips: store.hovered == d.id,
                    toggle: d.children.isEmpty
                        ? nil : { toggle(d) },
                    resume: {
                        store.travelling = nil
                        self.selection = [row.target]
                        store.draftRequest = row.target
                    }
                )
            },
            session: session, menu: menu, open: open, key: key,
            lastShown: { id in
                // On screen, the last row takes the rows fetched since, if the scroll has not already, and the
                // spinner shows while more are on their way.
                Task {
                    if store.lastShown != id { store.lastShown = id }
                    store.loadMore()
                }
            },
            complete: store.complete, toCome: store.toCome, pinEnd: store.endPending,
            waitingForSearch: waitingForSearch,
            waitForEnd: { wait in if store.endPending != wait { store.endPending = wait && !store.complete } },
            list: store.shownKey,
            refresh: store.requestRefresh
        )
        // At normal size AppKit insets the rows under the toolbar and filter chips. When
        // zoomed, lay out below both so the physical toolbar inset is not magnified again.
        .ignoresSafeArea(edges: scale > 1 ? .bottom : .all)
        // VoiceOver's frame for the list is the part clear of them, as the List's was; SwiftUI sets it, not the table.
        .contentShape(.accessibility, Rectangle())
        .background(
            NativeSelectionOff(
                previewFocused: $previewFocused,
                hover: { i in
                    let id = i.flatMap { $0 < shown.count ? shown[$0].id : nil }
                    if store.hovered != id { store.hovered = id }
                },
                // Ten rows before the end, so the rows fetched since are in before the reader gets there.
                nearEnd: { if store.hasMore { Task { store.loadMore() } } }
            )
        )
    }
}

/// What the list says in place of rows: no filter, a query Jira refused, accounts that failed, or nothing found.
private struct ListOverlay: View {
    let store: IssueListStore
    @Binding var filters: ListFilters
    let cleared: ListFilters
    /// Clear Search: the search text goes and the list takes the keyboard.
    let clearSearch: () -> Void
    @Environment(Session.self) private var session
    @State private var updatingToken: Account?

    var body: some View {
        // On the overlay itself: the content below goes and comes back with every reload behind the card.
        content.sheet(item: $updatingToken) { LoginView(isSheet: true, updating: $0) }
    }

    @ViewBuilder private var content: some View {
        let accounts = session.accounts.filter { filters.includes($0.id) }
        let errors = accounts.compactMap(failure)
        let rejected = accounts.first { failure($0)?.isRejectedSignIn == true }
        if let id = filters.account, let account = accounts.first, session.state(id) == nil {
            AccountConnection(account: account)
        } else if store.unbounded {
            ContentUnavailableView(
                "Pick a filter", systemImage: "line.3.horizontal.decrease.circle",
                description: Text(
                    "Jira won't list a whole site at once. Choose a project, a status, a person or a scope, or type a search."
                ))
        } else if let e = store.queryError {
            ContentUnavailableView("Incomplete query", systemImage: "text.magnifyingglass", description: Text(e))
        } else if store.rows.isEmpty, !store.isLoading, !accounts.isEmpty, errors.count == accounts.count {
            // Every account of the list failed its check: empty for that, not because nothing matched (CON-285).
            ContentUnavailableView {
                if rejected != nil {
                    Label("Sign-in was rejected", systemImage: "person.crop.circle.badge.exclamationmark")
                } else if errors[0].isQuota {
                    Label("Updates are paused", systemImage: "hourglass")
                } else {
                    Label("Couldn't connect", systemImage: "wifi.exclamationmark")
                }
            } description: {
                Text((errors.first { $0.isRejectedSignIn } ?? errors[0]).localizedDescription)
            } actions: {
                // Stacked: side by side, the token's long title was cut off by a narrow list column.
                VStack {
                    if let rejected { Button(rejected.updateTokenTitle) { updatingToken = rejected } }
                    Button("Retry") { Task { await session.reconnect() } }
                }
            }
        } else if store.rows.isEmpty, !store.isLoading, let key = filters.goneProject(in: session.states) {
            ContentUnavailableView(
                "Can't find \(key) in Jira", systemImage: "folder.badge.questionmark",
                description: Text("The project may have been deleted, or you may no longer have access to it."))
        } else if store.rows.isEmpty, !store.isLoading {
            ContentUnavailableView {
                if filters.isActive {
                    Label {
                        Text("No matches")
                    } icon: {
                        Image(sfGiant: .telescope)
                    }
                } else {
                    Label("No issues", systemImage: "tray")
                }
            } description: {
                if filters != cleared { Text("Nothing matches these filters.") }
            } actions: {
                if !filters.text.isEmpty {
                    Button("Clear Search", action: clearSearch)
                } else if filters != cleared {
                    Button("Clear Filters") { filters = cleared }
                }
            }
            // Jira lists nothing for a project that is gone, with no error, but refuses its create screen: one
            // request per empty project list, and the catalog then says whether the project is still there.
            .task(id: filters.project) {
                guard let key = filters.project, filters.text.isEmpty, let st = filters.account.flatMap(session.state)
                else { return }
                do { _ = try await st.client.createIssueTypes(project: key) } catch {
                    if error is JiraError, !error.isQuota { await st.refreshCatalog() }
                }
            }
        }
    }

    /// Why the account's check failed, live or unreachable, or that it is out of quota; nil while it passes.
    private func failure(_ account: Account) -> (any Error)? {
        session.state(account.id)?.error ?? session.unreachable[account.id]
            ?? Quota.shared.pauses[account.id].map { _ in JiraError(status: 429, data: Data(), quota: true) }
    }
}

/// What the list takes from other windows, as they happen.
private struct FollowsOtherWindows: ViewModifier {
    let main: MainWindow?
    let store: IssueListStore
    @Binding var selection: Set<IssueTarget>
    @Binding var opened: IssueTarget?
    @Environment(Session.self) private var session

    func body(content: Content) -> some View {
        content
            // The previewed issue opened in a window some other way (a link, Spotlight, Open in New Window): the
            // preview lets it go as for a double-click, and the arrows carry on from it. Other main windows keep theirs.
            .onChange(of: session.windowOpened?.count) {
                guard let t = session.windowOpened?.target, selection == [t], main?.isFront != false else { return }
                opened = t
                selection = []
                // The preview goes, and the keyboard with it when the caret stood in one of its editors: the window was
                // left with no first responder and the arrows did nothing (CON-351). The list takes it now, while the
                // editor is still there (waiting for it to go was too early one time in three), and once more two
                // turns on for any other control of the preview.
                guard let main = main?.window ?? MainWindow.front, let content = main.contentView else { return }
                if let text = main.firstResponder as? NSText, text.isDescendant(of: content) { main.focusList() }
                DispatchQueue.main.async {
                    DispatchQueue.main.async { if main.firstResponder === main { main.focusList() } }
                }
            }
            .onChange(of: selection, initial: true) {
                if let request = store.draftRequest, selection != [request] { store.draftRequest = nil }
                IssueWindows.prepare(selection.count == 1 ? selection.first : nil)
            }
            // A change made elsewhere (a card moved on a board) shows in its row at once.
            .onReceive(session.issueChanges) { store.apply($0) }
    }
}

/// A list row and what the list knows about it. A view of its own, compared as a value, so an update leaves the rows
/// it did not change be.
struct ListRowView: View, Equatable {
    let d: DisplayRow
    /// Keep the account beside each key even in a filtered list with its sidebar hidden.
    let site: Bool
    let sort: ListFilters.Sort
    // The open issue stays in the accent colour while the window is active, as in Notes and Mail; behind another
    // window it goes grey like any selection. A run of selected rows is one block, rounded at its ends only, as Mail
    // paints it: `above` and `below` say whether the neighbours are selected too.
    let selected: Bool
    let emphasized: Bool
    let above: Bool
    let below: Bool
    let expanded: Bool
    let pending: Bool
    /// Out of this list since the last reload.
    let stale: Bool
    /// Under the pointer: the one row with tooltips (see `help(_:tips:)`).
    let tips: Bool
    /// Not compared: it only flips `expanded`, which is, and it is there exactly when `d` has children.
    let toggle: (() -> Void)?
    var resume: (() -> Void)?
    var draftCount: Int { Drafts.shared.marks[d.row.target]?.count ?? 0 }

    var foldTitle: LocalizedStringResource {
        if d.row.issue.isEpic { return expanded ? "Collapse" : "Expand" }
        return expanded ? "Hide subtasks" : "Show subtasks"
    }

    nonisolated static func == (a: Self, b: Self) -> Bool {
        // The same row is the same issue (a `ListRow` never changes): no whole issue compared for each row shown, on
        // every update.
        (a.d.row === b.d.row || a.d.row.issue == b.d.row.issue && a.d.row.state === b.d.row.state)
            && a.d.continues == b.d.continues
            && a.d.children.count == b.d.children.count && a.site == b.site && a.sort == b.sort
            && a.selected == b.selected && a.emphasized == b.emphasized && a.above == b.above && a.below == b.below
            && a.expanded == b.expanded && a.pending == b.pending && a.stale == b.stale && a.tips == b.tips
    }

    var body: some View {
        let row = d.row
        IssueRow(
            issue: row.issue, site: site ? (row.state.title, row.state.color) : nil, date: sort.date(of: row.issue),
            dayOnly: sort.field == .due, indentation: d.indentation, parentCrumb: d.parentCrumb,
            folded: d.children.count,
            expanded: expanded, toggle: toggle, pending: pending, tips: tips, draftCount: draftCount, resume: resume
        )
        .environment(\.jira, row.state)
        // One stop for VoiceOver, where the row was seven: its press opens the issue, as Return does.
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(
            Text(verbatim: row.issue.spokenLabel(site: site ? row.state.title : nil))
                + (draftCount > 0 ? Text(verbatim: ", ") + Text("\(draftCount) drafts") : Text(""))
        )
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction { IssueWindows.open(row.target) }
        .accessibilityActions {
            Button("Copy Key") { copyToPasteboard(row.issue.key) }
            if draftCount > 0, let resume { Button("Resume Draft", action: resume) }
            if let toggle {
                Button(action: toggle) { Text(foldTitle) }
            }
        }
        .opacity(stale ? 0.45 : 1)
        // The table's own highlight, grey without focus, is off: the rows paint theirs.
        .foregroundStyle(emphasized ? AnyShapeStyle(Color.selectionText) : AnyShapeStyle(.foreground))
        .environment(\.backgroundProminence, emphasized ? .increased : .standard)
    }

    /// Behind the whole row, over its full width.
    var selectionBlock: some View {
        let corner: CGFloat = selected ? 6 : 0
        return UnevenRoundedRectangle(
            topLeadingRadius: above ? 0 : corner, bottomLeadingRadius: below ? 0 : corner,
            bottomTrailingRadius: below ? 0 : corner, topTrailingRadius: above ? 0 : corner
        )
        // Unselected rows in the table's own colour over the whole row, not clear or inset: a row gliding
        // to its new place passes over the others, or under them for its first frame, and see-through it
        // drew its text over theirs, inset its corners showed round theirs.
        .fill(
            emphasized
                ? Color.selectionBackground
                : selected
                    ? Color(nsColor: .unemphasizedSelectedContentBackgroundColor)
                    : Color(nsColor: .controlBackgroundColor)
        )
        // 10, not 8: the ring AppKit draws around right-clicked rows then runs 1 pt inside this block on
        // every side, as Mail's does; at 8 it sat 3 pt in at the sides and 1 pt at the top and bottom.
        .padding(.horizontal, selected ? 10 : 0)
        // Over the row gap, so two selected rows meet without a seam.
        .padding(.top, selected && above ? -3 : 0).padding(.bottom, selected && below ? -3 : 0)
    }
}

struct IssueRow: View {
    let issue: Issue
    var site: (name: String, color: Color)?
    /// On the summary line's trailing end, as Mail dates its rows: the date the list is sorted by.
    var date: Date?
    /// A due date is a calendar day; its tooltip shows no time.
    var dayOnly = false
    /// Visual indentation in the outline.
    var indentation: CGFloat = 0
    var parentCrumb: IssueRef?
    /// Children in this list; a chevron shows when there are any.
    var folded = 0
    var expanded = false
    var toggle: (() -> Void)?
    /// A write to this issue is on its way to Jira: a spinner beside the status.
    var pending = false
    /// Tooltips on the icons, the date and the chevron: the list gives them to the row under the pointer alone.
    var tips = true
    var draftCount = 0
    var resume: (() -> Void)?
    /// An emphasized selection uses system text colours and a backing behind the icons.
    @Environment(\.backgroundProminence) private var prominence
    @Environment(\.colorScheme) private var scheme
    @Environment(\.jira) private var jira

    static func parentLabel(_ parent: IssueRef) -> some View {
        Label {
            Text(verbatim: "\(parent.key)  \(parent.fields.summary)")
        } icon: {
            Image(systemName: "arrow.turn.down.right").flipsForRightToLeftLayoutDirection(true)
        }
        .font(.caption).lineLimit(1)
    }

    var body: some View {
        let completion = issue.isDone ? jira?.writes.closing[issue.key] : nil
        let selected = prominence == .increased
        let dim: Color = selected ? .selectionText.opacity(0.85) : .secondary
        HStack(alignment: .top, spacing: 10) {
            RemoteImage(url: issue.fields.issuetype.iconUrl, placeholder: "circle")
                .frame(width: 16, height: 16)
                .padding(2).background(selected ? Color.selectionText.opacity(0.9) : .clear, in: .rect(cornerRadius: 5))
                .padding(-2)
                .padding(.top, 2)
                .inactiveDim()
                .help(Text(issue.fields.issuetype.name), tips: tips)
            VStack(alignment: .leading, spacing: 5) {
                if let parent = parentCrumb {
                    // The parent is not in this list, so say which one it is.
                    Self.parentLabel(parent).foregroundStyle(dim)
                }
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(issue.fields.summary).fontWeight(issue.isEpic ? .semibold : nil).lineLimit(2)
                        .modifier(
                            CompletionTitle(done: issue.isDone, completion: completion, selected: selected, dim: dim))
                    Spacer(minLength: 0)
                    if let date {
                        Text(relativeDay(date)).font(.caption).foregroundStyle(dim).fixedSize()
                            .help(
                                Text(
                                    dayOnly
                                        ? date.formatted(date: .long, time: .omitted)
                                        : date.formatted(date: .abbreviated, time: .shortened)), tips: tips)
                    }
                }
                HStack(spacing: 8) {
                    // Key and status never wrap or truncate; the count is the first to give, down to "1/3".
                    Text(issue.key).font(.caption.monospaced()).foregroundStyle(dim).fixedSize()
                    if let site {
                        SiteBadge(name: site.name, color: site.color, tips: tips).frame(maxWidth: 120).fixedSize()
                    }
                    StatusPill(status: issue.fields.status, completion: completion).fixedSize()
                    if pending { ProgressView().controlSize(.mini).fixedSize() }
                    if let p = issue.subtaskProgress {
                        ViewThatFits(in: .horizontal) {
                            Label("\(p.done) of \(p.total) done", systemImage: "checklist")
                            Label {
                                Text(verbatim: "\(p.done)/\(p.total)")
                            } icon: {
                                Image(systemName: "checklist")
                            }
                        }
                        .font(.caption).foregroundStyle(p.done == p.total && !selected ? .green : dim).lineLimit(1)
                        .layoutPriority(1)
                    }
                    if let toggle {
                        let action = expanded ? Text("Collapse") : Text("Expand")
                        Button(action: toggle) {
                            HStack(spacing: 3) {
                                if issue.isEpic { Text(verbatim: String(folded)).monospacedDigit() }
                                Image(systemName: expanded ? "chevron.down" : "chevron.forward")
                            }
                            .font(.caption.weight(.semibold)).foregroundStyle(dim).frame(minWidth: 18, minHeight: 18)
                            .contentShape(.rect)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(issue.isEpic ? action : Text(expanded ? "Hide subtasks" : "Show subtasks"))
                        .help(
                            issue.isEpic
                                ? Text(verbatim: issues(folded))
                                : Text(expanded ? "Hide subtasks" : "Show \(folded) subtasks from this list"),
                            tips: tips)
                    }
                    Spacer(minLength: 0)
                    if let p = issue.fields.priority { PriorityIcon(priority: p, tips: tips) }
                    if draftCount > 0, let resume {
                        Button(action: resume) {
                            HStack(spacing: 3) {
                                Image(systemName: "square.and.pencil")
                                if draftCount > 1 { Text(verbatim: String(draftCount)).monospacedDigit() }
                            }
                            .font(.callout.weight(.medium))
                            .foregroundStyle(selected ? Color.selectionText : .draftInk(scheme))
                            .padding(.horizontal, 4).frame(minWidth: 20, minHeight: 18)
                            .background(selected ? Color.selectionText.opacity(0.18) : .clear, in: .capsule)
                            .contentShape(.rect)
                        }
                        .fixedSize().buttonStyle(.plain)
                        .help(Text(draftCount > 1 ? "Drafts" : "Resume Draft"), tips: tips)
                    }
                    Avatar(user: issue.fields.assignee, size: 18, tips: tips)
                }
            }
        }
        .padding(.vertical, 4)
        .padding(.leading, indentation)
    }
}

/// The right-click menu for issues anywhere: list rows and board cards share it. With several issues selected it
/// acts on all of them; what applies to only some (a status, "Assign to Me") shows for the ones it fits.
struct IssueMenu: View {
    let issues: [Issue]
    let state: AccountState
    /// Runs a write and refreshes whatever the owner shows.
    var write: (@escaping @Sendable () async throws -> Void) -> Void
    @Environment(Session.self) private var session
    @Environment(\.openWindow) private var openWindow

    private func edit<T: Sendable>(
        _ selected: [Issue], _ field: WritableKeyPath<Issue, T>, to value: (Issue) -> T, saying: Speech = .save,
        send: @escaping @Sendable (JiraClient, String, T) async throws -> Void
    ) {
        let client = state.client
        let account = state.id
        let batch = state.writes.batch(
            selected, field, to: value,
            publish: { [session] keys, patch in
                session.announce(Set(keys.map { IssueTarget(accountID: account, key: $0) }), change: patch)
            }, send: { key, previous in try await send(client, key, previous) })
        // One sentence for a selection, not one per issue; by key, which every language's sentence takes.
        let name = selected.map(\.key).joined(separator: ", ")
        write {
            try await batch()
            await saying.confirmed(name)
        }
    }

    var body: some View {
        let keys = issues.map(\.key)
        let targets = keys.map { IssueTarget(accountID: state.id, key: $0) }
        let urls = keys.map(state.client.browseURL)
        let watching = issues.allSatisfy { $0.fields.watches?.isWatching == true }
        let me = state.me?.accountId
        let many = issues.count > 1
        // The Issue menu's order: open, copy, then the writes as one group. Plural when the menu acts on several.
        Button("Open in Browser", systemImage: "safari") { for url in urls { NSWorkspace.shared.open(url) } }
        Button(many ? "Open in New Windows" : "Open in New Window", systemImage: "macwindow.badge.plus") {
            for target in targets { IssueWindows.open(target) }
        }
        if !many, let issue = issues.first {
            Button("Clone…", systemImage: "doc.on.doc") {
                openWindow(
                    id: "create",
                    value: CreateRequest(
                        accountID: state.id, projectKey: issue.fields.project?.key, cloneKey: issue.key))
            }
        }
        Divider()
        Button(many ? "Copy Links" : "Copy Link", systemImage: "link") {
            copyToPasteboard(urls.map(\.absoluteString).joined(separator: " "))
        }
        Button(many ? "Copy Keys" : "Copy Key", systemImage: "number") {
            copyToPasteboard(keys.joined(separator: " "))
        }
        ShareLink(items: urls)
        Divider()
        // From the account's cache: a menu's content is fixed once open, so nothing can load inside it. Issues of
        // different workflows have different transitions, so the submenu needs them all on one.
        let workflows = Set(issues.map(AccountState.workflowKey))
        if workflows.count > 1 {
            Button("Change Status", systemImage: "arrow.right.circle") {}.disabled(true)
        } else if let transitions = state.transitionsByWorkflow[workflows.first!] {
            Menu("Change Status", systemImage: "arrow.right.circle") {
                ForEach(transitions) { t in
                    Toggle(
                        isOn: Binding(
                            get: { t.to.id == issues.first?.fields.status.id },
                            set: { on in
                                guard on else { return }
                                edit(issues, \.fields.status, to: { _ in t.to }, saying: .transition(t.to.name)) {
                                    client, key, old in
                                    try await client.transition(key, to: t.id)
                                    await Bin.shared.put(.status(old), account: client.account, key: key)
                                }
                            })
                    ) { Text(t.name) }
                }
            }
        } else if let target = targets.first {
            // Not cached yet: the page loads the transitions, and the menu has them the next time.
            Button("Change Status…", systemImage: "arrow.right.circle") {
                IssueWindows.open(target)
                state.warmTransitions(issues)
            }
        }
        // Greyed rather than gone when there is nothing to do, as in the Issue menu.
        let notMine = issues.filter { $0.fields.assignee?.accountId != me }
        Button("Assign to Me", systemImage: "person.crop.circle.badge.checkmark") {
            guard let me else { return }
            edit(notMine, \.fields.assignee, to: { _ in state.me }) { client, key, _ in
                try await client.assign(key, to: me)
            }
        }
        .disabled(me == nil || notMine.isEmpty)
        let assigned = issues.filter { $0.fields.assignee != nil }
        Button("Unassign", systemImage: "person.crop.circle.badge.minus") {
            edit(assigned, \.fields.assignee, to: { _ in nil }) { client, key, _ in
                try await client.assign(key, to: nil)
            }
        }
        .disabled(assigned.isEmpty)
        Button(watching ? "Unwatch" : "Watch", systemImage: watching ? "eye.slash" : "eye") {
            let changed = issues.filter { ($0.fields.watches?.isWatching == true) == watching }
            edit(
                changed, \.fields.watches,
                to: { issue in
                    let n = issue.fields.watches?.watchCount ?? 0
                    return Watches(watchCount: max(0, n + (watching ? -1 : 1)), isWatching: !watching)
                }
            ) { client, key, _ in try await client.watch(key, !watching, me: me) }
        }
    }
}

// MARK: - Chips backed by real NSMenus

struct ChipItem {
    let title: String
    let selected: Bool
    let action: (() -> Void)?
    /// A submenu instead of an action.
    var children: [ChipItem] = []
    init(_ title: String, selected: Bool, action: @escaping () -> Void) {
        self.title = title
        self.selected = selected
        self.action = action
    }
    init(_ title: String, children: [ChipItem]) {
        self.title = title
        selected = false
        action = nil
        self.children = children
    }
    private init() {
        title = ""
        selected = false
        action = nil
    }
    static var separator: ChipItem { ChipItem() }
}

/// Pops native menus under chips. When a menu closes because the pointer is over another chip, that chip's
/// menu opens at once, so switching filters never costs an extra click.
@MainActor
final class ChipMenuController: NSObject, NSMenuDelegate {
    private var anchors: [String: NSView] = [:]
    /// Each chip's items, made as its menu opens.
    private var items: [String: () -> [ChipItem]] = [:]
    private var openID: String?
    private var actions: [NSMenuItem: () -> Void] = [:]

    func register(_ id: String, view: NSView, items: @escaping () -> [ChipItem]) {
        anchors[id] = view
        self.items[id] = items
    }

    func toggle(_ id: String) {
        if openID == id { return }  // the click that closed it must not reopen it
        open(id)
    }

    private func open(_ id: String) {
        guard let anchor = anchors[id], let list = items[id]?() else { return }
        actions = [:]
        let menu = build(list)
        menu.delegate = self
        menu.identifier = NSUserInterfaceItemIdentifier("chip")  // MenuClickThrough leaves these to menuDidClose
        openID = id
        // Under the chip's leading edge: a right-to-left menu hangs from the point by its top-right corner.
        let rtl = menu.userInterfaceLayoutDirection == .rightToLeft
        menu.popUp(positioning: nil, at: NSPoint(x: rtl ? anchor.bounds.width : 0, y: -4), in: anchor)
    }

    private func build(_ list: [ChipItem]) -> NSMenu {
        let menu = NSMenu()
        for item in list {
            if item.action == nil, item.children.isEmpty {
                menu.addItem(.separator())
                continue
            }
            let mi = NSMenuItem(
                title: item.title, action: item.action == nil ? nil : #selector(fire(_:)), keyEquivalent: "")
            mi.target = self
            mi.state = item.selected ? .on : .off
            if let action = item.action { actions[mi] = action } else { mi.submenu = build(item.children) }
            menu.addItem(mi)
        }
        return menu
    }

    @objc private func fire(_ sender: NSMenuItem) { actions[sender]?() }

    nonisolated func menuDidClose(_ menu: NSMenu) {
        Task { @MainActor in
            let closed = self.openID
            self.openID = nil
            let mouse = NSEvent.mouseLocation
            for (id, view) in self.anchors where id != closed {
                guard let window = view.window, let content = window.contentView, let root = content.superview else {
                    continue
                }
                let frame = window.convertToScreen(view.convert(view.bounds, to: nil))
                guard frame.contains(mouse) else { continue }
                // A chip scrolled under the sort chip, or the trailing edge of the chip strip, must not count.
                // In the superview's coordinates, as hitTest takes them: the content view's own run from the top.
                let local = root.convert(window.convertPoint(fromScreen: mouse), from: nil)
                guard let hit = content.hitTest(local), hit.isDescendant(of: view) || view.isDescendant(of: hit) else {
                    continue
                }
                self.open(id)
                return
            }
        }
    }
}

struct FilterChip: View {
    let id: String
    let title: String
    var symbol: String?
    let active: Bool
    @Environment(\.isEnabled) private var enabled
    let menus: ChipMenuController
    let items: () -> [ChipItem]

    var body: some View {
        Button {
            menus.toggle(id)
        } label: {
            HStack(spacing: 3) {
                if let symbol { Image(systemName: symbol).font(.system(size: 9, weight: .bold)) }
                Text(title).lineLimit(1)
                Image(systemName: "chevron.down").font(.system(size: 8, weight: .bold))
            }
            .modifier(FilterChipStyle(active: active, enabled: enabled))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(active ? .isSelected : [])
        // The menu controller can also open an adjacent chip on hover, bypassing its button.
        .background { if enabled { ChipAnchor(id: id, menus: menus, items: items) } }
    }
}

/// The sort order as menu items: the View menu and the toolbar's "sorted by" show the same.
struct SortMenuItems: View {
    @Binding var sort: ListFilters.Sort
    var fields = ListFilters.Sort.Field.allCases

    var body: some View {
        ForEach(fields, id: \.self) { f in
            Toggle(
                f.title,
                isOn: Binding(
                    get: { sort.field == f },
                    set: { if $0 { sort = .init(field: f, descending: f.startsDescending) } }))
        }
        Divider()
        // The field's own direction first.
        ForEach([sort.field.startsDescending, !sort.field.startsDescending], id: \.self) { d in
            Toggle(
                sort.field.direction(descending: d),
                isOn: Binding(get: { sort.descending == d }, set: { if $0 { sort.descending = d } }))
        }
    }
}

/// Turns off the table's own selection drawing; the rows paint theirs. Behind the list rather than inside a
/// row: a platform view in a row put the first frame back by ~60 ms.
struct NativeSelectionOff: NSViewRepresentable {
    /// Set while the keyboard is in the preview column of this window.
    var previewFocused: Binding<Bool>?
    /// The row under the pointer, by index, nil off the rows: the one row with tooltips (see `help(_:tips:)`).
    var hover: ((Int?) -> Void)?
    /// The scroll has brought one of the last ten rows on screen. From the scroll, not a row's appearance: the
    /// table also makes rows it does not show (to measure them, for accessibility), and those loaded pages nobody
    /// had scrolled to.
    var nearEnd: (() -> Void)?
    func makeNSView(context: Context) -> Finder { Finder() }
    func updateNSView(_ view: Finder, context: Context) {
        view.previewFocused = previewFocused
        view.hover = hover
        view.nearEnd = nearEnd
    }
    final class Finder: NSView {
        var previewFocused: Binding<Bool>?
        var hover: ((Int?) -> Void)?
        var nearEnd: (() -> Void)?
        private weak var table: NSTableView?
        nonisolated(unsafe) private var monitor: Any?
        nonisolated(unsafe) private var observer: Any?
        nonisolated(unsafe) private var scrollEnd: Any?
        nonisolated(unsafe) private var scrollStart: Any?
        nonisolated(unsafe) private var scrolled: Any?
        override func viewDidMoveToWindow() { find(attempt: 0) }
        deinit {
            if let monitor { NSEvent.removeMonitor(monitor) }
            for o in [observer, scrollEnd, scrollStart, scrolled] {
                if let o { NotificationCenter.default.removeObserver(o) }
            }
        }

        // Moves of the pointer alone: a scroll under a resting pointer leaves the tooltips where they were until it
        // ends. One tracking area over the list, this view's own, where every tooltip was one.
        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            if trackingAreas.isEmpty {
                addTrackingArea(
                    NSTrackingArea(
                        rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                        owner: self))
            }
        }
        override func mouseEntered(with event: NSEvent) { pointerMoved() }
        override func mouseMoved(with event: NSEvent) { pointerMoved() }
        // Left for no other row, the last row keeps its tooltips: there is nothing they would show over.
        override func mouseExited(with event: NSEvent) { resting?.cancel() }

        /// The row the pointer rests on takes the tooltips, a quarter of a second after the pointer last moved: a
        /// tooltip waits far longer. Moved at every row border the pointer crossed, the two rows drawn again cost 30
        /// to 40 ms each time, a frame or two off whatever came next (a scroll begun as the pointer arrived).
        private func pointerMoved() {
            resting?.cancel()
            let work = DispatchWorkItem { [weak self] in self?.rested() }
            resting = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: work)
        }
        private var resting: DispatchWorkItem?
        /// Under a scroll the tooltips stay where they are; the pointer's row is asked for as it ends.
        private var scrolling = false

        /// The list learns the row under the pointer first, then the table shows the row that had the tooltips and
        /// the one the pointer is on again.
        private func rested() {
            guard !scrolling, let table, let window = table.window else { return }
            let p = table.convert(window.mouseLocationOutsideOfEventStream, from: nil)
            let row = table.visibleRect.contains(p) ? table.row(at: p) : -1
            guard row >= 0 else { return }
            hover?(row)
            (table as? IssueOutline)?.coordinator?.hover(row)
        }

        /// The table is a sibling subtree: the nearest ancestor with one below it, short of the split view that
        /// also holds the sidebar's. It can arrive a turn after this view, hence the retries.
        private func find(attempt: Int) {
            guard window != nil else { return }
            var v = superview
            while let s = v, !(s is NSSplitView) {
                if let table = firstTable(in: s) {
                    table.selectionHighlightStyle = .none
                    table.allowsTypeSelect = false  // letters are shortcuts here, not a jump to a row
                    watch(table)
                    return
                }
                v = s.superview
            }
            if attempt < 10 { DispatchQueue.main.async { self.find(attempt: attempt + 1) } }
        }

        private func watch(_ table: NSTableView) {
            if let monitor { NSEvent.removeMonitor(monitor) }
            // Page Up and Down, Home and End scroll the list smoothly; the table's own jump lands in one frame.
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak table] e in
                guard let table, e.window === table.window, table.window?.firstResponder === table,
                    let sv = table.enclosingScrollView
                else { return e }
                // End on a list loaded whole goes to its true end, waiting for its last rows if need be.
                if (table as? IssueOutline)?.coordinator?.endKey(e) == true { return nil }
                return sv.scrollAnimated(for: e, line: 0, arrows: false) ? nil : e
            }
            if let observer { NotificationCenter.default.removeObserver(observer) }
            observer = NotificationCenter.default.addObserver(
                forName: .previewFocus, object: table.window, queue: .main
            ) { [weak self] n in
                let on = n.userInfo?["on"] as? Bool ?? false
                MainActor.assumeIsolated { self?.previewFocused?.wrappedValue = on }
            }
            self.table = table
            if let scrollEnd { NotificationCenter.default.removeObserver(scrollEnd) }
            scrollEnd = NotificationCenter.default.addObserver(
                forName: NSScrollView.didEndLiveScrollNotification, object: table.enclosingScrollView, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.scrolling = false
                    self?.pointerMoved()
                }
            }
            if let scrollStart { NotificationCenter.default.removeObserver(scrollStart) }
            scrollStart = NotificationCenter.default.addObserver(
                forName: NSScrollView.willStartLiveScrollNotification, object: table.enclosingScrollView, queue: .main
            ) { [weak self] _ in MainActor.assumeIsolated { self?.scrolling = true } }
            if let scrolled { NotificationCenter.default.removeObserver(scrolled) }
            scrolled = NotificationCenter.default.addObserver(
                forName: NSView.boundsDidChangeNotification, object: table.enclosingScrollView?.contentView, queue: nil
            ) { [weak self, weak table] _ in
                MainActor.assumeIsolated {
                    guard let table, NSMaxRange(table.rows(in: table.visibleRect)) >= table.numberOfRows - 10 else {
                        return
                    }
                    self?.nearEnd?()
                }
            }
        }
    }
}

/// Transparent view that gives the chip an NSView to anchor its menu to.
private struct ChipAnchor: NSViewRepresentable {
    let id: String
    let menus: ChipMenuController
    let items: () -> [ChipItem]
    func makeNSView(context: Context) -> NSView { NSView() }
    func updateNSView(_ view: NSView, context: Context) { menus.register(id, view: view, items: items) }
}

/// Runs the writes at once rather than one after the other; the first failure is thrown once all have returned.
func parallel(_ ops: [@Sendable () async throws -> Void]) async throws {
    try await withThrowingTaskGroup(of: Void.self) { group in
        for op in ops { group.addTask { try await op() } }
        try await group.waitForAll()
    }
}
