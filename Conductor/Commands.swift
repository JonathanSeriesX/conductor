import SwiftUI

/// What the issue page in the key window can do. The Issue menu reads it, so every action and its
/// shortcut is discoverable in the menu bar and works from any issue window.
struct IssueActions {
    enum Action: Hashable {
        case openInBrowser, openInWindow, copyLink
        case assign, assignToMe, watch, remind
        case transition(String)
        case editSummary, editDescription, comment, attach, link, logWork, subtask, clone, refresh, history
        case changeStatus, changePriority, editLabels
    }
    let target: IssueTarget
    let watching: Bool
    /// I unassigns the issue then, rather than assigning me.
    let assignedToMe: Bool
    let transitions: [Transition]
    let canEditSummary: Bool
    let canEditDescription: Bool
    /// ⇧⌘N then creates a child issue rather than a subtask.
    let isEpic: Bool
    /// Jira has no level under a subtask, so ⇧⌘N is off.
    let isSubtask: Bool
    /// A summary, description or comment editor is open.
    let isEditing: Bool
    /// Set while the page can go back to the issue it came from.
    let back: (() -> Void)?
    /// In the main window's preview column; a window of its own already is the issue's window.
    let embedded: Bool
    let perform: (Action) -> Void
}

extension IssueActions {
    /// Never true while me is unknown: an unassigned issue is nobody's.
    static func isMine(assignee: String?, me: String?) -> Bool { assignee != nil && assignee == me }
}

extension IssueActions: Equatable {
    /// Compared by what the menus show. Without this, every evaluation of the page published a "new" value (the
    /// closures), its window re-rendered on the focused value, which re-evaluated the page: 16 passes per load.
    static func == (a: Self, b: Self) -> Bool {
        a.target == b.target && a.watching == b.watching && a.assignedToMe == b.assignedToMe
            && a.transitions == b.transitions && a.canEditSummary == b.canEditSummary
            && a.canEditDescription == b.canEditDescription && a.isEpic == b.isEpic
            && a.isSubtask == b.isSubtask && a.isEditing == b.isEditing
            && (a.back == nil) == (b.back == nil) && a.embedded == b.embedded
    }
}

/// What the issue list in the key window can do.
struct ListActions {
    let saveFilter: (() -> Void)?
    /// The list's project board, which View › Open Board opens. A value, not a closure: compared by nil-ness, the
    /// first list's closure stayed in the menu and opened its board from every project (CON-294).
    let board: BoardTarget?
    let sort: Binding<ListFilters.Sort>?
}

extension ListActions: Equatable {
    /// By what the menus show; the closures are new on every list pass, and publishing them each time made
    /// SwiftUI warn that the focused value changed several times per frame. Save Filter's only raises the list's
    /// own alert, so an older one does the same.
    static func == (a: Self, b: Self) -> Bool {
        (a.saveFilter == nil) == (b.saveFilter == nil) && a.board == b.board
            && a.sort?.wrappedValue == b.sort?.wrappedValue
    }
}

extension FocusedValues {
    @Entry var refreshCommand: RefreshCommand?
    @Entry var issueActions: IssueActions?
    @Entry var listActions: ListActions?
    /// The links of the issues picked in the key window's list or board, for ⇧⌘C; nil when the issue page's own
    /// key is the one to copy (a single row, whose page the preview shows).
    @Entry var selectedLinks: [URL]?
}

/// One shortcut for the front window. The list store belongs to that window, even when two lists are identical.
enum RefreshCommand: Equatable {
    case list(IssueListStore, preview: Bool)
    case board(BoardStore)
    case issue(IssueDetailStore, IssueTarget)

    static func == (lhs: Self, rhs: Self) -> Bool {
        switch (lhs, rhs) {
        case (.list(let a, let p), .list(let b, let q)): a === b && p == q
        case (.board(let a), .board(let b)): a === b
        case (.issue(let a, let t), .issue(let b, let u)): a === b && t == u
        default: false
        }
    }

    var title: LocalizedStringKey {
        switch self {
        case .list(_, true): "Refresh List and Issue"
        case .list(_, false): "Refresh List"
        case .board: "Refresh Board"
        case .issue: "Refresh Issue"
        }
    }

    @MainActor func run(in session: Session) {
        switch self {
        case .list(let store, _): store.requestRefresh()
        case .board(let store): Task { await store.refreshBoard() }
        case .issue(let store, let target):
            if let state = session.state(target.accountID) {
                Task { await store.refreshIssue(state, key: target.key) }
            }
        }
    }
}

/// Jira's single keys on top of the ⌘ ones in the menus. They act while no text field has the focus, so typing
/// is never hijacked; that is why they are not menu key equivalents.
enum Shortcuts {
    enum Key: Equatable { case newIssue, search, issue(IssueActions.Action) }

    /// ponytail: the keys Jira documents that map onto an action this app has; extend as needed.
    static let keys: [(Character, Key)] = [
        ("c", .newIssue), ("/", .search), ("e", .issue(.editSummary)), ("a", .issue(.assign)),
        ("i", .issue(.assignToMe)), ("m", .issue(.comment)), ("w", .issue(.watch)), ("l", .issue(.editLabels)),
    ]

    /// The Issue menu's ⌘ shortcuts (mirrors AppCommands) for the actions Jira gives no single key.
    private static let menuKeys: [IssueActions.Action: String] = [
        .editDescription: "⌥⌘E", .attach: "⌥⌘A", .link: "⇧⌘L", .logWork: "⌥⌘L", .subtask: "⇧⌘N", .remind: "⌥⌘R",
    ]

    /// "M", "W", "⌥⌘E": what a caption tells the user to press for `action`; nil when nothing is bound.
    static func hint(for action: IssueActions.Action) -> String? {
        keys.first { $0.1 == .issue(action) }.map { String($0.0).uppercased() } ?? menuKeys[action]
    }

    /// The Issue menu lists the single keys as key equivalents, and a bare key equivalent would beat the text
    /// view being typed into (in any window: a picker popover's search field too). Typed into a text view, the
    /// key goes straight to it, past the menu.
    @MainActor static func guardTyping() {
        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { e in
            guard e.modifierFlags.intersection(.deviceIndependentFlagsMask).isEmpty,
                let tv = e.window?.firstResponder as? NSTextView, isTyping(in: tv),
                let ch = e.charactersIgnoringModifiers?.first, keys.contains(where: { $0.0 == ch })
            else { return e }
            tv.keyDown(with: e)
            return nil
        }
    }

    /// Text is being written in `responder`: any text view but a description's or a comment's, which is only read
    /// (clicked into, or selected to copy) and leaves the single keys theirs, as a click on a label does (CON-300).
    /// A comment box stays a text view being written while it is greyed out, so its letters never become actions.
    @MainActor static func isTyping(in responder: NSResponder?) -> Bool {
        responder is NSTextView && !(responder is CommentTextView)
    }

    /// `e` is a single key for the selected issue, and the page has another's actions still, or none yet (`shown`).
    @MainActor static func waits(_ e: NSEvent, shown: IssueTarget?, selected: IssueTarget?) -> Bool {
        guard selected != nil, shown != selected, e.modifierFlags.intersection(.deviceIndependentFlagsMask).isEmpty,
            !isTyping(in: e.window?.firstResponder), let ch = e.charactersIgnoringModifiers?.first,
            case .issue? = keys.first(where: { $0.0 == ch })?.1
        else { return false }
        return true
    }

    /// Runs the key's action and swallows the event; hands back anything else, and everything while text is edited.
    @MainActor static func handle(
        _ e: NSEvent, issue: IssueActions?, session: Session, openWindow: OpenWindowAction
    ) -> NSEvent? {
        guard e.modifierFlags.intersection(.deviceIndependentFlagsMask).isEmpty,
            !isTyping(in: e.window?.firstResponder), let ch = e.charactersIgnoringModifiers?.first,
            let key = keys.first(where: { $0.0 == ch })?.1
        else { return e }
        switch key {
        case .newIssue: session.createIssueRequested = true
        case .search: findIssues(session, openWindow: openWindow)
        case .issue(let action):
            guard let issue else { return e }
            issue.perform(action)
        }
        return nil
    }
}

@MainActor private func findIssues(_ session: Session, openWindow: OpenWindowAction) {
    showMain(openWindow)
    session.focusSearchRequested = true
}

/// Brings the list window used last to the front, making one when all were closed.
@MainActor func showMain(_ openWindow: OpenWindowAction) {
    if let w = MainWindow.front {
        if w.isMiniaturized { w.deminiaturize(nil) }
        w.makeKeyAndOrderFront(nil)
    } else {
        openWindow(id: "main")
    }
}

/// Menu bar commands that act on whatever the key window shows.
struct AppCommands: Commands {
    let session: Session
    @AppStorage(AppZoom.key, store: .conductor) private var zoomPreference = 100
    private var zoom: Int { AppZoom.percent(zoomPreference) }
    @FocusedValue(\.refreshCommand) private var focusedRefresh
    private var refresh: RefreshCommand? {
        if let page = session.keyIssue { return .issue(page.store, page.target) }
        return focusedRefresh
    }
    @FocusedValue(\.issueActions) private var focused
    private var issue: IssueActions? { if let page = session.keyIssue { page.actions } else { focused } }
    @FocusedValue(\.listActions) private var list
    @FocusedValue(\.selectedLinks) private var links
    @Environment(\.openWindow) private var openWindow

    private func setZoom(_ value: Int) {
        zoomPreference = AppZoom.percent(value)
        // Reflow can move the active draft below the window even though it kept focus.
        guard let editor = NSApp.keyWindow?.firstResponder as? NSTextView, editor.isEditable else { return }
        DispatchQueue.main.async { [weak editor] in
            guard let editor, let window = editor.window, window.firstResponder === editor else { return }
            window.layoutIfNeeded()
            editor.scrollRangeToVisible(editor.selectedRange())
            if let box = editor.enclosingScrollView, box.documentView === editor {
                box.scrollToVisible(box.bounds.insetBy(dx: 0, dy: -12))
            }
        }
    }

    var body: some Commands {
        // Takes ⌘F away from the text-editing Find panel: in this app, Find means the issue search.
        CommandGroup(replacing: .textEditing) {
            Button("Find Issues") { findIssues(session, openWindow: openWindow) }
                .keyboardShortcut("f")
                .disabled(!session.isSignedIn)
        }
        // The File menu's first section, in here for the focused issue Clone Issue… acts on.
        CommandGroup(replacing: .newItem) {
            Button("New Issue…") {
                // The list window knows which project it shows and fills it in; without one, a plain window.
                if MainWindow.front?.isVisible == true {
                    session.createIssueRequested = true
                } else {
                    openWindow(id: "create", value: CreateRequest())
                }
            }
            .keyboardShortcut("n")
            .disabled(!session.isSignedIn)
            Button("New Window") { openWindow(id: "main") }
                .keyboardShortcut("n", modifiers: [.command, .option])
                .disabled(!session.isSignedIn)
            Button("New Tab") { MainWindow.newTab(openWindow) }
                .keyboardShortcut("t")
                .disabled(!session.isSignedIn)
            item("Clone Issue…", .clone, "d")
            Button("Save Filter…") { list?.saveFilter?() }
                .keyboardShortcut("s")
                .disabled(list?.saveFilter == nil)
        }
        CommandMenu("Go") {
            Button("Assigned to Me") { go(.assigned) }.keyboardShortcut("1")
            Button("Reported by Me") { go(.reported) }.keyboardShortcut("2")
            // No Recently Viewed: issueHistory() is one account's, so All Accounts has no such list.
            Button("Watching") { go(.watching) }.keyboardShortcut("3")
            Button("Drafts") {
                session.draftsRequested = true
                showMain(openWindow)
            }.disabled(Drafts.shared.count == 0)
            if let first = Outbox.shared.items.first {
                Button("Outbox") {
                    session.outboxRequested = first.id
                    showMain(openWindow)
                }
            }
            Divider()
            Button(refresh?.title ?? "Refresh") { refresh?.run(in: session) }
                .keyboardShortcut("r")
                .disabled(refresh == nil)
        }
        CommandGroup(before: .windowList) {
            // Reopen the list window after it was closed behind an issue window.
            Button("Issues") { showMain(openWindow) }.keyboardShortcut("0", modifiers: [.command, .shift])
            // No Divider after it: a group placed before another shares one line with it.
            Button("Bin") { openWindow(id: "bin") }
            Divider()
        }
        // The toolbar items are here rather than ToolbarCommands': that group sat between the window-tab items and
        // this one, two lines on each side. First in the View menu now, this group's leading separator is the
        // menu's first item, which AppKit hides, and it shares one line with Show Sidebar below.
        CommandGroup(before: .sidebar) {
            Button("Zoom In") { setZoom(zoom + 10) }
                .keyboardShortcut("+").disabled(zoom >= AppZoom.range.upperBound)
            Button("Zoom Out") { setZoom(zoom - 10) }
                .keyboardShortcut("-").disabled(zoom <= AppZoom.range.lowerBound)
            Button("Actual Size") { setZoom(100) }
                .keyboardShortcut("0").disabled(zoom == 100)
            Divider()
            Button("Open Board") { if let b = list?.board { openWindow(id: "board", value: b) } }
                .keyboardShortcut("b", modifiers: [.command, .shift])
                .disabled(list?.board == nil)
            // Inline, as Mail's Sort By would be without its submenu. The section draws a separator on each side, so
            // a Divider beside it made a second line.
            Section("Sort By") {
                SortMenuItems(sort: list?.sort ?? .constant(ListFilters.Sort())).disabled(list?.sort == nil)
            }
        }
        CommandMenu("Issue") {
            item("Open in Browser", .openInBrowser, "o", [.command, .shift])
            // A window group keeps one window per issue, so from an issue's own window there is nothing to open.
            item("Open in New Window", .openInWindow, "o").disabled(issue?.embedded != true)
            Divider()
            // ⌘C with no text selected copies the key: see `keyItems`.
            Button((links?.count ?? 0) > 1 ? "Copy Links" : "Copy Link") {
                if let links {
                    copyToPasteboard(links.map(\.absoluteString).joined(separator: " "))
                } else {
                    issue?.perform(.copyLink)
                }
            }
            .keyboardShortcut("c", modifiers: [.command, .shift])
            .disabled(links == nil && issue == nil)
            Divider()
            // AppKit keeps a submenu item enabled whatever .disabled says; with nothing to offer it is a plain item.
            if let transitions = issue?.transitions, !transitions.isEmpty {
                Menu("Change Status") {
                    ForEach(transitions) { t in Button(t.name) { issue?.perform(.transition(t.id)) } }
                }
            } else {
                Button("Change Status") {}.disabled(true)
            }
            item("Assign…", .assign, "a", [])
            item(issue?.assignedToMe == true ? "Unassign" : "Assign to Me", .assignToMe, "i", [])
            item(issue?.watching == true ? "Unwatch" : "Watch", .watch, "w", [])
            item("Remind Me…", .remind, "r", [.command, .option])
            Divider()
            item("Edit Summary", .editSummary, "e", []).disabled(issue?.canEditSummary != true)
            item("Edit Description", .editDescription, "e", [.command, .option]).disabled(
                issue?.canEditDescription != true)
            item("Add Comment", .comment, "m", [])
            item("Edit Labels…", .editLabels, "l", [])
            item("Attach Files…", .attach, "a", [.command, .option])
            item("Link Issue…", .link, "l", [.command, .shift])
            item("Log Work…", .logWork, "l", [.command, .option])
            item(issue?.isEpic == true ? "Create Child Issue…" : "Create Subtask…", .subtask, "n", [.command, .shift])
                .disabled(issue?.isSubtask == true)
            Divider()
            item("Activity History", .history, "y", [.command, .option])
        }
    }

    private func go(_ smart: Smart) {
        session.navigationRequest = session.filters(for: smart)
        showMain(openWindow)
    }

    private func item(
        _ title: LocalizedStringKey, _ action: IssueActions.Action, _ key: KeyEquivalent? = nil,
        _ modifiers: EventModifiers = .command
    ) -> some View {
        Button(title) { issue?.perform(action) }
            .keyboardShortcut(key.map { KeyboardShortcut($0, modifiers: modifiers) })
            .disabled(issue == nil)
    }
}

/// An issue with its own back trail: the content of an issue window and of the main window's preview column.
struct IssueWindow: View {
    /// The window's value, or the main window's selection: a change from outside starts a fresh trail.
    @Binding var target: IssueTarget
    var embedded = false
    /// The page's store, a new one for every issue its window opens on; nil in the preview, whose page keeps its own.
    var store: IssueDetailStore? = nil
    /// The page builds Back on its first pass, before onChange can clear an old trail.
    /// A link carries the trail to its destination. Picking a row starts fresh.
    struct Trail {
        var opening: ObjectIdentifier?
        var destination: IssueTarget?
        var issues: [IssueTarget] = []
        var forward = true

        func at(_ target: IssueTarget, opening: ObjectIdentifier?) -> Trail {
            self.opening == opening && destination == target ? self : Trail()
        }

        // A second ⌘[ can run before the view re-renders with back = nil.
        mutating func back(from target: IssueTarget, opening: ObjectIdentifier?) -> IssueTarget? {
            guard self.opening == opening, destination == target, let last = issues.popLast() else { return nil }
            destination = last
            forward = false
            return last
        }
    }

    @State private var trail = Trail()
    private var opening: ObjectIdentifier? { store.map(ObjectIdentifier.init) }
    private var current: Trail { trail.at(target, opening: opening) }
    @Environment(Session.self) private var session
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Group {
            if let st = session.state(target.accountID) {
                IssueDetailView(
                    target: target, writes: st.writes,
                    open: {
                        trail = Trail(opening: opening, destination: $0, issues: current.issues + [target])
                        target = $0
                    },
                    back: current.issues.isEmpty
                        ? nil
                        : {
                            if let last = trail.back(from: target, opening: opening) { target = last }
                        }, embedded: embedded, forward: current.forward, store: store
                )
                .equatable()
                .environment(\.jira, st)
            } else if let account = session.accounts.first(where: { $0.id == target.accountID }) {
                AccountConnection(account: account)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Backdrop())
            } else if session.isSigningIn(target.accountID) {
                ZStack {
                    Backdrop()
                    ProgressView()
                }
            } else {
                // A restored window whose account signed out, or one from a dev launch with a fresh account id.
                ContentUnavailableView {
                    Label("\(target.key) isn't available", systemImage: "person.crop.circle.badge.xmark")
                } description: {
                    Text("The account this issue belongs to is no longer signed in.")
                } actions: {
                    Button("Close", action: close)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Backdrop())
                // Signed out of every account: the window has nothing left to show. With other accounts still in,
                // it stays, so a restored window is not lost behind a sign-out of one account.
                .task { if !session.isSignedIn { close() } }
            }
        }
        .writingToolsBehavior(.disabled)
        .onChange(of: target) {
            if trail.destination != nil && trail.destination != target { trail = Trail() }
        }
        .onChange(of: opening) { trail = Trail() }
        // The main window's monitor covers the preview column; a window of its own needs one.
        .background(
            embedded
                ? nil
                : IssueKeyMonitor { e, issueActions in
                    if e.keyCode == 53, e.modifierFlags.intersection(.deviceIndependentFlagsMask).isEmpty,
                        issueActions?.isEditing != true, NSApp.keyWindow === e.window, e.window?.showsPopover != true
                    {
                        // Escape in the comment box gives the keyboard up; editors with a Cancel keep theirs.
                        if let tv = e.window?.firstResponder as? NSTextView {
                            guard !tv.isFieldEditor else { return e }
                            e.window?.focusList()
                            return nil
                        }
                        // Otherwise it steps back along the trail, as in the preview. At its start it does nothing:
                        // a window is closed with ⌘W.
                        if let back = issueActions?.back {
                            back()
                            return nil
                        }
                    }
                    return Shortcuts.handle(e, issue: issueActions, session: session, openWindow: openWindow)
                }
        )
    }

    private func close() { if embedded { dismiss() } else { IssueWindows.window(for: target)?.close() } }
}

/// A window's key monitor that reads the key window's issue actions itself. Held by the window, the focused value
/// re-rendered all of it (the main window: sidebar and list too) whenever the page it comes from changed.
struct IssueKeyMonitor: View {
    let handler: (NSEvent, IssueActions?) -> NSEvent?
    @FocusedValue(\.issueActions) private var issue

    var body: some View { WindowEventMonitor(mask: .keyDown) { handler($0, issue) } }
}

func copyToPasteboard(_ string: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(string, forType: .string)
}

/// What ⌘C copies from issues with no text selected (`onCopyCommand`): their keys, space-separated.
func keyItems(_ keys: [String]) -> [NSItemProvider] {
    keys.isEmpty ? [] : [NSItemProvider(object: keys.joined(separator: " ") as NSString)]
}
