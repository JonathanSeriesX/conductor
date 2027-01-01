import Combine
import SwiftUI

/// The folder reads local data only. Loading a task (and checking access to it) waits for a selection.
struct DraftEntry: Identifiable {
    let id: DraftID
    let title: String
    let text: String
    let context: String
    let symbol: String
    let date: Date?

    func matches(_ query: String) -> Bool {
        query.isEmpty || [title, text, context, id.target?.key ?? ""].contains { $0.localizedStandardContains(query) }
    }
}

extension CreateDraft {
    var displayTitle: String {
        hasText(summary) ? summary.trimmingCharacters(in: .whitespacesAndNewlines) : String(localized: "Untitled")
    }

    @MainActor func account(in session: Session) -> AccountState? {
        (accountID ?? request.accountID).flatMap(session.state)
    }

    @MainActor func project(in session: Session) -> String? {
        guard let key = projectKey ?? request.projectKey else { return nil }
        return account(in: session)?.projects.first { $0.key == key }?.name ?? key
    }
}

extension Drafts {
    func entries(in session: Session) -> [DraftEntry] {
        func context(_ kind: String, _ project: String?, _ account: String?) -> String {
            [kind, project, account].compactMap { $0 }.joined(separator: "  ·  ")
        }
        var rows = creates.filter { createIDs.contains($0.id) }.map { draft in
            DraftEntry(
                id: .create(draft.id), title: draft.displayTitle, text: draft.text,
                context: context(
                    draft.type?.name ?? String(localized: "New Issue"), draft.project(in: session),
                    draft.account(in: session)?.title), symbol: "square.and.pencil", date: draft.updated)
        }
        for (target, mark) in marks {
            guard let draft = issues[target] else { continue }
            let state = session.state(target.accountID)
            let project = state?.projects.first { target.key.hasPrefix($0.key + "-") }?.name
            let roots: [String?] = (mark.comment ? [nil] : []) + mark.replies.sorted().map(Optional.some)
            for root in roots {
                let kind = root == nil ? String(localized: "Draft comment") : String(localized: "Draft reply")
                rows.append(
                    DraftEntry(
                        id: .message(target, root: root), title: target.key,
                        text: root.flatMap { draft.replies?[$0]?.text } ?? draft.comment,
                        context: context(kind, project, state?.title),
                        symbol: root == nil ? "bubble.left" : "arrowshape.turn.up.left",
                        date: root == nil ? draft.commentDate : root.flatMap { draft.replyDates?[$0] }))
            }
        }
        return rows.sorted { a, b in
            if a.date != b.date { return (a.date ?? .distantPast) > (b.date ?? .distantPast) }
            // Old task drafts have no timestamp. Preserve their existing order.
            return (a.id.target?.key ?? "") < (b.id.target?.key ?? "")
        }
    }
}

struct DraftList: View {
    @Binding var selection: DraftID?
    @Binding var search: String
    @Binding var showing: Bool
    @Environment(Session.self) private var session
    @Environment(\.openWindow) private var openWindow
    @State private var entries: [DraftEntry] = []

    private func select(_ id: DraftID) {
        Composer.handOverTyping()
        guard Drafts.shared.contains(id) else { return }
        selection = IssueWindows.resumeIfOpen(id) ? nil : id
    }

    var body: some View {
        let drafts = Drafts.shared
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let visible = query.isEmpty ? entries : entries.filter { $0.matches(query) }
        // AppKit clears its selection when a row disappears. Keep the editor alive while replacing the text.
        let selected = Binding<DraftID?>(get: { selection }, set: { if let id = $0 { select(id) } })
        List(visible, selection: selected) { entry in
            DraftRow(entry: entry, selected: selection == entry.id).tag(entry.id)
        }
        .listStyle(.inset)
        .focusedSceneValue(\.listActions, nil)
        .focusedSceneValue(\.selectedLinks, nil)
        .contextMenu(forSelectionType: DraftID.self) { ids in
            if let id = ids.first, let item = entries.first(where: { $0.id == id }) {
                if case .create = id {
                    Button("Open Draft", systemImage: "square.and.pencil") { open(id) }
                }
                Button("Copy", systemImage: "doc.on.doc") {
                    copyToPasteboard(id.target == nil ? Drafts.joined(item.title, item.text) : item.text)
                }
            }
        } primaryAction: { ids in
            if let id = ids.first { open(id) }
        }
        .overlay {
            if visible.isEmpty {
                if query.isEmpty {
                    ContentUnavailableView("No Drafts", systemImage: "doc.text")
                } else {
                    ContentUnavailableView.search(text: query)
                }
            }
        }
        .onChange(of: session.states.map(\.title), initial: true) { entries = drafts.entries(in: session) }
        // Save every keystroke. Refresh the list's snippets at most four times a second.
        .onReceive(drafts.changes.throttle(for: .milliseconds(250), scheduler: RunLoop.main, latest: true)) {
            entries = drafts.entries(in: session)
        }
        .onChange(of: session.windowOpened?.count) {
            if let target = session.windowOpened?.target, selection?.target == target { selection = nil }
        }
        .onChange(of: search) {
            if let selection, !visible.contains(where: { $0.id == selection }) { self.selection = nil }
        }
        .onChange(of: drafts.count) {
            if drafts.count == 0, selection == nil { showing = false }
        }
        .onChange(of: drafts.createIDs) {
            if let selection, selection.target == nil, !drafts.contains(selection) { self.selection = nil }
            if drafts.count == 0, selection == nil { showing = false }
        }
        .onChange(of: session.accounts.map(\.id)) { old, now in
            if let account = selection?.target?.accountID, old.contains(account), !now.contains(account) {
                selection = nil
            }
            if drafts.count == 0 { showing = false }
        }
        .onReceive(drafts.movedToOutbox) { item in
            // Follow only the submitted draft. Never interrupt a new message or another selection.
            if selection == item.draftID && !drafts.contains(item.draftID) { session.outboxRequested = item.id }
        }
        .onReceive(drafts.completed) { id in
            if selection == id, !drafts.contains(id) { selection = nil }
            if drafts.count == 0, selection == nil { showing = false }
        }
    }

    private func open(_ id: DraftID) {
        if case .create(let uuid) = id, let draft = Drafts.shared.creates.first(where: { $0.id == uuid }) {
            openWindow(id: "create", value: draft.request)
        } else {
            select(id)
        }
    }
}

struct DraftRow: View {
    let entry: DraftEntry
    let selected: Bool
    var delivery: OutboxItem.Delivery?
    private var posted: Bool { delivery?.posted == true }
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: entry.symbol)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(selected ? .primary : Color.draftInk(scheme))
                .frame(width: 19, height: 17).opacity(posted ? 0.55 : 1)
                .accessibilityHidden(true)  // the line under the title says what the draft is
            VStack(alignment: .leading, spacing: 5) {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Text(verbatim: entry.title).fontWeight(.semibold).lineLimit(2)
                        .strikethrough(posted && entry.id.target == nil).opacity(posted ? 0.65 : 1)
                    if let delivery {
                        Spacer(minLength: 0)
                        HStack(spacing: 4) {
                            if delivery.busy {
                                ProgressView().controlSize(.mini)
                            } else {
                                Image(systemName: delivery.symbol).accessibilityHidden(true)
                            }
                            Text(verbatim: delivery.title).lineLimit(1)
                        }.font(.subheadline.weight(.medium)).foregroundStyle(
                            selected ? .primary : Color.draftInk(scheme))
                    }
                }
                if hasText(entry.text) {
                    Text(verbatim: entry.text.prefix(300).split(whereSeparator: \.isWhitespace).joined(separator: " "))
                        .font(.callout).lineLimit(2).lineSpacing(2)
                        .strikethrough(posted && entry.id.target != nil).opacity(posted ? 0.65 : 1)
                }
                HStack(spacing: 5) {
                    Text(verbatim: entry.context).lineLimit(1)
                    Spacer()
                    if let date = entry.date { RelativeTime(date: date).fixedSize() }
                }.font(.subheadline).foregroundStyle(.secondary).opacity(posted ? 0.65 : 1)
            }
        }
        .padding(.horizontal, 6).padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(.rect)
    }
}

struct DraftDetail: View {
    @Binding var selection: DraftID?

    var body: some View {
        if case .message(let target, let root) = selection {
            DraftMessage(target: target, root: root, selection: $selection).id(target)
        } else {
            Group {
                if case .create(let id) = selection {
                    DraftTask(id: id).id(id)
                } else {
                    ContentUnavailableView("No Draft Selected", systemImage: "doc.text")
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity).background(Backdrop())
            .focusedSceneValue(\.issueActions, nil)
            .toolbar { ToolbarItem { EmptyView() }.glassTitle() }
        }
    }
}

private struct DraftTask: View {
    let id: UUID
    @Environment(Session.self) private var session
    @Environment(\.openWindow) private var openWindow
    @State private var confirming = false

    var body: some View {
        let _ = Drafts.shared.revision
        if let draft = Drafts.shared.creates.first(where: { $0.id == id }) {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    HStack {
                        Label("Saved on this Mac", systemImage: "checkmark").font(.callout).foregroundStyle(.secondary)
                        Spacer()
                        Button("Delete Draft", systemImage: "trash") { confirming = true }
                            .labelStyle(.iconOnly).glassButton().help("Delete this draft")
                            .confirmationDialog("Delete this draft?", isPresented: $confirming) {
                                Button("Delete Draft", role: .destructive) {
                                    Drafts.shared.removeCreate(id)
                                    Drafts.shared.completed.send(.create(id))
                                }
                            }
                        Button("Open Draft") { openWindow(id: "create", value: draft.request) }
                            .glassButton(prominent: true)
                    }
                    Text(verbatim: draft.displayTitle).font(.system(size: 24, weight: .bold, design: .rounded))
                        .textSelection(.enabled)
                    TaskPreview(draft: draft)
                }.padding(20)
            }.environment(\.jira, draft.account(in: session))
        }
    }

}

struct TaskPreview: View {
    let draft: CreateDraft
    @Environment(Session.self) private var session

    var body: some View {
        let account = draft.account(in: session)
        if hasText(draft.text) {
            GlassCard(title: "Description") {
                Text(verbatim: draft.text).fixedSize(horizontal: false, vertical: true).textSelection(
                    .enabled)
            }
        }
        GlassCard {
            Grid(alignment: .leading, horizontalSpacing: 20, verticalSpacing: 12) {
                if let account {
                    GridRow {
                        Text("Account").foregroundStyle(.secondary)
                        Label(account.title, systemImage: "person.crop.circle").foregroundStyle(
                            account.color)
                    }
                }
                field("Project", draft.project(in: session))
                field("Type", draft.type?.name)
                field("Parent", draft.parentKey)
                if let person = draft.assignee {
                    GridRow {
                        Text("Assignee").foregroundStyle(.secondary)
                        HStack(spacing: 6) {
                            Avatar(user: person, size: 18)
                            Text(verbatim: person.displayName)
                        }
                    }
                }
                if let priority = draft.priority {
                    GridRow {
                        Text("Priority").foregroundStyle(.secondary)
                        HStack(spacing: 6) {
                            PriorityIcon(priority: priority)
                            Text(verbatim: priority.name)
                        }
                    }
                }
                field("Labels", draft.labels.formatted(.list(type: .and)))
            }.frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder private func field(_ label: LocalizedStringKey, _ value: String?) -> some View {
        if let value, !value.isEmpty {
            GridRow(alignment: .firstTextBaseline) {
                Text(label).foregroundStyle(.secondary)
                Text(verbatim: value).textSelection(.enabled)
            }
        }
    }
}

private struct DraftMessage: View {
    let target: IssueTarget
    let root: String?
    @Binding var selection: DraftID?
    @State private var store = IssueDetailStore(fromDrafts: true)
    @Environment(Session.self) private var session

    var body: some View {
        let state = session.state(target.accountID)
        let id = DraftID.message(target, root: root)
        if state == nil, session.isSigningIn(target.accountID) {
            ZStack {
                Backdrop()
                ProgressView()
            }
            .focusedSceneValue(\.issueActions, nil)
            .toolbar { ToolbarItem { EmptyView() }.glassTitle() }
        } else if let problem = DraftProblem.check(store, root: root, signedIn: state != nil) {
            DraftRecovery(
                target: target, root: root, problem: problem,
                move: {
                    guard state?.account.cacheAccess.isRemoved == false, let root else { return }
                    Drafts.shared.moveToComment(target, root: root)
                    selection = .message(target, root: nil)
                },
                retry: {
                    if state != nil {
                        store = IssueDetailStore(fromDrafts: true)
                    } else if let account = session.accounts.first(where: { $0.id == target.accountID }) {
                        Task { await session.retry(account) }
                    }
                }
            ).id(id)
        } else {
            IssueWindow(target: Binding(get: { target }, set: { IssueWindows.open($0) }), embedded: true, store: store)
                .focusedSceneValue(\.refreshCommand, .issue(store, target))
                .onChange(of: id, initial: true) { store.draftJump = id }
        }
    }
}

enum DraftProblem: Equatable {
    case unavailable, archived, missingParent

    @MainActor static func check(_ store: IssueDetailStore, root: String?, signedIn: Bool) -> Self? {
        if !signedIn || store.gone || store.draftUnavailable { return .unavailable }
        // Never diagnose a missing parent from a cached page or an incomplete thread.
        guard store.shown > 0, let issue = store.issue else { return nil }
        if issue.fields.softArchived?.isArchived == true { return .archived }
        if let root, issue.thread?.contains(where: { $0.id == root }) != true {
            return issue.hasAllComments ? .missingParent : .unavailable
        }
        return nil
    }
}

private struct DraftRecovery: View {
    let target: IssueTarget
    let root: String?
    let problem: DraftProblem
    let move: () -> Void
    let retry: () -> Void
    @Environment(Session.self) private var session
    @State private var confirming = false

    var body: some View {
        let _ = Drafts.shared.revision
        let draft = Drafts.shared.issues[target]
        let text = (root == nil ? draft?.comment : root.flatMap { draft?.replies?[$0]?.text }) ?? ""
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack {
                    Text(verbatim: target.key).font(.headline)
                    if let account = session.state(target.accountID) {
                        Text(verbatim: account.title).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Retry", systemImage: "arrow.clockwise", action: retry).glassButton()
                }
                switch problem {
                case .unavailable:
                    Label("Issue unavailable", systemImage: "exclamationmark.circle").font(.title2.bold())
                case .archived:
                    Label("Issue archived", systemImage: "archivebox").font(.title2.bold())
                case .missingParent:
                    Label("Original comment unavailable", systemImage: "bubble.left").font(.title2.bold())
                }
                GlassCard(title: root == nil ? "Draft comment" : "Draft reply") {
                    Text(verbatim: text).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                    Label("Saved on this Mac", systemImage: "checkmark").font(.callout).foregroundStyle(.secondary)
                }
                HStack {
                    Button("Delete Draft", systemImage: "trash") { confirming = true }
                        .labelStyle(.iconOnly).help("Delete this draft").glassButton()
                        .confirmationDialog("Delete this draft?", isPresented: $confirming) {
                            Button("Delete Draft", role: .destructive) {
                                Drafts.shared.discardMessage(target, root: root)
                            }
                        }
                    Spacer()
                    Button("Copy", systemImage: "doc.on.doc") { copyToPasteboard(text) }.glassButton()
                    if problem == .missingParent {
                        Button("Move to Comment", action: move).glassButton(prominent: true)
                    }
                }
            }.padding(20)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity).background(Backdrop())
        .focusedSceneValue(\.issueActions, nil)
        .toolbar { ToolbarItem { EmptyView() }.glassTitle() }
    }
}
