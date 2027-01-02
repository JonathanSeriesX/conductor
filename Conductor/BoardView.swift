import SwiftUI

@MainActor @Observable
final class BoardStore {
    var boards: [Board] = []
    var board: Board?
    var config: BoardConfiguration?
    var sprints: [Sprint] = []
    var sprint: Sprint?
    var quickFilters: [QuickFilter] = []
    var activeFilters: Set<Int> = []
    var issues: [Issue] = [] { didSet { keys = Set(issues.map(\.key)) } }
    /// The keys on the board, for folding subtasks into their parents: built per column and lane of every pass, a
    /// board with swimlanes hashed all its cards some hundred times per click.
    @ObservationIgnored private var keys: Set<String> = []
    /// Cards on their way to another column: key → the status they will have. Drawn there at once.
    private var moving: [String: String] = [:]
    /// Per card, which of its moves is the latest: only that one places the card and lets it go.
    @ObservationIgnored private var turns: [String: Int] = [:]
    /// Ranks on their way to Jira, and when it took the last one: a load that may predate it keeps the order on screen.
    @ObservationIgnored private var ranking = 0
    @ObservationIgnored private var ranked = Date.distantPast
    /// True from the start, so a window with no saved board shows a spinner rather than "No boards" first.
    var isLoading = true
    var error: String?
    var truncated = false
    private var generation = 0
    @ObservationIgnored private var fetching = false
    private(set) var manualRefreshes = 0
    /// The board pick that owns config, sprints, quick filters and the spinner; `generation` owns only the cards.
    private var boardGeneration = 0
    @ObservationIgnored private var lastFullLoad: Date?
    /// The board the cards on screen came from: a board picked since still shows the last one's until its own land.
    @ObservationIgnored private var cardsBoard: Int?
    /// And the sprint of it.
    @ObservationIgnored private var cardsSprint: Int?
    /// And whether a quick filter held back the rest of them.
    @ObservationIgnored private var cardsFiltered = false
    /// The columns, sprints or filters failed to load and may be another board's: the next load asks for them again.
    @ObservationIgnored private var boardFailed = false
    private var state: AccountState?
    private var projectKey = ""

    /// Everything a board window needs to draw, saved per project so it opens from disk and refreshes behind.
    struct Snapshot: Codable {
        var boards: [Board]
        var board: Board?
        var config: BoardConfiguration?
        var sprints: [Sprint]
        var sprint: Sprint?
        var quickFilters: [QuickFilter]
        var issues: [Issue]
    }

    private func saveSnapshot() {
        guard let state, !projectKey.isEmpty, moving.isEmpty, !state.writes.hasPending else { return }
        var cards = issues
        if cardsFiltered {
            // The last whole board, with the cards the filter lets through as they are now; a sprint picked under the
            // filter has none yet.
            let last = state.boardSnapshots[projectKey]
            let whole = last?.board?.id == board?.id && last?.sprint?.id == sprint?.id ? last?.issues ?? [] : []
            let shown = Dictionary(issues.map { ($0.key, $0) }, uniquingKeysWith: { a, _ in a })
            cards = whole.map { shown[$0.key] ?? $0 }
        }
        let snap = Snapshot(
            boards: boards, board: board, config: config, sprints: sprints, sprint: sprint, quickFilters: quickFilters,
            issues: cards)
        state.boardSnapshots[projectKey] = snap
        DiskCache.saveAsync(snap, account: state.account, name: "board-\(projectKey)")
    }

    /// Warms a starred project's board after launch, and the full text of its cards assigned to me.
    static func prefetch(_ project: String, state: AccountState) async {
        let store = BoardStore()
        await store.load(state, project: project)
        let mine = store.issues.filter { $0.fields.assignee?.accountId == state.me?.accountId }
        IssueListStore.prefetchDetails(mine.map { ListRow(issue: $0, state: state) })
    }

    /// A column with no status is Jira's own backlog placeholder on a Kanban board (Server lists it first): it can
    /// never hold a card, and Jira's board does not draw it.
    var columns: [BoardConfiguration.Column] { config?.columnConfig.columns.filter { !$0.statuses.isEmpty } ?? [] }

    /// With `fold`, subtasks whose parent is on the board disappear into the parent card's progress count.
    func issues(in column: BoardConfiguration.Column, from list: [Issue]? = nil, fold: Bool = false) -> [Issue] {
        let ids = Set(column.statuses.map(\.id))
        let parents = fold ? keys : []
        return (list ?? issues).filter { i in
            ids.contains(moving[i.key] ?? i.fields.status.id)
                && !(fold && i.fields.issuetype.isSubtask && i.fields.parent.map { parents.contains($0.key) } == true)
        }
    }

    /// Index the statuses once per board, shared by every lane. A status may appear in several
    /// columns, but twice in the same column still draws just one card.
    func lanes(_ swimlanes: Swimlanes) -> [Swimlanes.Lane] {
        let columns = columns
        let moving = moving  // Read the observable dictionary once per layout instead of once per card.
        var at: [String: [Int]] = [:]
        for (n, c) in columns.enumerated() {
            for s in Set(c.statuses.map(\.id)) { at[s, default: []].append(n) }
        }
        let all = issues
        let fold = swimlanes != .parent
        let parents = keys
        func columnIndexes(_ issue: Issue) -> [Int] {
            guard let indexes = at[moving[issue.key] ?? issue.fields.status.id] else { return [] }
            if fold, issue.fields.issuetype.isSubtask, let parent = issue.fields.parent, parents.contains(parent.key) {
                return []
            }
            return indexes
        }
        let empty = Array(repeating: [Issue](), count: columns.count)
        guard swimlanes != .none else {
            var grouped = empty
            for issue in all {
                for index in columnIndexes(issue) { grouped[index].append(issue) }
            }
            return [Swimlanes.Lane(id: "all", title: "", issues: all, columns: grouped)]
        }
        return swimlanes.lanes(all, columnCount: columns.count, columnsFor: columnIndexes)
    }

    /// Last run's board, read on the spot rather than after a hop to another thread: a board window calls this
    /// as it appears, so its first frame has the columns and cards instead of a blank window.
    func restore(_ state: AccountState, project: String) {
        self.state = state
        guard issues.isEmpty,
            let snap = state.boardSnapshots[project]
                ?? DiskCache.load(Snapshot.self, account: state.account, name: "board-\(project)")
        else { return }
        state.boardSnapshots[project] = snap
        apply(snap)
    }

    private func apply(_ snap: Snapshot) {
        boards = snap.boards
        board = snap.board
        config = snap.config
        sprints = snap.sprints
        sprint = snap.sprint
        quickFilters = snap.quickFilters
        issues = state.map { $0.writes.reconcile(snap.issues, since: $0.writes.versions, current: []) } ?? snap.issues
        (cardsBoard, cardsSprint, cardsFiltered) = (snap.board?.id, snap.sprint?.id, false)
        warmImages(issues)
    }

    /// Keep disk reads and SVG rasterization out of the first scroll into a lane.
    private func warmImages(_ cards: [Issue]) {
        guard let account = state?.account else { return }
        Task.detached(priority: .userInitiated) {
            ImageCache.warm(AccountState.imageURLs(cards, projects: [], me: nil), account: account)
        }
    }

    func load(_ state: AccountState, project: String) async {
        self.state = state
        projectKey = project
        isLoading = true
        let client = state.client
        if issues.isEmpty, let snap = state.boardSnapshots[project] { apply(snap) }
        if issues.isEmpty,
            let snap: Snapshot = await DiskCache.loadAsync(account: state.account, name: "board-\(project)")
        {
            // Last run's board at once; the network pass below replaces it piece by piece.
            state.boardSnapshots[project] = snap
            apply(snap)
        }
        boardGeneration += 1
        let gen = boardGeneration
        defer { if gen == boardGeneration { isLoading = false } }
        do {
            guard state.accepts(client) else { return }
            let boards = try await client.boards(project: project)
            guard gen == boardGeneration, state.accepts(client) else { return }
            self.boards = boards
            if !boards.contains(where: { $0.id == board?.id }) {
                board = boards.first { $0.type == "scrum" } ?? boards.first
            }
            await loadBoard(client)
        } catch {
            if gen == boardGeneration, state.accepts(client), !error.isOffline, !error.isCancelled {
                self.error = error.localizedDescription
            }
        }
    }

    func loadBoard(_ client: JiraClient) async {
        guard let board, state?.accepts(client) != false else { return }
        boardGeneration += 1
        fetching = false
        generation += 1  // the last board's cards still on their way must not land under this one
        let gen = boardGeneration
        isLoading = true
        defer { if gen == boardGeneration { isLoading = false } }
        do {
            async let cfg = client.boardConfiguration(board.id)
            async let sp = board.type == "scrum" ? client.sprints(board: board.id) : []
            async let qf = client.quickFilters(board: board.id)
            let c = try await cfg
            let s: [Sprint]
            // Only Jira's no is a board without sprints: any other failure would load and save its whole backlog.
            do { s = try await sp } catch let error as JiraError where [400, 403, 404].contains(error.status) { s = [] }
            let q = (try? await qf) ?? []
            guard gen == boardGeneration, state?.accepts(client) != false else { return }
            boardFailed = false
            config = c
            sprints = s
            quickFilters = q
            activeFilters = activeFilters.filter { id in quickFilters.contains { $0.id == id } }
            if !sprints.contains(where: { $0.id == sprint?.id }) {
                sprint = sprints.first { $0.state == "active" } ?? sprints.first
            }
            await loadIssues(client)
        } catch {
            guard gen == boardGeneration, state?.accepts(client) != false else { return }
            boardFailed = true
            dropOtherBoardsCards(board.id)
            if !error.isOffline, !error.isCancelled { self.error = error.localizedDescription }
        }
    }

    /// A board or sprint whose load failed must not go on showing the last one's cards under its name.
    private func dropOtherBoardsCards(_ id: Int) {
        guard cardsBoard != id || cardsSprint != sprint?.id, !issues.isEmpty else { return }
        issues = []
        cardsBoard = nil
    }

    /// On return, fetch recent cards and check that all the others still exist and are unchanged.
    /// A deletion or a move out of the project leaves no recent card. Any doubt about membership
    /// or order takes the usual full load. Only that load resets the ten-minute limit.
    private func unchangedOnReturn(
        _ client: JiraClient, state: AccountState, id: Int, sprint: Int?, since: Date, now: Date
    ) async throws -> Bool {
        let age = now.timeIntervalSince(since)
        guard client.account.oauth != nil, (0..<600).contains(age), cardsBoard == id, cardsSprint == sprint,
            !truncated, (51...1000).contains(issues.count), moving.isEmpty, ranking == 0, ranked <= since,
            !state.writes.hasPending, let project = issues.first?.fields.project?.key,
            issues.allSatisfy({ $0.fields.project?.key == project })
        else { return false }
        let cutoff = "-\(Int(age / 60) + 5)m"
        let ids = issues.map(\.id).joined(separator: ",")
        let old = "project = \"\(project)\" AND id in (\(ids)) AND updated < \(cutoff)"
        do {
            async let count = client.approximateCount(jql: old)
            let recent = try await client.boardIssues(
                id, sprint: sprint, jql: "updated >= " + cutoff, maxResults: 20, written: state.writes.recent)
            guard recent.nextPageToken == nil, recent.isLast != false,
                try await count + recent.issues.count == issues.count
            else { return false }
            let keys = Set(recent.issues.map(\.key))
            return issues.filter { keys.contains($0.key) } == recent.issues
        } catch let error as JiraError where [400, 403, 404].contains(error.status) {
            // A site may reject the additional JQL even when the ordinary board request works.
            return false
        }
    }

    /// Pages through the whole board, showing cards as each page lands.
    func loadIssues(_ client: JiraClient, prefetch: Bool = true, returning: Bool = false) async {
        guard let board, state?.accepts(client) != false else { return }
        if boardFailed { return await loadBoard(client) }
        generation += 1
        let gen = generation
        fetching = true
        defer { if gen == generation { fetching = false } }
        func current() -> Bool { gen == generation && state?.accepts(client) != false }
        let versions = state?.writes.versions ?? [:]
        let asked = Date.now
        let jql = filters.joined(separator: " AND ")
        var all: [Issue] = []
        var truncated = false
        let (id, sprintID, filter) = (board.id, sprint?.id, jql.isEmpty ? nil : jql)
        let since = lastFullLoad
        lastFullLoad = nil
        do {
            if returning, filter == nil, let since, let state,
                try await unchangedOnReturn(client, state: state, id: id, sprint: sprintID, since: since, now: asked),
                current(), state.writes.versions == versions, !state.writes.hasPending
            {
                lastFullLoad = since
                return
            }
            guard current(), !Task.isCancelled else { return }
            // The first page lands at once only while the board is empty; a refresh behind cards already on screen
            // would otherwise shrink the board to its first page and grow it back. Another board's cards go at once.
            let empty = issues.isEmpty || cardsBoard != id
            let first = try await client.boardIssues(
                id, sprint: sprintID, jql: filter, maxResults: empty || client.account.isServer ? 100 : 1000,
                written: state?.writes.recent ?? [])
            guard current() else { return }
            all = first.issues
            warmImages(all)
            if empty {
                issues = state?.writes.reconcile(all, since: versions, current: issues) ?? all
                (cardsBoard, cardsSprint, cardsFiltered) = (id, sprintID, filter != nil)
            }
            // ponytail: 2,000 cards at most; past that a board wants server-side filtering
            if let total = first.total {
                // Server says how many there are, so the rest go out four at a time rather than one after another: a
                // sprint or quick filter picked on a 1,000-card board waited ten round trips for its cards.
                let size = all.count
                let starts = size == 0 ? [] : Array(stride(from: size, to: min(total, 2000), by: size))
                for chunk in stride(from: 0, to: starts.count, by: 4) {
                    let pages = try await withThrowingTaskGroup(of: (Int, [Issue]).self) { group in
                        for start in starts[chunk..<min(chunk + 4, starts.count)] {
                            group.addTask {
                                (
                                    start,
                                    try await client.boardIssues(
                                        id, sprint: sprintID, jql: filter, nextPageToken: "\(start)"
                                    ).issues
                                )
                            }
                        }
                        var got: [(Int, [Issue])] = []
                        for try await page in group { got.append(page) }
                        return got.sorted { $0.0 < $1.0 }
                    }
                    guard current() else { return }
                    let more = pages.flatMap(\.1)
                    warmImages(more)
                    all += more
                }
                truncated = all.count >= 2000 && all.count < total
            } else {
                // Cloud names only the next page, so the rest come one after another in pages of up to 1,000.
                var token = first.nextPageToken
                while let next = token, all.count < 2000 {
                    let page = try await client.boardIssues(
                        id, sprint: sprintID, jql: filter, nextPageToken: next, maxResults: min(1000, 2000 - all.count))
                    guard current() else { return }
                    warmImages(page.issues)
                    all += page.issues
                    token = page.nextPageToken
                }
                truncated = token != nil
            }
        } catch {
            // The cards and the snapshot on disk stay as they were; a failed page must not empty them, unless they
            // are another board's.
            guard current() else { return }
            dropOtherBoardsCards(id)
            if !error.isOffline, !error.isCancelled { self.error = error.localizedDescription }
            return
        }
        if current() {
            if filter == nil { lastFullLoad = asked }
            self.truncated = truncated
            let before = (cardsBoard, cardsSprint) == (id, sprintID) ? issues : nil
            let fresh = state?.writes.reconcile(all, since: versions, current: issues) ?? all
            // ponytail: ten seconds for Jira's board index to follow a rank (0.7 s measured); what a colleague ranks
            // within them shows with the next load.
            issues = ranking > 0 || ranked > asked - 10 ? Self.order(fresh, as: issues.map(\.key)) : fresh
            if let before, before != issues { Speech.refreshed(issues.count) }
            (cardsBoard, cardsSprint, cardsFiltered) = (id, sprintID, filter != nil)
            saveSnapshot()
            if prefetch, let state {
                IssueListStore.prefetchDetails(all.map { ListRow(issue: $0, state: state) }, limit: 200)
            }
        }
    }

    func refreshBoard(manual: Bool = true, returning: Bool = false) async {
        guard !isLoading, !fetching, let state else { return }
        if manual { manualRefreshes += 1 }
        if board == nil || config == nil {
            await load(state, project: projectKey)
        } else {
            await loadIssues(state.client, prefetch: false, returning: returning && !manual)
        }
    }

    @ObservationIgnored private var refreshNumber = 0
    @ObservationIgnored private var latestRefresh: [String: Int] = [:]

    /// Menus, issue windows and the preview use the same staged values. Invalidate any older
    /// per-card request so its response cannot undo a later edit after that edit has settled.
    func apply(_ change: Session.IssueChange, account: UUID) {
        let touched = Set(change.targets.filter { $0.accountID == account }.map(\.key))
        guard !keys.isDisjoint(with: touched) else { return }
        var cards = issues
        for i in cards.indices where touched.contains(cards[i].key) {
            latestRefresh[cards[i].key] = nil
            change.change?(&cards[i])
        }
        issues = cards
    }

    /// The quick filters that are on, as JQL.
    private var filters: [String] { quickFilters.filter { activeFilters.contains($0.id) }.map { "(\($0.jql))" } }

    /// Adds the card of an issue just created, if the board, its sprint and its quick filters hold it. That one card is
    /// asked for, not the whole board again. A subtask folds into its parent, whose count is asked for too.
    /// ponytail: last, where Jira ranks a new issue; on a board in another order the next load moves it to its place.
    func add(_ key: String, client: JiraClient) async {
        guard let board else { return }
        let gen = generation
        let found = try? await client.boardIssues(
            board.id, sprint: sprint?.id, jql: (["key = \(key)"] + filters).joined(separator: " AND "), maxResults: 1,
            written: state?.writes.recent ?? [])
        guard gen == generation, let card = found?.issues.first, !keys.contains(key) else { return }
        issues.append(card)
        saveSnapshot()
        if card.fields.issuetype.isSubtask, let parent = card.fields.parent?.key, keys.contains(parent) {
            await refresh([parent], client: client)
        }
    }

    /// Refetches the cards a write touched, in place; the rest of the board stays exactly where it was.
    func refresh(_ keys: [String], client: JiraClient) async {
        guard !keys.isEmpty else { return }
        // A reload or another board picked since this went out owns the cards: an answer landing after it would put
        // older copies back, or this board's under the next one's name.
        let gen = generation
        refreshNumber += 1
        let number = refreshNumber
        for key in keys { latestRefresh[key] = number }
        defer {
            for key in keys where latestRefresh[key] == number { latestRefresh[key] = nil }
        }
        let written = state?.writes.recent ?? []
        // A search page holds 50 issues: a larger selection goes out in that many requests, together.
        let chunks = stride(from: 0, to: keys.count, by: 50).map { Array(keys[$0..<min($0 + 50, keys.count)]) }
        do {
            let fresh = try await withThrowingTaskGroup(of: [Issue].self) { group in
                for chunk in chunks {
                    group.addTask {
                        try await client.search(
                            jql: "key in (\(chunk.joined(separator: ","))) ", maxResults: 50, written: written
                        ).issues
                    }
                }
                var got: [String: Issue] = [:]
                for try await page in group { for f in page { got[f.key] = f } }
                return got
            }
            guard gen == generation else { return }
            // One write to the cards, not one a card: each went round every view reading them.
            var updated = issues
            for i in updated.indices where latestRefresh[updated[i].key] == number {
                if var f = fresh[updated[i].key] {
                    state?.writes.overlay(&f)
                    updated[i] = f
                }
            }
            issues = updated
            saveSnapshot()
        } catch {
            if gen == generation, !error.isOffline, !error.isCancelled { self.error = error.localizedDescription }
        }
    }

    func toggle(_ filter: QuickFilter, client: JiraClient) async {
        if activeFilters.contains(filter.id) {
            activeFilters.remove(filter.id)
        } else {
            activeFilters.insert(filter.id)
        }
        await loadIssues(client)
    }

    /// The status Jira accepted, even when a later drop already shows another column.
    @ObservationIgnored private var landed: [String: Status] = [:]

    /// Reserve a move synchronously, including a drop back into the original column before the
    /// first request completes. Only the last drop releases the card and refreshes it.
    @discardableResult
    func move(
        _ issue: Issue, to column: BoardConfiguration.Column, state: AccountState,
        publish: @escaping (Status) -> Void, finish: @escaping () -> Void,
        transfer: @escaping (Status) async throws -> Status
    ) -> Task<Void, Never>? {
        let key = issue.key
        let targets = Set(column.statuses.map(\.id))
        guard let destination = column.statuses.first?.id,
            !targets.contains(moving[key] ?? issue.fields.status.id)
        else { return nil }
        if landed[key] == nil { landed[key] = issue.fields.status }
        let turn = (turns[key] ?? 0) + 1
        turns[key] = turn
        moving[key] = destination
        let complete = state.writes.prepareCompletion(issue)
        if let status = state.transitionsByWorkflow[AccountState.workflowKey(issue)]?.first(where: {
            targets.contains($0.to.id)
        })?.to {
            publish(status)
        }
        return state.writes.enqueue([key]) { [self] in
            guard var confirmed = landed[key] else { return complete(nil) }
            var completed: Status?
            if !targets.contains(confirmed.id) {
                do {
                    confirmed = try await transfer(confirmed)
                    state.writes.committed(key, id: issue.id)
                    landed[key] = confirmed
                    completed = confirmed
                    Speech.transition(confirmed.name).confirmed(key)
                } catch {
                    OutgoingWrites.shared.refused([key], error, owner: state.account.writeOwner)
                    if !error.isCancelled { self.error = error.localizedDescription }
                }
            }
            guard turns[key] == turn else { return complete(nil) }
            complete(completed)
            (moving[key], turns[key], landed[key]) = (nil, nil, nil)
            publish(confirmed)
            saveSnapshot()
            finish()
        }
    }

    /// Shows a card dropped between two others of `column` there at once, and ranks it there in Jira once its move, if
    /// the drop made one, has landed. With either refused, or on a board in another order than Rank, the cards go back
    /// to the order they had.
    @discardableResult
    func rank(
        _ key: String, before: Bool, _ other: String, in column: BoardConfiguration.Column, state: AccountState
    ) -> Task<Void, Never>? {
        var cards = issues
        guard let from = cards.firstIndex(where: { $0.key == key }) else { return nil }
        let card = cards.remove(at: from)
        guard let at = cards.firstIndex(where: { $0.key == other }) else { return nil }
        cards.insert(card, at: before ? at : at + 1)
        let old = issues.map(\.key)
        issues = cards
        let id = board?.id
        ranking += 1
        return state.writes.enqueue([key, other]) { [self] in
            do {
                guard let now = issues.first(where: { $0.key == key })?.fields.status,
                    column.statuses.contains(where: { $0.id == now.id })
                else { throw CancellationError() }
                // Right after a rank the board's order may still trail it, and that one was allowed.
                if let id, ranked < .now - 10, try await !state.client.isRanked(board: id) {
                    throw CancellationError()
                }
                try await state.client.rank(key, before: before, other)
                ranked = .now
                Speech.save.confirmed(key)
            } catch {
                issues = Self.order(issues, as: old)
                OutgoingWrites.shared.refused([key], error, owner: state.account.writeOwner)
                if !error.isCancelled { self.error = error.localizedDescription }
            }
            ranking -= 1
            saveSnapshot()
        }
    }

    /// `cards` in the order of `keys`; one that is not among them keeps its place.
    private static func order(_ cards: [Issue], as keys: [String]) -> [Issue] {
        let at = Dictionary(zip(keys, 0...), uniquingKeysWith: { a, _ in a })
        var known = cards.filter { at[$0.key] != nil }.sorted { at[$0.key]! < at[$1.key]! }.makeIterator()
        return cards.map { at[$0.key] == nil ? $0 : known.next()! }
    }

    /// The transition must be looked up after the previous move has landed. Its id depends on
    /// the starting status, which may have changed since the drag began.
    func transfer(_ key: String, from old: Status, to column: BoardConfiguration.Column, client: JiraClient)
        async throws
        -> Status
    {
        let targets = Set(column.statuses.map(\.id))
        let transitions = try await client.transitions(key)
        guard let t = transitions.first(where: { targets.contains($0.to.id) }) else {
            error = String(localized: "No transition from \(old.name) to \(column.name) is allowed for \(key).")
            throw CancellationError()
        }
        try await client.transition(key, to: t.id)
        Bin.shared.put(.status(old), account: client.account, key: key)
        return t.to
    }
}

enum Swimlanes: String, CaseIterable {
    case none = "No Swimlanes"
    case assignee = "Assignee"
    case parent = "Parent"

    var title: String {
        switch self {
        case .none: String(localized: "No Swimlanes")
        case .assignee: String(localized: "Assignee")
        case .parent: String(localized: "Parent")
        }
    }

    struct Lane: Identifiable {
        let id: String
        let title: String
        var issues: [Issue]
        /// The lane's cards per board column, as drawn.
        var columns: [[Issue]] = []
    }

    /// Lanes in first-seen order, with the "nobody" lane last.
    func lanes(
        _ issues: [Issue], columnCount: Int = 0, columnsFor: (Issue) -> [Int] = { _ in [] }
    ) -> [Lane] {
        let key: (Issue) -> (String, String)? =
            switch self {
            case .none: { _ in ("all", "") }
            case .assignee: { $0.fields.assignee.map { ($0.accountId, $0.displayName) } }
            case .parent: { $0.fields.parent.map { ($0.key, $0.fields.summary) } }
            }
        var positions: [String: Int] = [:]
        var lanes: [Lane] = []
        let empty = Array(repeating: [Issue](), count: columnCount)
        var rest = Lane(id: "none", title: "", issues: [], columns: empty)
        func add(_ issue: Issue, to lane: inout Lane) {
            lane.issues.append(issue)
            for column in columnsFor(issue) { lane.columns[column].append(issue) }
        }
        for issue in issues {
            guard let (id, name) = key(issue) else {
                add(issue, to: &rest)
                continue
            }
            if let index = positions[id] {
                add(issue, to: &lanes[index])
            } else {
                positions[id] = lanes.count
                var lane = Lane(id: id, title: self == .parent ? "\(id)  \(name)" : name, issues: [], columns: empty)
                add(issue, to: &lane)
                lanes.append(lane)
            }
        }
        if !rest.issues.isEmpty {
            lanes.append(
                Lane(
                    id: rest.id,
                    title: self == .assignee ? String(localized: "Unassigned") : String(localized: "No parent"),
                    issues: rest.issues, columns: rest.columns))
        }
        return lanes
    }
}

struct BoardView: View {
    @AppStorage(AppZoom.key, store: .conductor) private var zoom = 100
    let target: BoardTarget
    @Environment(Session.self) private var session
    @Environment(\.dismiss) private var dismiss
    @State private var store = BoardStore()
    @AppStorage("boardSwimlanes", store: .conductor) private var swimlanes = Swimlanes.none
    /// The cards picked with clicks (⌘ adds one, ⇧ a run down the column) or the arrows; ↩ opens them.
    @State private var selection: Set<String> = []
    /// The card the last plain click or arrow landed on: where ⇧ runs from and the arrows move from.
    @State private var anchor: String?
    @FocusState private var focused: Bool
    private var projectKey: String { target.projectKey }
    private var state: AccountState? { session.state(target.accountID) }

    var body: some View {
        // Laid out once a pass and shared by the columns, headers, lane titles and subtitle: each worked the lanes
        // and columns out again, and the selection once per column (CON-314).
        let scale = AppZoom.scale(zoom)
        let laid = store.lanes(swimlanes)
        let picked = selected
        ScrollView(.horizontal) {
            if swimlanes == .none {
                HStack(alignment: .top, spacing: 12) {
                    ForEach(Array(zip(store.columns, laid.first?.columns ?? [])), id: \.0.id) { column, issues in
                        BoardColumn(
                            column: column, issues: issues, lane: store.issues, selection: selection,
                            selected: picked, select: select, onDrop: drop(column), write: write)
                    }
                }
                .padding(16)
            } else {
                // Headers stay put; only the lanes scroll vertically, inside the sideways scroll.
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 12) {
                        ForEach(Array(store.columns.enumerated()), id: \.element.id) { n, column in
                            // Counted the way the lanes draw them, so the header agrees with the cards below it.
                            BoardColumnHeader(column: column, count: laid.reduce(0) { $0 + $1.columns[n].count })
                                .frame(width: 280)
                        }
                    }
                    .padding(.horizontal, 16).padding(.top, 16)
                    ScrollView(.vertical) { lanes(laid, selected: picked) }
                }
            }
        }
        .padding(.top, toolbarGap)
        .environment(\.jira, state)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Backdrop())
        .background(NoCloseFade())
        // The arrows walk the cards as laid out: ↑↓ along a column, ←→ across at the same height; ↩ opens.
        .focusable().focusEffectDisabled().focused($focused)
        .onCopyCommand { keyItems(picked.map(\.key)) }
        .focusedSceneValue(\.refreshCommand, .board(store))
        .focusedSceneValue(
            \.selectedLinks, picked.isEmpty ? nil : picked.compactMap { state?.client.browseURL($0.key) }
        )
        .onChange(of: selection) { if !selection.isEmpty { focused = true } }
        .onKeyPress(.downArrow) { move(rows: 1) }
        .onKeyPress(.upArrow) { move(rows: -1) }
        .onKeyPress(.rightArrow) { move(columns: 1) }
        .onKeyPress(.leftArrow) { move(columns: -1) }
        .onKeyPress(keys: [.return, .space]) { _ in
            guard !selection.isEmpty, let state else { return .ignored }
            for key in selection { IssueWindows.open(IssueTarget(accountID: state.id, key: key)) }
            return .handled
        }
        .safeAreaInset(edge: .top, spacing: 0) { quickFilterBar }
        .overlay {
            if state == nil, let account = session.accounts.first(where: { $0.id == target.accountID }) {
                AccountConnection(account: account)
            } else if state == nil, !session.isSigningIn(target.accountID) {
                // A restored window whose account signed out, or one from a dev launch with a fresh account id.
                ContentUnavailableView {
                    Label("\(projectKey) isn't available", systemImage: "person.crop.circle.badge.xmark")
                } description: {
                    Text("The account this board belongs to is no longer signed in.")
                } actions: {
                    Button("Close") { dismiss() }
                }
                .task { if !session.accounts.contains(where: { $0.id == target.accountID }) { dismiss() } }
            } else if store.isLoading || state == nil, store.issues.isEmpty {
                ProgressView()
            } else if store.boards.isEmpty {
                ContentUnavailableView("No boards for \(projectKey)", systemImage: "rectangle.split.3x1")
            }
        }
        .navigationTitle(store.board?.name ?? projectKey)
        .navigationSubtitle(subtitle(laid))
        .toolbar(removing: scale > 1 || session.accounts.count > 1 ? .title : nil)
        .zoomableToolbar(id: "board", scale: scale) { scale in
            if scale > 1 || session.accounts.count > 1 {
                ToolbarItem(id: "boardTitle", placement: .navigation) {
                    VStack(alignment: .leading, spacing: 1) {
                        HStack(spacing: 8) {
                            Text(store.board?.name ?? projectKey).font(.headline)
                            if let state, session.accounts.count > 1 {
                                SiteBadge(name: state.title, color: state.color).layoutPriority(1)
                            }
                        }
                        Text(subtitle(laid)).font(.subheadline).foregroundStyle(.secondary)
                    }.lineLimit(1).frame(maxWidth: 250, alignment: .leading).toolbarZoom(scale).padding(
                        .leading, AppZoom.titleInset(scale))
                }.glassTitle()
            }
            // Hidden, never left out: AppKit gives every toolbar of one id the same items. A board without sprints took the
            // sprint picker from the other boards' windows, and a second board with sprints crashed on the doubled item
            // (CON-514).
            ToolbarItem(id: "boardPicker") {
                // Setters, not onChange: only a user's pick reloads, not the store's own assignments.
                // Menus pull down under the button; a pop-up picker centres its chosen row on the pointer and
                // can run off the top of the screen. With one board there is nothing to pick: the title names it.
                Menu {
                    // No entries while it is hidden, or macOS 15 lists it behind the toolbar's ».
                    ForEach(store.boards.count > 1 ? store.boards : []) { b in
                        Toggle(
                            b.name,
                            isOn: Binding(
                                get: { store.board == b },
                                set: { on in
                                    guard on else { return }
                                    store.board = b
                                    if let c = state?.client { Task { await store.loadBoard(c) } }
                                }))
                    }
                } label: {
                    Text(store.board?.name ?? String(localized: "Board")).lineLimit(1)
                }
                .frame(maxWidth: 220).fixedSize().toolbarZoom(scale)  // its own width, up to 220; the toolbar would squeeze it to "…"
            }
            .hidden(store.boards.count < 2)
            ToolbarItem(id: "sprintPicker") {
                Menu {
                    ForEach(store.sprints) { s in
                        Toggle(
                            sprintTitle(s),
                            isOn: Binding(
                                get: { store.sprint == s },
                                set: { on in
                                    guard on else { return }
                                    store.sprint = s
                                    if let c = state?.client { Task { await store.loadIssues(c) } }
                                }))
                    }
                } label: {
                    Text(store.sprint.map(sprintTitle) ?? String(localized: "Sprint")).lineLimit(1)
                }
                .frame(maxWidth: 260).fixedSize().toolbarZoom(scale)
            }
            .hidden(store.sprints.isEmpty)
            ToolbarItem(id: "swimlanes") {
                Menu {
                    ForEach(Swimlanes.allCases, id: \.self) { s in
                        Toggle(s.title, isOn: Binding(get: { swimlanes == s }, set: { if $0 { swimlanes = s } }))
                    }
                } label: {
                    Text(swimlanes.title)
                }
                .help("Group cards into swimlanes")
                .toolbarZoom(scale)
            }
            ToolbarItem(id: "openInBrowser") {
                Button {
                    if let c = state?.client {
                        NSWorkspace.shared.open(c.boardURL(project: projectKey, board: store.board?.id))
                    }
                } label: {
                    Label("Open in Browser", systemImage: "safari")
                }
                .help("Open this board on the web")
                .toolbarIcon(scale)
            }
            ToolbarItem(id: "refresh") {
                Button {
                    Task { await store.refreshBoard() }
                } label: {
                    Label("Refresh Board", systemImage: "arrow.clockwise")
                }
                .help("Refresh Board (⌘R)")
                .toolbarIcon(scale)
            }
        }
        .onReceive(session.issueChanges) { change in
            if let state { store.apply(change, account: state.id) }
        }
        .onReceive(session.created) { issue in
            if let state, issue.accountID == state.id { Task { await store.add(issue.key, client: state.client) } }
        }
        .onAppear { if let state { store.restore(state, project: projectKey) } }
        // Re-runs once sign-in completes after a restored launch.
        .task(id: "\(projectKey)|\(state?.id.uuidString ?? "")") {
            if let state { await store.load(state, project: projectKey) }
        }
        .modifier(
            WindowRefresh(surface: .board, hasOAuth: state?.account.oauth != nil, manual: store.manualRefreshes) {
                scope in
                guard let state, state.account.oauth != nil, NSApp.isActive,
                    !Connectivity.shared.offlineHosts.contains(state.host)
                else { return }
                Task { await store.refreshBoard(manual: false, returning: scope.returning) }
            }
        )
        .errorAlert($store.error)
        .interfaceZoom()
        .frame(minWidth: 700, minHeight: 400)
    }

    /// A row of columns per lane; the headers sit above, outside the vertical scroll.
    /// Lazy, so only the lanes in sight are built: fifty Parent lanes of four columns each were all made on the
    /// switch and laid out again while scrolling (CON-314).
    private func lanes(_ laid: [Swimlanes.Lane], selected: [Issue]) -> some View {
        LazyVStack(alignment: .leading, spacing: 18) {
            ForEach(laid) { lane in
                VStack(alignment: .leading, spacing: 8) {
                    let drawn = lane.columns.reduce(0) { $0 + $1.count }
                    Text("\(lane.title)  ·  \(drawn)").font(.headline).lineLimit(1)
                    HStack(alignment: .top, spacing: 12) {
                        ForEach(Array(zip(store.columns, lane.columns)), id: \.0.id) { column, issues in
                            BoardColumn(
                                column: column, issues: issues, lane: lane.issues, showsHeader: false,
                                selection: selection,
                                selected: selected, select: select, onDrop: drop(column), write: write)
                        }
                    }
                }
            }
        }
        .padding(.horizontal, 16).padding(.bottom, 16)
    }

    @ViewBuilder
    private var quickFilterBar: some View {
        if !store.quickFilters.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(store.quickFilters) { f in
                        let on = store.activeFilters.contains(f.id)
                        Button {
                            if let c = state?.client { Task { await store.toggle(f, client: c) } }
                        } label: {
                            Text(f.name).modifier(FilterChipStyle(active: on))
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(on ? .isSelected : [])
                        .help(f.jql)
                    }
                }
                .padding(.horizontal, 16).padding(.top, 8 - toolbarGap).padding(.bottom, 8)
            }
            .padding(.top, toolbarGap)
        }
    }

    private func sprintTitle(_ s: Sprint) -> String {
        s.state == "active" ? String(localized: "\(s.name) · active") : s.name
    }

    /// The selected cards, for a menu opened over one of them.
    private var selected: [Issue] { selection.isEmpty ? [] : store.issues.filter { selection.contains($0.key) } }

    /// A click on a card: ⌘ toggles it, ⇧ selects from the anchor down its column to it, a plain click picks it
    /// alone; the second click of a double-click opens it. One handler, read from the event: a separate
    /// double-tap recogniser made every single click wait out the double-click interval.
    private func select(_ key: String) {
        let event = NSApp.currentEvent
        let flags = event?.modifierFlags ?? []
        if event?.clickCount == 2, let state {
            IssueWindows.open(IssueTarget(accountID: state.id, key: key))
            return
        }
        if flags.contains(.command) {
            selection.formSymmetricDifference([key])
        } else if flags.contains(.shift), let anchor, let column = grid.first(where: { $0.contains(anchor) }),
            let a = column.firstIndex(of: anchor), let b = column.firstIndex(of: key)
        {
            selection.formUnion(column[min(a, b)...max(a, b)])
            return  // the anchor stays, so the next ⇧-click runs from the same card
        } else {
            selection = [key]
        }
        anchor = key
    }

    /// Runs a card menu's write, then refetches the touched cards so they show the result (or why there is none).
    private func write(_ keys: [String], _ op: @escaping @Sendable () async throws -> Void) {
        guard let state else { return }
        _ = state.writes.enqueue(keys) {
            do { try await op() } catch {
                OutgoingWrites.shared.refused(keys, error, owner: state.account.writeOwner)
                store.error = error.localizedDescription
            }
            for key in keys {
                state.writes.committed(key, id: store.issues.first { $0.key == key }?.id)
                session.touched(key)
            }
            Task { await store.refresh(keys, client: state.client) }
        }
    }

    /// The keys per column, top to bottom as drawn: lanes stack, so with lanes a column runs through all of them.
    private var grid: [[String]] { Self.grid(store.lanes(swimlanes), columns: store.columns.count) }

    static func grid(_ laid: [Swimlanes.Lane], columns: Int) -> [[String]] {
        (0..<columns).map { n in laid.flatMap { $0.columns[n].map(\.key) } }
    }

    private func move(rows: Int = 0, columns: Int = 0) -> KeyPress.Result {
        let grid = grid
        guard let sel = anchor, let c = grid.firstIndex(where: { $0.contains(sel) }),
            let r = grid[c].firstIndex(of: sel)
        else {
            anchor = grid.first { !$0.isEmpty }?.first  // nothing picked yet: the first card
            selection = anchor.map { [$0] } ?? []
            return anchor == nil ? .ignored : .handled
        }
        var column = max(0, min(grid.count - 1, c + columns))
        // Sideways, skip empty columns rather than stop at them.
        while grid[column].isEmpty, column + columns >= 0, column + columns < grid.count, columns != 0 {
            column += columns
        }
        guard !grid[column].isEmpty else { return .handled }
        anchor = grid[column][max(0, min(grid[column].count - 1, r + rows))]
        selection = anchor.map { [$0] } ?? []
        return .handled
    }

    private func drop(_ column: BoardConfiguration.Column) -> (String, BoardColumn.Slot?) -> Void {
        { key, slot in
            guard let st = state, let issue = store.issues.first(where: { $0.key == key }) else { return }
            let target = IssueTarget(accountID: st.id, key: key)
            let client = st.client
            store.move(issue, to: column, state: st) { status in
                session.announce([target]) { $0.fields.status = status }
            } finish: {
                session.touched(key)
                Task { await store.refresh([key], client: client) }
            } transfer: { old in
                try await store.transfer(key, from: old, to: column, client: client)
            }
            if let slot { store.rank(key, before: slot.before, slot.other, in: column, state: st) }
        }
    }

    /// Cards drawn right now: with lanes, subtasks stand on their own; without, they fold into their parent.
    private func subtitle(_ laid: [Swimlanes.Lane]) -> String {
        let cardCount = laid.reduce(0) { $0 + $1.columns.reduce(0) { $0 + $1.count } }
        var s = issues(cardCount)
        if store.truncated { s = String(localized: "\(s) (first 2000)") }
        if let sp = store.sprint { s = sp.name + " · " + s }
        return s
    }
}

/// Name, card count, and the WIP limit when the board sets one; red once the column is over it.
struct BoardColumnHeader: View {
    let column: BoardConfiguration.Column
    let count: Int

    var body: some View {
        let over = column.max.map { count > $0 } ?? false
        HStack {
            Text(column.name).font(.headline)
                // In the name: VoiceOver reads a heading's value as its level ("heading level 101").
                .accessibilityAddTraits(.isHeader).accessibilityLabel(
                    Text(verbatim: "\(column.name), \(issues(count))"))
            Text(column.max.map { "\(count) / \($0)" } ?? "\(count)")
                .accessibilityHidden(column.max == nil)  // the heading says the count; a limit is news of its own
                .font(.caption.weight(.semibold))
                .foregroundStyle(over ? Color.white : .secondary)
                .padding(.horizontal, 6).padding(.vertical, 1)
                .background(over ? AnyShapeStyle(.red) : AnyShapeStyle(.quaternary.opacity(0.6)), in: .capsule)
                .help(
                    column.max.map {
                        over ? String(localized: "WIP limit \($0), exceeded") : String(localized: "WIP limit \($0)")
                    } ?? "")
            Spacer()
        }
        .padding(.horizontal, 4)
    }
}

struct BoardColumn: View {
    let column: BoardConfiguration.Column
    let issues: [Issue]
    /// The cards of the whole lane: one dragged in from another lane changes column but takes no place here.
    let lane: [Issue]
    /// Off inside swimlanes, where the board shows headers once and scrolls as a whole.
    var showsHeader = true
    let selection: Set<String>
    /// The selected cards, board-wide: a menu over one of them acts on all.
    let selected: [Issue]
    let select: (String) -> Void
    var onDrop: (String, Slot?) -> Void
    /// Runs a card menu's write and refreshes the touched cards, as `IssueMenu` expects it.
    let write: ([String], @escaping @Sendable () async throws -> Void) -> Void
    @Environment(Session.self) private var session
    @Environment(\.jira) private var jira
    @State private var targeted = false
    @State private var slot: Slot?
    @State private var frames = Frames()

    /// Where a dragged card would be ranked: right before or after which card, and the height of the line that says so.
    struct Slot: Equatable {
        let other: String
        let before: Bool
        let y: CGFloat
    }
    /// The cards in sight while a drag is over the column. A class: a card that moves under the drag redraws nothing.
    private final class Frames { var of: [String: CGRect] = [:] }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if showsHeader {
                BoardColumnHeader(column: column, count: issues.count)
                ScrollView { LazyVStack(spacing: 8) { cards }.padding(2) }
            } else if issues.count > 12 {
                LazyVStack(spacing: 8) { cards }.padding(2)
            } else if !issues.isEmpty {
                // Defer a short column as one item. Estimating each card and divider separately
                // shifted visible lanes when scrolling back up (CON-314).
                LazyVStack { VStack(spacing: 8) { cards } }.padding(2).drawingGroup()
            }
        }
        .padding(10)
        .frame(width: 280)
        .frame(maxHeight: showsHeader ? .infinity : nil, alignment: .top)
        .frame(minHeight: showsHeader ? nil : 60, alignment: .top)
        .frosted(cornerRadius: 16, opacity: 0.45)  // lighter than the cards on it
        .overlay {
            // The ring alone fades: around the whole column, the animation faded a dropped card in as well.
            RoundedRectangle(cornerRadius: 16).strokeBorder(Color.accentColor, lineWidth: targeted ? 2 : 0)
                .animation(.easeOut(duration: 0.12), value: targeted)
        }
        .overlay(alignment: .top) {
            if let slot {
                Capsule().fill(Color.accentColor).frame(height: 2).padding(.horizontal, 12).offset(y: slot.y - 1)
            }
        }
        .background {
            DropZone { key, y in
                targeted = key != nil
                if key == nil { frames.of = [:] }
                slot = key.flatMap { place($0, at: y) }
            } drop: { key, y in
                onDrop(key, place(key, at: y))
            }
        }
        .coordinateSpace(.named("column"))
    }

    private func place(_ key: String, at y: CGFloat) -> Slot? {
        guard lane.contains(where: { $0.key == key }) else { return nil }
        let after = issues.firstIndex { $0.key == key }.map { issues.dropFirst($0 + 1).first?.key }
        let others = issues.compactMap { i in i.key == key ? nil : frames.of[i.key].map { (key: i.key, frame: $0) } }
        // Halfway between two cards, where the divider is. Dropped where it already is, a card takes no new place.
        if let next = others.first(where: { $0.frame.midY > y }) {
            return after == .some(next.key) ? nil : Slot(other: next.key, before: true, y: next.frame.minY - 8.5)
        }
        guard after != .some(nil), let last = others.last else { return nil }
        return Slot(other: last.key, before: false, y: last.frame.maxY + 8.5)
    }

    private var cards: some View {
        ForEach(issues) { issue in
            if issue.id != issues.first?.id { Divider().padding(.horizontal, 6) }
            BoardCard(
                issue: issue, selected: selection.contains(issue.key),
                deferred: !showsHeader && issues.count <= 12
            )
            .background {
                if targeted {
                    Color.clear.onGeometryChange(for: CGRect.self) {
                        $0.frame(in: .named("column"))
                    } action: {
                        frames.of[issue.key] = $0
                    }
                }
            }
            // One stop for VoiceOver, where the card was six: its press opens the issue, its menu moves it (Change
            // Status).
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(verbatim: issue.spokenLabel()))
            .accessibilityAddTraits(selection.contains(issue.key) ? [.isButton, .isSelected] : .isButton)
            .accessibilityAction {
                if let jira { IssueWindows.open(IssueTarget(accountID: jira.id, key: issue.key)) }
            }
            .accessibilityActions { Button("Copy Key") { copyToPasteboard(issue.key) } }
            .draggable(issue.key)
            .onTapGesture { select(issue.key) }
            .contextMenu {
                if let jira {
                    let issues = selection.contains(issue.key) ? selected : [issue]
                    IssueMenu(
                        issues: issues, state: jira, write: { write(issues.map(\.key), $0) })
                }
            }
        }
    }

}

/// The column behind its cards as a drop target of AppKit's: SwiftUI's own keeps the drag image over the landed card
/// for a third of a second.
private struct DropZone: NSViewRepresentable {
    /// The dragged card and the pointer's height in the column; no card once the drag is gone.
    let over: (String?, CGFloat) -> Void
    let drop: (String, CGFloat) -> Void

    func makeNSView(context: Context) -> Target {
        let v = Target()
        v.registerForDraggedTypes([.string])
        return v
    }
    func updateNSView(_ v: Target, context: Context) { v.zone = self }

    final class Target: NSView {
        var zone: DropZone?
        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }  // clicks are the cards' and the board's

        private func dragged(_ drag: any NSDraggingInfo) -> (String, CGFloat)? {
            drag.draggingPasteboard.string(forType: .string).map { ($0, convert(drag.draggingLocation, from: nil).y) }
        }
        override func draggingEntered(_ drag: any NSDraggingInfo) -> NSDragOperation { draggingUpdated(drag) }
        override func draggingUpdated(_ drag: any NSDraggingInfo) -> NSDragOperation {
            guard let (key, y) = dragged(drag) else { return [] }
            zone?.over(key, y)
            return .copy
        }
        override func draggingExited(_ drag: (any NSDraggingInfo)?) { zone?.over(nil, 0) }
        override func performDragOperation(_ drag: any NSDraggingInfo) -> Bool {
            guard let (key, y) = dragged(drag) else { return false }
            drag.enumerateDraggingItems(for: self, classes: [NSPasteboardItem.self]) { item, _, _ in
                item.imageComponentsProvider = { [] }
            }
            zone?.drop(key, y)
            zone?.over(nil, 0)
            return true
        }
    }
}

struct BoardCard: View {
    let issue: Issue
    var selected = false
    var deferred = false
    @Environment(\.appearsActive) private var active
    @ScaledMetric(relativeTo: .caption) private var captionScale: CGFloat = 1
    @Environment(\.jira) private var jira

    private var completion: IssueCompletion? { issue.isDone ? jira?.writes.closing[issue.key] : nil }

    /// Whole days since the last update, once a card has sat still for a week.
    private var staleDays: Int? {
        guard let u = issue.fields.updated, !issue.isDone else { return nil }
        let days = Calendar.current.dateComponents([.day], from: u, to: .now).day ?? 0
        return days >= 7 ? days : nil
    }

    var body: some View {
        // Use the same active and inactive selection colours as the issue list.
        let staleDays = self.staleDays
        let emphasized = selected && active
        let dim: Color = emphasized ? .selectionText.opacity(0.85) : .secondary
        VStack(alignment: .leading, spacing: 6) {
            Text(issue.fields.summary).font(.callout).lineLimit(3).fixedSize(horizontal: false, vertical: true)
                .modifier(CompletionTitle(done: issue.isDone, completion: completion, selected: emphasized, dim: dim))
            // The one-line strip is as tall as the avatar. Keep the natural height
            // when a key, a progress count or larger type could wrap.
            if deferred, singleLine(staleDays) {
                Color.clear.frame(height: 18).overlay {
                    LazyVStack { details(dim, emphasized, staleDays) }
                }
            } else {
                details(dim, emphasized, staleDays)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .environment(\.backgroundProminence, emphasized ? .increased : .standard)
        .background(
            emphasized
                ? AnyShapeStyle(Color.selectionBackground)
                : selected
                    ? AnyShapeStyle(Color(nsColor: .unemphasizedSelectedContentBackgroundColor))
                    : AnyShapeStyle(.background.opacity(0.7)),
            in: .rect(cornerRadius: 10)
        )
        .background(staleDays == nil ? .clear : .orange.opacity(0.12), in: .rect(cornerRadius: 10))
        .contentShape(.rect)
    }

    private func singleLine(_ days: Int?) -> Bool {
        captionScale <= 1 && issue.fields.subtasks?.isEmpty != false && (days ?? 0) < 10_000
            && issue.key.utf8.count <= 12 && issue.key.utf8.allSatisfy { $0 >= 32 && $0 < 127 }
    }

    private func details(_ dim: Color, _ emphasized: Bool, _ staleDays: Int?) -> some View {
        HStack(spacing: 6) {
            RemoteImage(url: issue.fields.issuetype.iconUrl, placeholder: "circle").frame(width: 14, height: 14)
                .padding(2).background(
                    emphasized ? Color.selectionText.opacity(0.9) : .clear, in: .rect(cornerRadius: 4)
                )
                .padding(-2)
                .accessibilityLabel(issue.fields.issuetype.name)
            Text(issue.key).font(.caption.monospaced()).foregroundStyle(dim)
            if let p = issue.subtaskProgress {
                Label("\(p.done)/\(p.total)", systemImage: "checklist").font(.caption2)
                    .foregroundStyle(p.done == p.total && !emphasized ? .green : dim).help(
                        "\(p.done) of \(p.total) subtasks done")
            }
            if let d = staleDays {
                Label("\(d)d", systemImage: "clock").font(.caption2).foregroundStyle(emphasized ? dim : .orange)
                    .help("Not updated for \(d) days")
            }
            Spacer(minLength: issue.isDone ? 12 : nil).overlay(alignment: .leading) {
                if issue.isDone {
                    BoardDoneMark(completion: completion).foregroundStyle(emphasized ? Color.selectionText : .green)
                }
            }
            if let p = issue.fields.priority { PriorityIcon(priority: p, size: 12) }
            Avatar(user: issue.fields.assignee, size: 18)
        }
    }
}
