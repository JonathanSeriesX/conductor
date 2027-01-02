import SwiftUI
import UniformTypeIdentifiers

/// The one query behind the list. Every sidebar entry is a preset of it; the chips edit it in place.
struct ListFilters: Hashable, Codable {
    // Raw values are saved with the filters (and Status's go into JQL), so they stay English; `title` is what the chips show.
    enum Scope: String, CaseIterable, Codable {
        case all = "Everything"
        case recent = "Recently viewed"
        case watching = "Watching"
        var title: String {
            switch self {
            case .all: String(localized: "Everything")
            case .recent: String(localized: "Recently viewed")
            case .watching: String(localized: "Watching")
            }
        }
    }
    enum Status: String, CaseIterable, Codable {
        case any = "Any status"
        /// Every status but the done ones. Its raw value is from when the chip said "Open": saved lists hold it.
        case notDone = "Open"
        case todo = "To Do"
        case inProgress = "In Progress"
        case done = "Done"
        var title: String {
            switch self {
            case .any: String(localized: "Any status")
            case .notDone:
                String(
                    localized: "status.notDone", defaultValue: "Not done",
                    comment: "Status filter chip: issues not done yet")
            case .todo: String(localized: "To Do", comment: "Jira status category")
            case .inProgress: String(localized: "In Progress", comment: "Jira status category")
            case .done: String(localized: "Done", comment: "Jira status category")
            }
        }
    }
    enum Assignee: String, CaseIterable, Codable {
        case any = "Any assignee"
        case me = "Assigned to me"
        case unassigned = "Unassigned"
        var title: String {
            switch self {
            case .any: String(localized: "Any assignee")
            case .me: String(localized: "Assigned to me")
            case .unassigned: String(localized: "Unassigned")
            }
        }
    }
    enum Reporter: String, CaseIterable, Codable {
        case any = "Any reporter"
        case me = "Reported by me"
        var title: String { self == .any ? String(localized: "Any reporter") : String(localized: "Reported by me") }
    }
    enum Updated: String, CaseIterable, Codable {
        case any = "Any time"
        case today = "Today"
        case week = "This week"
        case month = "This month"
        var title: String {
            switch self {
            case .any: String(localized: "Any time", comment: "Updated filter chip")
            case .today: String(localized: "Today", comment: "Updated filter chip")
            case .week: String(localized: "This week", comment: "Updated filter chip")
            case .month: String(localized: "This month", comment: "Updated filter chip")
            }
        }
    }

    /// The account id on Cloud, the username on Server (as `JiraUser.accountId` holds), and the name for the chip.
    struct Person: Hashable, Codable {
        let id: String
        let name: String
    }

    struct Sort: Hashable, Codable {
        enum Field: String, CaseIterable, Codable {
            case updated = "Updated"
            case created = "Created"
            case viewed = "Last viewed"
            case due = "Due date"
            case priority = "Priority"
            case type = "Type"
            case key = "Key"
            case status = "Status"
            var title: String {
                switch self {
                case .updated: String(localized: "Updated")
                case .created: String(localized: "Created")
                case .viewed: String(localized: "Last viewed")
                case .due: String(localized: "Due date")
                case .priority: String(localized: "Priority")
                case .type: String(localized: "Type")
                case .key: String(localized: "Key", comment: "Sort by issue key")
                case .status: String(localized: "Status")
                }
            }
            /// "sorted by date updated": the list header names the date each row shows.
            var headerTitle: String {
                switch self {
                case .updated: String(localized: "date updated", comment: "List header: sorted by …")
                case .created: String(localized: "date created", comment: "List header: sorted by …")
                case .viewed: String(localized: "date viewed", comment: "List header: sorted by …")
                case .due: String(localized: "due date", comment: "List header: sorted by …")
                case .priority: String(localized: "priority", comment: "List header: sorted by …")
                case .type: String(localized: "type", comment: "List header: sorted by …")
                case .key: String(localized: "key", comment: "List header: sorted by …")
                case .status: String(localized: "status", comment: "List header: sorted by …")
                }
            }
            var jql: String {
                switch self {
                case .updated: "updated"
                case .created: "created"
                case .viewed: "lastViewed"
                case .due: "duedate"
                case .priority: "priority"
                case .type: "issuetype"
                case .key: "key"
                case .status: "status"
                }
            }
            /// Where a pick of this field starts: due dates earliest first, statuses yet to do first, types A to Z,
            /// everything else newest or highest first.
            var startsDescending: Bool { ![.due, .status, .type].contains(self) }
            /// A direction in this field's own words, for the sort menu; the header keeps its arrow.
            func direction(descending d: Bool) -> String {
                switch self {
                case .updated, .created, .viewed:
                    d ? String(localized: "Newest first") : String(localized: "Oldest first")
                case .due: d ? String(localized: "Latest first") : String(localized: "Earliest first")
                case .priority: d ? String(localized: "Highest first") : String(localized: "Lowest first")
                // Keys are Latin in every language, so these keep A and Z where a type's "A to Z" is translated.
                case .key:
                    d
                        ? String(localized: "Sort.KeyZtoA", defaultValue: "Z to A")
                        : String(localized: "Sort.KeyAtoZ", defaultValue: "A to Z")
                case .type: d ? String(localized: "Z to A") : String(localized: "A to Z")
                case .status: d ? String(localized: "Completed first") : String(localized: "Yet To Do first")
                }
            }
        }
        var field: Field = .updated
        var descending = true
        var breaksTiesByKey: Bool { [.status, .type, .priority].contains(field) }
        /// Statuses go To Do, In Progress, Done (`Status.compare`) rather than in the site's own order, which is
        /// any order at all. Server cannot sort by category: `JiraClient.serverJQL` drops it there.
        /// Many issues share a status, a type or a priority, and Jira gave equals in any order, another one on each
        /// refresh: those sorts ask for the newest key first among them, as `areInOrder` puts them (CON-346).
        var clause: String {
            let d = descending ? "DESC" : "ASC"
            switch field {
            case .status: return "statusCategory \(d), status \(d), key DESC"
            case .priority, .type: return "\(field.jql) \(d), key DESC"
            default: return "\(field.jql) \(d)"
            }
        }

        /// The date a row shows at its trailing edge: the one the list is sorted by, else when it was created.
        func date(of i: Issue) -> Date? {
            switch field {
            case .updated: i.fields.updated
            case .viewed: i.fields.lastViewed ?? i.fields.updated
            case .due: i.fields.duedate.flatMap(DueDate.parse)
            case .created, .priority, .type, .key, .status: i.fields.created
            }
        }

        /// Client-side counterpart of `clause`, for merging pages from several sites into one list.
        func areInOrder(_ a: Issue, _ b: Issue) -> Bool {
            let r = compare(a, b)
            if r == .orderedSame {
                // A local re-sort must agree with Jira on a tie, in either direction: a date's equals come newest
                // issue first; a status's, a type's and a priority's by key, as `clause` asks for them.
                // Due dates have an explicit secondary sort in compare(_:_:).
                if !breaksTiesByKey, let x = Int(a.id), let y = Int(b.id), x != y {
                    return x > y
                }
                return a.key.localizedStandardCompare(b.key) == .orderedDescending
            }
            return descending ? r == .orderedDescending : r == .orderedAscending
        }

        /// `areInOrder` for the rows of one account, which show as Jira sends them: Jira counts an issue never viewed as
        /// viewed before all others, and puts the newest key first among those, whichever way the dates run (CON-509).
        func areInJirasOrder(_ a: Issue, _ b: Issue) -> Bool {
            guard field == .viewed, a.fields.lastViewed == nil || b.fields.lastViewed == nil else {
                return areInOrder(a, b)
            }
            if a.fields.lastViewed == nil, b.fields.lastViewed == nil {
                return a.key.localizedStandardCompare(b.key) == .orderedDescending
            }
            return (b.fields.lastViewed == nil) == descending
        }

        /// The sort field alone, as `areInOrder` reads it before the direction and the tie-break by key: two
        /// issues that tie here can come from Jira in any order, so a merge cannot put anything between them.
        func compare(_ a: Issue, _ b: Issue) -> ComparisonResult {
            let r: ComparisonResult
            switch field {
            case .updated: r = (a.fields.updated ?? .distantPast).compare(b.fields.updated ?? .distantPast)
            case .viewed:
                r = (a.fields.lastViewed ?? a.fields.updated ?? .distantPast).compare(
                    b.fields.lastViewed ?? b.fields.updated ?? .distantPast)
            case .created: r = (a.fields.created ?? .distantPast).compare(b.fields.created ?? .distantPast)
            case .due:
                // "2026-10-31" sorts as text; an undated issue goes last whichever way the dates run. Ties go by
                // key, the same way, as `jqlParts` asks Jira to.
                switch (a.fields.duedate, b.fields.duedate) {
                case (nil, nil): r = a.key.localizedStandardCompare(b.key)
                case (nil, _): return descending ? .orderedAscending : .orderedDescending
                case (_, nil): return descending ? .orderedDescending : .orderedAscending
                case (let da?, let db?):
                    r = da == db ? a.key.localizedStandardCompare(b.key) : da.compare(db)
                }
            case .priority:
                // Jira's priority ids count up from the highest, so "priority DESC" is the lowest id first.
                let (pa, pb) = (Int(a.fields.priority?.id ?? "") ?? .max, Int(b.fields.priority?.id ?? "") ?? .max)
                r = pa == pb ? .orderedSame : pa < pb ? .orderedDescending : .orderedAscending
            // By name, as Jira orders them, Cloud and Server alike.
            case .type: r = a.fields.issuetype.name.localizedStandardCompare(b.fields.issuetype.name)
            case .key: r = a.key.localizedStandardCompare(b.key)
            case .status: r = Conductor.Status.compare(a.fields.status, b.fields.status)
            }
            return r
        }

        /// An issue's subtasks or children in this order. They come in an order of their own (Jira's rank, the
        /// creation date), which ties keep: Swift's sort is stable, where `areInOrder` breaks ties by key.
        func ordered<T>(_ items: [T], by compare: (T, T) -> ComparisonResult) -> [T] {
            items.sorted {
                let r = compare($0, $1)
                return descending ? r == .orderedDescending : r == .orderedAscending
            }
        }
    }

    /// nil: every signed-in account, with a site badge on each row.
    var account: UUID? { didSet { if account != oldValue { assignedTo = nil } } }
    /// With `account` nil, a few of the accounts rather than all: still a unified list, under All Accounts.
    var accounts: Set<UUID>?
    /// A project key and a Jira favourite filter: both belong to one account, so they clear when the account changes.
    var project: String? { didSet { if project != oldValue { assignedTo = nil } } }
    var jiraFilter: Filter?
    var scope: Scope = .all
    /// Every list starts on Not done unless the Hide Done setting is off; the chip changes it per list.
    var status: Status = (UserDefaults.conductor.object(forKey: "hideDone") as? Bool ?? true) ? .notDone : .any
    var assignee: Assignee = .any
    /// One of the project's people instead of `assignee`'s built-ins: dropped with the project or account it came from.
    var assignedTo: Person?
    var reporter: Reporter = .any
    var type: String?
    var updated: Updated = .any
    var sort = Sort()
    /// The search box: free text, an issue key, or raw JQL.
    var text = ""

    var isActive: Bool { self != ListFilters() }
    func includes(_ id: UUID) -> Bool { account.map { $0 == id } ?? accounts?.contains(id) ?? true }
    /// The list's project when no account of the list has it any more: deleted on the site, or access taken away.
    /// An account whose projects are not known yet says nothing.
    @MainActor func goneProject(in states: [AccountState]) -> String? {
        guard let key = project else { return nil }
        let mine = states.filter { includes($0.id) }
        let known = mine.contains { $0.projects.isEmpty || $0.projects.contains { $0.key == key } }
        return mine.isEmpty || known ? nil : key
    }
    var isRawJQL: Bool { Self.looksLikeJQL(text) }

    /// JQL only when it has JQL's shape: a field and an operator, "in (…)" or "in" a function, "is [not] empty|null",
    /// or "order by". A bare "in" or "is" is a plain word, so "sign in" stays a text search instead of a 400.
    static func looksLikeJQL(_ q: String) -> Bool {
        q.range(
            of:
                #"(?i)(?:[\w.\[\]]+|"[^"]*"|'[^']*')\s*(?:!?[=~]|[<>]=?)|\bin(?:\s+\w+)?\s*\(|\bis\s+(?:not\s+)?(?:empty|null)\b|\border\s+by\b"#,
            options: .regularExpression) != nil
    }

    private var query: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
    var isKey: Bool { query.range(of: #"^[A-Za-z][A-Za-z0-9_]+-\d+$"#, options: .regularExpression) != nil }

    /// Return in a key search can only open a site included in the list. If several own the project,
    /// leave the choice to the user. An uncatalogued project keeps the first included site as a fallback.
    @MainActor func targetForKey(in states: [AccountState]) -> IssueTarget? {
        let key = query.uppercased()
        let project = key.prefix { $0 != "-" }
        let sites = states.filter { includes($0.id) }
        let owners = sites.filter { $0.projects.contains { $0.key == project } }
        guard owners.count <= 1, let site = owners.first ?? sites.first else { return nil }
        return IssueTarget(accountID: site.id, key: key)
    }

    /// Jira refuses a search with no restriction at all ("unbounded"), so the list says so instead of asking.
    var isBounded: Bool { isRawJQL || isKey || !restrictions.isEmpty }

    /// The queries a list loads, one after the other. Sorted by due date, two: the dated issues, then the undated.
    /// Jira puts undated issues first under "duedate DESC", in no fixed order, so on a long list the dated ones
    /// were pages away and the rows reshuffled on every load.
    var jqlParts: [String] {
        guard !isRawJQL, !isKey, sort.field == .due else { return [jql] }
        let order = sort.descending ? "DESC" : "ASC"
        func part(_ c: String, by: String) -> String {
            (restrictions + [c]).joined(separator: " AND ") + " ORDER BY " + by
        }
        return [
            part("duedate IS NOT EMPTY", by: "duedate \(order), key \(order)"),
            part("duedate IS EMPTY", by: "key \(order)"),
        ]
    }

    /// JQL for one account: the whole list, for its count and its cache.
    var jql: String {
        if isRawJQL { return query }
        if isKey { return "key = \"\(query.uppercased())\"" }
        let c = restrictions
        return (c.isEmpty ? "" : c.joined(separator: " AND ") + " ") + "ORDER BY " + sort.clause
    }

    private var restrictions: [String] {
        let q = query
        var c: [String] = []
        if let f = jiraFilter { c.append("filter = \(f.id)") }
        // Keys like IN or AND are JQL reserved words, hence the quotes.
        if let project { c.append("project = \"\(project)\"") }
        switch scope {
        case .all: break
        case .recent: c.append("issuekey IN issueHistory()")
        case .watching: c.append("watcher = currentUser()")
        }
        switch status {
        case .any: break
        case .notDone: c.append("statusCategory != Done")
        default: c.append("statusCategory = \"\(status.rawValue)\"")
        }
        switch assignee {
        case .any: break
        case .me: c.append("assignee = currentUser()")
        case .unassigned: c.append("assignee IS EMPTY")
        }
        if let assignedTo { c.append("assignee = \"\(assignedTo.id)\"") }
        if reporter == .me { c.append("reporter = currentUser()") }
        if let type { c.append("issuetype = \"\(type)\"") }
        let period: Calendar.Component? =
            switch updated {
            case .any: nil
            case .today: .day
            case .week: .weekOfYear
            case .month: .month
            }
        // From midnight on this Mac, as the rows name their days, in milliseconds: `startOfDay()` is midnight where the
        // Jira profile says the user is, and "Today" left out rows that read "Today" (CON-506).
        if let period, let start = Calendar.current.dateInterval(of: period, for: .now)?.start {
            c.append("updated >= \(Int(start.timeIntervalSince1970 * 1000))")
        }
        if !q.isEmpty {
            // Jira's index holds no "+", and Server takes one for an operator: "foo +" would be an error there.
            let escaped = q.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
                .replacingOccurrences(of: "+", with: " ")
            // Jira matches whole words, so the last plain word also counts as a prefix ("fil" finds Filler, as in
            // Mail), next to the search as typed: "filling*" skips the stemming that finds "fill" (CON-269).
            let last = q.split(whereSeparator: \.isWhitespace).last ?? ""
            if last.count >= 2, last.allSatisfy({ $0.isLetter || $0.isNumber }), !["AND", "OR", "NOT"].contains(last),
                !q.contains("\"")
            {
                c.append("(text ~ \"\(escaped)\" OR text ~ \"\(escaped)*\")")
            } else {
                c.append("text ~ \"\(escaped)\"")
            }
        }
        return c
    }
}

/// The built-in sidebar entries. Unified across accounts, or per account.
enum Smart: String, CaseIterable, Codable {
    case assigned, reported, recent, watching

    var title: String {
        switch self {
        case .assigned: String(localized: "Assigned to Me")
        case .reported: String(localized: "Reported by Me")
        case .recent: String(localized: "Recently Viewed")
        case .watching: String(localized: "Watching")
        }
    }

    var symbol: String {
        switch self {
        case .assigned: "person.crop.circle"
        case .reported: "quill"
        case .recent: "clock"
        case .watching: "eye"
        }
    }

    func filters(account: UUID?) -> ListFilters {
        var f = ListFilters()
        f.account = account
        switch self {
        case .assigned: f.assignee = .me
        case .reported:
            f.reporter = .me
            f.sort.field = .created
        case .recent:
            f.scope = .recent
            f.status = .any
            f.sort.field = .viewed
        case .watching: f.scope = .watching
        }
        return f
    }
}

/// A sidebar entry: a name for one `ListFilters`.
struct Preset: Identifiable, Hashable {
    let id: String
    let name: String
    let symbol: String
    let filters: ListFilters
    /// Saved by the user from the list, so it can be renamed and deleted; built-in ones can only be hidden.
    var custom = false
}

struct SidebarView: View {
    @Environment(Session.self) private var session
    @Environment(\.sidebarRowSize) private var rowSize
    @Environment(\.openWindow) private var openWindow
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.interfaceScale) private var scale
    /// The list's filters. The row that lights up is the preset they came from, chips and sort aside.
    @Binding var filters: ListFilters
    var focused: FocusState<Bool>.Binding
    @Binding var folder: LocalFolder?
    private enum Row: Hashable {
        case list(ListFilters)
        case folder(LocalFolder)
        var list: ListFilters? { if case .list(let f) = self { f } else { nil } }
    }

    init(
        filters: Binding<ListFilters>, focused: FocusState<Bool>.Binding,
        folder: Binding<LocalFolder?> = .constant(nil)
    ) {
        _filters = filters
        self.focused = focused
        _folder = folder
    }
    /// The row the clicks have left. One that shows only while picked stays until no second click can make a
    /// double-click any more: gone at once, it moved the next row under the pointer (CON-536).
    @State private var left: Left?
    private struct Left: Equatable {
        let row: Row
        let clicked = Date()
    }
    @State private var collapsed: Set<UUID> = []
    /// Each account's All Projects group, open or shut, kept across launches as Mail's sidebar keeps its folders.
    /// An account not toggled this launch reads its saved state; the dictionary is there so a toggle redraws.
    @State private var expandedAllProjects: [UUID: Bool] = [:]
    @State private var editingAccount: AccountState?
    @State private var editingPreset: Preset?
    @State private var sidebarError: String?
    @State private var signingOut: Account?
    @State private var updatingToken: Account?
    /// The account being dragged: shut to its header until the drag ends, so it moves as one.
    @State private var lifted: UUID?
    /// Where a dragged account would land, while one is over the list.
    @State private var accountDrop: AccountDrop.Target?
    @State private var dropFrames = DropFrames()

    // When a refresh reorders projects and moves rows across All Projects at once, AppKit can reenter
    // its height calculation in endUpdates. Apply the stars in the next sidebar update (CON-469).
    @State private var displayedStars: [UUID: Set<String>] = [:]
    /// Every row's list starts on this default (see `ListFilters.status`), so the rows are made again when it changes:
    /// the next one picked still had the old default (CON-506).
    @AppStorage("hideDone", store: .conductor) private var hideDone = true

    private func stars(_ state: AccountState) -> Set<String> { displayedStars[state.id] ?? state.starred }

    /// The rows an account shows, or its All Projects: all of them, or with it shut the current one alone, which goes
    /// too once another list is picked (CON-509). `current` has the one a click has just left as well (`left`).
    static func shown<R, ID: Equatable>(_ rows: [R], shut: Bool, current: [ID], by id: KeyPath<R, ID>) -> [R] {
        shut ? rows.filter { current.contains($0[keyPath: id]) } : rows
    }

    /// The selection must name a row the list actually contains. A shut account or project group still has the current
    /// one (`shown`).
    private func row(for filters: ListFilters) -> ListFilters? {
        let state = filters.account.flatMap(session.state)
        if filters.account != nil ? state == nil : session.states.count < 2 { return nil }
        // A subset can share an All Accounts title. Only a preset for the same sites owns the highlight.
        if let preset = session.preset(matching: filters) {
            return preset.filters.accounts == filters.accounts ? preset.filters : nil
        }
        guard let state, let key = filters.project, state.projects.contains(where: { $0.key == key }) else {
            return nil
        }
        var row = ListFilters()
        row.account = state.id
        row.project = key
        return row
    }

    var body: some View {
        let current = row(for: filters)
        let target: Row = folder.map(Row.folder) ?? .list(current ?? filters)
        ScrollViewReader { proxy in
            sidebar(target)
                .focused(focused)
                .onChange(
                    of: Dictionary(uniqueKeysWithValues: session.states.map { ($0.id, $0.starred) }), initial: true
                ) { old, new in
                    displayedStars = new
                    // Keep the open project selected when it moves under a closed All Projects group.
                    if let id = filters.account, let key = filters.project, old[id]?.contains(key) == true,
                        new[id]?.contains(key) == false, session.preset(matching: filters) == nil
                    {
                        expandedAllProjects[id] = true
                    }
                }
                // Offscreen rows may not have supplied their tags yet. Reveal the row after the list updates,
                // and again on keyboard entry if the user has scrolled away from it. At launch an account with no cache
                // comes in once Jira has answered and takes the row from the top down to its place, and then the bar of
                // its first download covers the last rows (CON-546).
                .background(
                    Reveal(row: target, loaded: session.states.count + warming.count) { proxy.scrollTo(target) })
                .onChange(of: focused.wrappedValue) {
                    if focused.wrappedValue { proxy.scrollTo(target) }
                }
                // An account opened again may have its current row out of view, not selected until seen, and an arrow
                // went to the top of the sidebar: the first one shows the row (CON-509).
                .onKeyPress(keys: [.upArrow, .downArrow]) { _ in
                    guard current != nil, folder == nil,
                        (NSApp.keyWindow?.firstResponder as? NSTableView)?.selectedRow == -1
                    else { return .ignored }
                    proxy.scrollTo(target)
                    return .handled
                }
        }
    }

    private func sidebar(_ picked: Row) -> some View {
        let selection = Binding<Row?>(
            get: { picked },
            set: { row in
                guard let row else { return }
                if let type = NSApp.currentEvent?.type, [.leftMouseDown, .leftMouseUp].contains(type) {
                    left = Left(row: left?.row ?? picked)
                }
                if case .list(let next) = row { filters = next }
                if case .folder(let next) = row { folder = next } else { folder = nil }
            })
        let _ = LaunchProbe.tick("sidebar.body")
        let _ = hideDone
        let rows = [picked, left?.row].compactMap { $0 }
        let unsaved = rows.compactMap(\.list).first { row(for: $0) == nil }
        let kept = rows.filter { $0 != unsaved.map(Row.list) }
        return List(selection: selection) {
            // An unsaved query gets a temporary row. Moving focus alone never replaces the query.
            if let unsaved {
                tinted(
                    session.title(for: unsaved), symbol: "line.3.horizontal.decrease.circle",
                    color: unsaved.account.flatMap(session.state)?.color
                )
                .tag(Row.list(unsaved)).id(Row.list(unsaved))
            }
            if session.states.count > 1
                || (session.states.isEmpty
                    && (Drafts.shared.count > 0 || !Outbox.shared.items.isEmpty || folder != nil))
            {
                Section("All Accounts") {
                    ForEach(session.presets(account: nil)) { presetRow($0, color: nil) }
                    localFolders(kept)
                }
            }
            ForEach(session.states) { st in
                Section(isExpanded: expandedBinding(st)) {
                    accountContent(st, kept: kept)
                } header: {
                    HStack(spacing: 4) {
                        Text(st.title)
                        if st.mark?.isRejectedSignIn == true {
                            // Only a new token helps here, so the mark asks for one.
                            Button {
                                updatingToken = st.account
                            } label: {
                                Image(systemName: "person.crop.circle.badge.exclamationmark")
                                    .accessibilityLabel("Sign-in was rejected")
                            }
                            .buttonStyle(.plain).foregroundStyle(.orange)
                            .help(
                                st.account.oauth != nil
                                    ? "Sign in with Atlassian again."
                                    : "Showing cached data. Sign-in was rejected: click to enter a new token.")
                        } else if isDown(st) {
                            Image(systemName: "wifi.exclamationmark").accessibilityLabel("Working Offline")
                                .foregroundStyle(.orange).help(
                                    "Showing cached data. \((st.mark ?? Connectivity.shared.failures[st.host])?.localizedDescription ?? "")"
                                )
                            if downCount == 1 { reconnectButton }
                        }
                    }
                    // Every click on the header toggles: the system's own header click skips the second click of a
                    // double-click, so clicking quickly lost every other one. The chevron handles its own clicks.
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(.rect)
                    .onTapGesture { withAnimation { expandedBinding(st).wrappedValue.toggle() } }
                    // The account moves as one, by its header, to a gap between accounts (`AccountDrop`): the List's
                    // own move offered gaps between rows, inside other accounts too, and dropped somewhere else.
                    .background {
                        if session.states.count > 1 {
                            HeaderDrag(id: st.id) { scale in
                                let r = ImageRenderer(content: accountChip(st).environment(\.colorScheme, colorScheme))
                                r.scale = scale
                                return r.nsImage
                            } lift: { up in
                                // The pointer already carries the account chip. Animating the fold
                                // slides the rows of the next account over the departing ones.
                                withoutAccountAnimation { lifted = up ? st.id : nil }
                            }
                        }
                    }
                    .onGeometryChange(for: CGRect.self) {
                        $0.frame(in: .global)
                    } action: {
                        dropFrames.headers[st.id] = $0
                    }
                    .contextMenu {
                        // No round of the account's tries a refused token again, and the refusal may have passed.
                        if st.mark?.isRejectedSignIn == true {
                            Button("Retry", systemImage: "arrow.clockwise") {
                                Task { await session.retry(st.account) }
                            }
                        }
                        Button("Edit Account…", systemImage: "pencil") { editingAccount = st }
                        Button("Refresh Projects", systemImage: "arrow.clockwise") {
                            Task {
                                do { try await st.refreshProjects() } catch {
                                    guard !error.isCancelled, !st.account.cacheAccess.isRemoved else { return }
                                    sidebarError = error.localizedDescription
                                }
                            }
                        }
                        .disabled(st.refreshingProjects)
                        Button(st.account.updateTokenTitle, systemImage: "key") { updatingToken = st.account }
                        Divider()
                        Button(
                            "Sign Out of \(st.title)…", systemImage: "rectangle.portrait.and.arrow.forward",
                            role: .destructive
                        ) { signingOut = st.account }
                    }
                }
                // After the section: the List hides everything in one that is shut.
                if collapsed.contains(st.id) && lifted != st.id {
                    accountContent(st, kept: kept, shut: true)
                }
            }
            // The end of the accounts, where a dragged account lands last. Only while dragging: it takes a row's room.
            // From the lift on: one that came with the first update over the list was not there for it.
            if lifted != nil || accountDrop != nil {
                Section {
                } header: {
                    Color.clear.frame(height: 1)
                        .onGeometryChange(for: CGRect.self) {
                            $0.frame(in: .global)
                        } action: {
                            dropFrames.end = $0
                        }
                }
            }
            // Accounts that failed at launch with nothing cached: the live header's marks, the rest in its menu.
            ForEach(session.accounts.filter { session.unreachable[$0.id] != nil }, id: \.id) { account in
                let error = session.unreachable[account.id]
                Section {
                } header: {
                    HStack(spacing: 4) {
                        Text(verbatim: session.accountName(account))
                        if error?.isRejectedSignIn == true {
                            Button {
                                updatingToken = account
                            } label: {
                                Image(systemName: "person.crop.circle.badge.exclamationmark")
                                    .accessibilityLabel("Sign-in was rejected")
                            }
                            .buttonStyle(.plain).foregroundStyle(.orange)
                            .help(
                                account.oauth != nil
                                    ? "Sign in with Atlassian again."
                                    : "Sign-in was rejected: click to enter a new token.")
                        } else if error?.isQuota == true {
                            Image(systemName: "hourglass").accessibilityLabel("Updates are paused")
                                .foregroundStyle(.orange).help(Text(verbatim: JiraError.quotaReason))
                        } else {
                            Image(systemName: "wifi.exclamationmark").accessibilityLabel("Working Offline")
                                .foregroundStyle(.orange).help(
                                    "Couldn't connect. \(error?.localizedDescription ?? "")")
                            if downCount == 1 { reconnectButton }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(.rect)
                    .contextMenu {
                        Button("Retry", systemImage: "arrow.clockwise") { Task { await session.retry(account) } }
                        Button(account.updateTokenTitle, systemImage: "key") { updatingToken = account }
                        Divider()
                        Button("Sign Out…", systemImage: "rectangle.portrait.and.arrow.forward", role: .destructive) {
                            signingOut = account
                        }
                    }
                }
            }
        }
        .listStyle(.sidebar)
        .task(id: left) {
            guard left != nil else { return }
            repeat {
                do { try await Task.sleep(for: .seconds(NSEvent.doubleClickInterval)) } catch { return }
            } while NSEvent.pressedMouseButtons != 0  // the second click, not let go yet
            left = nil
        }
        // The part in view: the title bar sits above it and the bottom bar below.
        .onGeometryChange(for: CGRect.self) {
            $0.frame(in: .global)
        } action: {
            dropFrames.list = $0
        }
        .onDrop(
            of: [.conductorAccount],
            delegate: AccountDrop(session: session, frames: dropFrames, scale: scale, target: $accountDrop)
        )
        .overlay(alignment: .topLeading) {
            if let y = accountDrop?.y {
                InsertionLine().padding(.leading, 20).padding(.trailing, 11).offset(y: y - 3.5)
            }
        }
        .navigationTitle("Conductor")
        .bottomBar {
            let offline = downCount > 1 || (downCount == 0 && Connectivity.shared.isOffline)
            if offline || !warming.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    if offline {
                        HStack {
                            Label("Working Offline", systemImage: "wifi.slash").foregroundStyle(.secondary)
                            Spacer()
                            reconnectButton
                        }
                    }
                    if !warming.isEmpty {
                        // One bar for every account: the first download of an account, or a catch-up after launch.
                        VStack(alignment: .leading, spacing: 4) {
                            ProgressView(
                                value: warming.map { $0.warmProgress ?? 0 }.reduce(0, +) / Double(warming.count)
                            )
                            .progressViewStyle(.linear).controlSize(.small)
                            Text(
                                warming.count == 1
                                    ? warming[0].warmLabel
                                    : String(localized: "Downloading issues for \(warming.count) accounts…")
                            )
                            .font(.caption).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 14).padding(.vertical, 8)
            }
        }
        // Double-click (or ↩) on a project row opens its board. Read here, not with a double-tap recogniser on the
        // row: that made every single click wait out the double-click interval before the list switched.
        .contextMenu(forSelectionType: Row.self) { _ in
        } primaryAction: { rows in
            guard case .list(let f) = rows.first, let id = f.account, let key = f.project else { return }
            var bare = ListFilters()
            (bare.account, bare.project) = (id, key)
            if f == bare { openWindow(id: "board", value: BoardTarget(accountID: id, projectKey: key)) }
        }
        .sheet(item: $updatingToken) { LoginView(isSheet: true, updating: $0) }
        .sheet(item: $editingAccount) { st in
            VStack(alignment: .leading, spacing: 14) {
                Text(st.host).font(.headline)
                AccountEditor(st) { editingAccount = nil }
            }
            .frame(width: 440).padding(20)
        }
        .errorAlert($sidebarError)
        .signOutDialog($signingOut, session: session)
        .sheet(item: $editingPreset) { preset in
            FilterEditor(filters: preset.filters, editing: preset)
        }
    }

    /// Read progress only on the first download, never on every tick of a catch-up pass.
    private var warming: [AccountState] { session.states.filter { $0.warmIsFirst && $0.warmProgress != nil } }
    /// Showing cached data because its site isn't answering: its check failed, or a later read did.
    private func isDown(_ st: AccountState) -> Bool {
        (st.mark != nil && st.mark?.isRejectedSignIn != true) || Connectivity.shared.offlineHosts.contains(st.host)
    }
    /// Live accounts down plus those that never connected; a rejected token is not down, it needs a new one.
    private var downCount: Int {
        session.states.count(where: isDown) + session.unreachable.values.count { !$0.isRejectedSignIn && !$0.isQuota }
    }
    /// One account down gets its own retry beside its mark; two or more share Working Offline at the bottom.
    private var reconnectButton: some View {
        Button {
            Task { await session.reconnect() }
        } label: {
            Image(systemName: "arrow.clockwise")
        }
        .buttonStyle(.plain).foregroundStyle(.secondary)
        .help("Try to reconnect now. Conductor also retries on its own every 20 seconds.")
    }

    private func projectsExpanded(_ id: UUID) -> Bool {
        expandedAllProjects[id] ?? UserDefaults.conductor.bool(forKey: "allProjectsExpanded.\(id)")
    }

    @ViewBuilder private func localFolders(_ kept: [Row], shut: Bool = false) -> some View {
        let count = Drafts.shared.count
        if count > 0 && (!shut || kept.contains(.folder(.drafts))) {
            tinted(String(localized: "Drafts"), symbol: "doc.text", color: nil)
                .badge(count).tag(Row.folder(.drafts)).id(Row.folder(.drafts))
        }
        let pending = Outbox.shared.items.count
        if (pending > 0 && !shut) || kept.contains(.folder(.outbox)) {
            tinted(String(localized: "Outbox"), symbol: "tray.and.arrow.up", color: pending > 0 ? .orange : .secondary)
                .badge(pending).tag(Row.folder(.outbox)).id(Row.folder(.outbox))
        }
    }

    /// An account's rows, or with it shut the one of the list on screen, as it looks in its place.
    @ViewBuilder
    private func accountContent(_ st: AccountState, kept: [Row], shut: Bool = false) -> some View {
        let presets = session.presets(account: st)
        let lists = kept.compactMap(\.list).filter { $0.account == st.id }
        let projects = lists.filter { list in !presets.contains { $0.filters == list } }.compactMap(\.project)
        let starred = stars(st)
        let others = st.projects.filter { !starred.contains($0.key) }
        ForEach(Self.shown(presets, shut: shut, current: lists, by: \.filters)) { presetRow($0, color: st.color) }
        if session.states.count == 1 { localFolders(kept, shut: shut) }
        ForEach(
            Self.shown(st.projects.filter { starred.contains($0.key) }, shut: shut, current: projects, by: \.key)
        ) { projectRow($0, st) }
        if !shut {
            DisclosureGroup(
                isExpanded: Binding(
                    get: { projectsExpanded(st.id) },
                    set: { open in
                        folding { expandedAllProjects[st.id] = open }
                        UserDefaults.conductor.set(open, forKey: "allProjectsExpanded.\(st.id)")
                    }
                )
            ) {
                // The starred ones sit above already; a second row for the same list would light up with the first.
                ForEach(others) { projectRow($0, st) }
            } label: {
                tinted(
                    String(localized: "All Projects"), symbol: "folder.on.folder", color: st.color, iconScale: 0.85
                )
                .background(ProjectCollapse(expanded: projectsExpanded(st.id)))
            }
        }
        if shut || !projectsExpanded(st.id) {
            // Out of the group, so moved in by hand as far as the List moves the group's rows in.
            ForEach(Self.shown(others, shut: true, current: projects, by: \.key)) {
                projectRow($0, st).padding(.leading, 12)
            }
        }
    }

    private func presetRow(_ p: Preset, color: Color?) -> some View {
        tinted(p.name, symbol: p.symbol, color: color)
            .tag(Row.list(p.filters)).id(Row.list(p.filters))
            .contextMenu {
                if p.custom {
                    Button("Edit Filter…", systemImage: "pencil") { editingPreset = p }
                    // No question: the filter goes to the Bin (Window menu) and can come back from there.
                    Button("Delete", systemImage: "trash", role: .destructive) {
                        leave(p) { session.removePreset(p.id) }
                    }
                } else {
                    Button("Hide", systemImage: "eye.slash") { leave(p) { session.hidePreset(p.id) } }
                }
            }
    }

    /// An entry deleted or hidden while on screen takes the list with it, to the project it was saved from, else to
    /// the first entry of its section: left alone, the list went on showing it with no row lit (CON-296).
    private func leave(_ p: Preset, by remove: () -> Void) {
        let shown = p.filters.accounts == filters.accounts && session.preset(matching: filters)?.id == p.id
        remove()
        guard shown else { return }
        var next = ListFilters()
        (next.account, next.project) = (p.filters.account, p.filters.project)
        if p.filters.project == nil {
            next = session.presets(account: p.filters.account.flatMap(session.state)).first?.filters ?? filters
        }
        filters = next
    }

    // Keep icons inside the system's single-line row. Scaling alone changes only the drawing. If AppKit
    // remeasures a taller row as it comes back onscreen, it drops that row's slide animation (CON-472).
    private var iconHeight: CGFloat { rowSize == .small ? 16 : 18 }

    /// A sidebar label whose icon carries the account colour; unified entries take the accent. Every icon goes grey
    /// with the window, as the system's own do. The colour is set here for every icon: one left to the system's
    /// sidebar tint went missing for a few frames while a reopened window became key.
    private func tinted(_ title: String, symbol: String, color: Color?, iconScale: CGFloat = 1) -> some View {
        Label {
            Text(title).lineLimit(rowSize == .large ? nil : 1)
        } icon: {
            SidebarIcon(symbol: symbol, color: color ?? .accentColor)
                .scaleEffect(iconScale)
                .frame(maxHeight: iconHeight)
        }
    }

    /// A dragged account: its colour and name, as Settings lists it, in one piece.
    private func accountChip(_ st: AccountState) -> some View {
        Label {
            Text(st.title)
        } icon: {
            Image(systemName: "circle.fill").foregroundStyle(st.color).imageScale(.small)
        }
        .padding(.horizontal, 10).padding(.vertical, 5)
        .background(.background, in: .capsule)
    }

    private func expandedBinding(_ st: AccountState) -> Binding<Bool> {
        Binding(
            get: { !collapsed.contains(st.id) && lifted != st.id },
            set: { open in folding { if open { collapsed.remove(st.id) } else { collapsed.insert(st.id) } } })
    }

    /// The List's own chevrons animate its rows through the binding they set: not with Reduce Motion.
    private func folding(_ change: () -> Void) {
        left = nil
        Motion.reduced ? withoutAccountAnimation(change) : change()
    }

    private func projectRow(_ p: Project, _ st: AccountState) -> some View {
        var row = ListFilters()
        row.account = st.id
        row.project = p.key
        return Label {
            Text(p.name).lineLimit(rowSize == .large ? nil : 1)
        } icon: {
            RemoteImage(url: p.avatar, placeholder: "folder")  // greys itself behind another window
                .environment(\.jira, st)
                .frame(width: 18, height: 18)
                .clipShape(.rect(cornerRadius: 4))
                .frame(maxHeight: iconHeight)
        }
        .tag(Row.list(row)).id(Row.list(row))
        .contextMenu {
            if !st.account.isServer {
                let starred = st.starred.contains(p.key)
                Button {
                    let owner = st.account.writeOwner
                    _ = OutgoingWrites.shared.track([p.key], owner: owner) {
                        do { try await st.setStarred(!starred, project: p) } catch {
                            guard !error.isCancelled, !owner.access.isRemoved else { return }
                            OutgoingWrites.shared.refused([p.key], error, owner: owner)
                            sidebarError = error.localizedDescription
                        }
                    }
                } label: {
                    if starred {
                        Label("Remove from Starred", systemImage: "star.slash")
                    } else {
                        Label("Add to Starred", systemImage: "star")
                    }
                }
                .disabled(st.pendingStars[p.id] != nil)
                Divider()
            }
            Button("Open Board", systemImage: "rectangle.split.3x1") {
                openWindow(id: "board", value: BoardTarget(accountID: st.id, projectKey: p.key))
            }
            Button("Open in Browser", systemImage: "safari") {
                NSWorkspace.shared.open(st.client.boardURL(project: p.key))
            }
            Button("New Issue in \(p.name)…", systemImage: "plus") {
                folder = nil
                filters = row
                openWindow(id: "create", value: CreateRequest(accountID: st.id, projectKey: p.key))
            }
        }
    }
}

/// Puts the current row in sight in the frame that has the list's new rows. A turn of the run loop later, a launch had
/// shown the top of the sidebar first, then moved (CON-546).
private struct Reveal: NSViewRepresentable {
    let row: AnyHashable
    /// Grows as an account's rows come in, and with the bar that covers the last ones.
    let loaded: Int
    let show: () -> Void

    func makeNSView(context: Context) -> Marker { Marker() }
    func updateNSView(_ view: Marker, context: Context) {
        if view.row != row || loaded > view.loaded {
            view.show = show
            view.needsDisplay = true
        }
        (view.row, view.loaded) = (row, loaded)
    }

    final class Marker: NSView {
        var row: AnyHashable?
        var loaded = 0
        var show: (() -> Void)?
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        // The list has its new rows by now, as for `ProjectCollapse`.
        override func viewWillDraw() {
            super.viewWillDraw()
            guard let show else { return }
            self.show = nil
            show()
        }
    }
}

/// On the first collapse after launch AppKit slides the rows it has already shown. Rows first coming into
/// view appear over the departing projects. Give just those rows the motion of the closing group (CON-474).
private struct ProjectCollapse: NSViewRepresentable {
    let expanded: Bool

    func makeNSView(context: Context) -> Marker { Marker() }
    func updateNSView(_ view: Marker, context: Context) {
        if view.expanded && !expanded {
            view.closing = true
            view.needsDisplay = true
        }
        view.expanded = expanded
    }

    final class Marker: NSView {
        var expanded = false
        var closing = false
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        // The new rows and AppKit's animations are both in place just before the first frame.
        override func viewWillDraw() {
            super.viewWillDraw()
            guard closing else { return }
            closing = false
            guard let table = enclosingScrollView?.documentView as? NSOutlineView else { return }
            let row = table.row(for: self)
            guard row >= 0 else { return }
            let edge = table.rect(ofRow: row).maxY
            guard let clip = table.subviews.first(where: { $0.frame.minY == edge && $0.frame.height == 0 }),
                let fold = clip.layer?.animation(forKey: "bounds") as? CABasicAnimation,
                let start = fold.fromValue as? CGRect
            else { return }
            // The open project's row comes in under the group, in a clip of its own, and the rest move up by that
            // much less (CON-509).
            let next = row + 1 < table.numberOfRows ? table.rowView(atRow: row + 1, makeIfNecessary: false) : nil
            let kept = next.map { $0.superview === table ? 0 : $0.frame.height } ?? 0

            let slide = CABasicAnimation(keyPath: "position.y")
            slide.duration = fold.duration
            slide.timingFunction = fold.timingFunction
            table.enumerateAvailableRowViews { view, index in
                guard index > row, view.superview === table, let layer = view.layer,
                    layer.animation(forKey: "position") == nil
                else { return }
                let y = table.rect(ofRow: index).minY + (layer.position.y - view.frame.minY)
                slide.fromValue = y + start.height - kept
                slide.toValue = y
                layer.add(slide, forKey: "position")
            }
        }
    }
}

/// Match the selected text colour: an accent icon vanished on the accent selection.
private struct SidebarIcon: View {
    let symbol: String
    let color: Color
    @Environment(\.backgroundProminence) private var prominence
    /// Read here, not by the sidebar: there, every switch to or from the app re-rendered the whole sidebar for it.
    @Environment(\.appearsActive) private var active

    var body: some View {
        FilterIcon.image(symbol).foregroundStyle(
            prominence == .increased ? .selectionText : active ? color : .secondary)
    }
}

/// Presses on an account's header, seen before the List gets them: a drag lifts the account, with its chip in hand
/// and its id in a type of its own, so it drops only where `AccountDrop` takes it; a click goes on to the header. The
/// List drags a section header only through its own move, and turns any other drag into a selection of rows.
private struct HeaderDrag: NSViewRepresentable {
    let id: UUID
    let image: (_ scale: CGFloat) -> NSImage?
    let lift: (Bool) -> Void

    func makeNSView(context: Context) -> DragView { DragView() }
    func updateNSView(_ view: DragView, context: Context) { view.drag = self }

    final class DragView: NSView {
        var drag: HeaderDrag?
        private var down: NSPoint?
        nonisolated(unsafe) private var monitor: Any?

        deinit { if let monitor { NSEvent.removeMonitor(monitor) } }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseDragged, .leftMouseUp]) {
                [weak self] e in
                guard let self, e.window === self.window else { return e }
                return self.handle(e)
            }
        }

        private func handle(_ e: NSEvent) -> NSEvent? {
            switch e.type {
            case .leftMouseDown:
                let plain = e.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty
                down = plain && convert(bounds, to: nil).contains(e.locationInWindow) ? e.locationInWindow : nil
                return e
            case .leftMouseDragged:
                guard let d = down, let drag else { return e }
                // Short of a drag the List must not see it either: it would start selecting rows.
                guard hypot(e.locationInWindow.x - d.x, e.locationInWindow.y - d.y) >= 4 else { return nil }
                down = nil
                let item = NSPasteboardItem()
                item.setString(drag.id.uuidString, forType: .init(UTType.conductorAccount.identifier))
                let dragging = NSDraggingItem(pasteboardWriter: item)
                if let image = drag.image(window?.backingScaleFactor ?? 2) {
                    // The chip's text over the header's, the pointer where it took hold.
                    let at = convert(d, from: nil)
                    dragging.setDraggingFrame(
                        NSRect(origin: NSPoint(x: -10, y: at.y - image.size.height / 2), size: image.size),
                        contents: image)
                }
                AccountDragSource.shared.begin(lift: drag.lift, scrolling: enclosingScrollView)
                beginDraggingSession(with: [dragging], event: e, source: AccountDragSource.shared)
                return nil
            default:
                down = nil
                return e
            }
        }
    }
}

/// The account drag's source. One that outlives the header it started from, which can scroll out of view and go, and
/// scrolls the sidebar while the pointer is near its top or bottom, as the List does for its own drags.
@MainActor private final class AccountDragSource: NSObject, NSDraggingSource {
    static let shared = AccountDragSource()
    private var lift: ((Bool) -> Void)?
    private weak var scrollView: NSScrollView?
    private var pointer: NSPoint?
    private var timer: Timer?

    func begin(lift: @escaping (Bool) -> Void, scrolling scrollView: NSScrollView?) {
        (self.lift, self.scrollView) = (lift, scrollView)
        lift(true)
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext)
        -> NSDragOperation
    {
        context == .withinApplication ? .move : []
    }

    func draggingSession(_ session: NSDraggingSession, movedTo screenPoint: NSPoint) {
        pointer = screenPoint
        guard timer == nil else { return }
        // In the common modes: a drag runs the loop in its own, where a plain timer never fires.
        let t = Timer(timeInterval: 1.0 / 60, repeats: true) { _ in MainActor.assumeIsolated { Self.shared.scroll() } }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        timer?.invalidate()
        (timer, pointer) = (nil, nil)
        lift?(false)
        lift = nil
    }

    /// Within 24 points of an edge in view, or past it, the list scrolls that way, faster the further in.
    private func scroll() {
        guard let sv = scrollView, let w = sv.window, let doc = sv.documentView, let pointer else { return }
        let clip = sv.contentView
        let at = clip.convert(w.convertPoint(fromScreen: pointer), from: nil)
        let b = clip.bounds
        let i = clip.contentInsets
        let top = b.minY + i.top + 24
        let bottom = b.maxY - i.bottom - 24
        let dy = at.y < top ? at.y - top : at.y > bottom ? at.y - bottom : 0
        guard dy != 0, at.x >= b.minX, at.x <= b.maxX else { return }
        let y = min(max(b.minY + dy / 4, -i.top), max(doc.frame.height - b.height + i.bottom, -i.top))
        guard y != b.minY else { return }
        clip.scroll(to: NSPoint(x: b.minX, y: y))
        sv.reflectScrolledClipView(clip)
    }
}

extension UTType {
    fileprivate static let conductorAccount = UTType(exportedAs: "org.evgenii.conductor.account")
}

/// A drag changes a whole section. AppKit otherwise draws moving headers over the rows
/// of the other accounts on both lift and drop. Ordinary chevron clicks still animate.
@MainActor private func withoutAccountAnimation(_ change: () -> Void) {
    var transaction = Transaction(animation: nil)
    transaction.disablesAnimations = true
    withTransaction(transaction, change)
}

/// Where the account headers sit in the window, to place a dragged account. In the window: no coordinate space named
/// outside the List reaches its rows, each in a hosting view of its own (CON-509). A plain class: the frames change on
/// every scroll, and the sidebar must not redraw for them.
private final class DropFrames {
    var list = CGRect.zero
    var headers: [UUID: CGRect] = [:]
    var end: CGRect?
    /// From entering the list to the drop: SwiftUI sends one more update after the drop, which put the line back.
    var inside = false
}

/// A dragged account lands in the gap between accounts nearest the pointer, in view: above a header or after the last
/// account, so never inside another account, above All Accounts or below the unreachable ones.
private struct AccountDrop: DropDelegate {
    struct Target: Equatable {
        /// Before `session.states[slot]`, or last at `states.count`.
        var slot: Int
        /// The line's height in the list: in the gap above the header.
        var y: CGFloat
    }

    let session: Session
    let frames: DropFrames
    /// The window's points to one of the zoomed list's, which the pointer and the line are in.
    let scale: CGFloat
    @Binding var target: Target?

    func dropEntered(info: DropInfo) { frames.inside = true }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        guard frames.inside else { return nil }
        let y = info.location.y
        let gaps = (session.states.map { frames.headers[$0.id] } + [frames.end]).enumerated().compactMap { i, f in
            f.map { (slot: i, y: ($0.minY - frames.list.minY) / scale - 6) }
        }
        // A row out of view keeps the frame it had as it went, which lies outside the list: only those in it count.
        let next = gaps.filter { $0.y >= 0 && $0.y <= frames.list.height }
            .min { abs($0.y - y) < abs($1.y - y) }
            .map { Target(slot: $0.slot, y: $0.y) }
        if next != target { target = next }
        return DropProposal(operation: next == nil ? .forbidden : .move)
    }

    func dropExited(info: DropInfo) {
        frames.inside = false
        target = nil
    }

    func performDrop(info: DropInfo) -> Bool {
        defer { (frames.inside, target) = (false, nil) }
        guard let to = target?.slot, let item = info.itemProviders(for: [.conductorAccount]).first else { return false }
        _ = item.loadDataRepresentation(for: .conductorAccount) { data, _ in
            let id = data.flatMap { UUID(uuidString: String(decoding: $0, as: UTF8.self)) }
            Task { @MainActor in
                guard let from = session.states.firstIndex(where: { $0.id == id }) else { return }
                withoutAccountAnimation { session.moveAccounts(fromOffsets: [from], toOffset: to) }
            }
        }
        return true
    }
}

/// The line a sidebar draws where a dragged row will land.
private struct InsertionLine: View {
    var body: some View {
        HStack(spacing: 0) {
            Circle().strokeBorder(lineWidth: 2).frame(width: 7, height: 7)
            Rectangle().frame(height: 2)
        }
        .foregroundStyle(.tint)
        .allowsHitTesting(false)
    }
}
