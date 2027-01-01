import SwiftUI

enum LocalFolder: Hashable { case drafts, outbox }

struct FolderList: View {
    let kind: LocalFolder
    @Binding var folder: LocalFolder?
    @Binding var draft: DraftID?
    @Binding var search: String
    let outbox: OutboxSelection

    var title: String { kind == .drafts ? String(localized: "Drafts") : String(localized: "Outbox") }
    var prompt: Text { kind == .drafts ? Text("Search Drafts") : Text("Search Outbox") }

    var body: some View {
        switch kind {
        case .drafts:
            DraftList(
                selection: $draft, search: $search,
                showing: Binding(
                    get: { folder == .drafts }, set: { if !$0 && folder == .drafts { folder = nil } }))
        case .outbox:
            OutboxList(selection: outbox, search: search, folder: $folder)
        }
    }
}

/// A receipt belongs to the window looking at it. It never counts, goes to disk or reappears.
@MainActor @Observable
final class OutboxSelection {
    var id: UUID? { didSet { if receipt?.id != id { receipt = nil } } }
    private(set) var receipt: OutboxItem?
    func keep(_ item: OutboxItem) {
        if id == item.id { receipt = item }
    }
    var selected: OutboxItem? { receipt ?? Outbox.shared.items.first { $0.id == id } }
    var rows: [OutboxItem] {
        var items = Outbox.shared.items
        if let receipt {
            items.removeAll { $0.id == receipt.id }
            let index = items.firstIndex { $0.date < receipt.date } ?? items.endIndex
            items.insert(receipt, at: index)
        }
        return items
    }
}

extension OutboxItem.Delivery {
    var title: String {
        switch self {
        case .notSent: String(localized: "Not sent")
        case .rejected: String(localized: "Needs correction")
        case .checking: String(localized: "Checking with Jira…")
        case .waiting: String(localized: "Waiting to reconnect")
        case .unconfirmed, .checkFailed: String(localized: "Still no confirmation")
        case .sending: String(localized: "Sending…")
        case .posted(_, _, let existing):
            existing ? String(localized: "Already posted") : String(localized: "Posted to Jira")
        }
    }

    /// Why a resend posted nothing.
    static var alreadyPosted: String {
        String(localized: "Jira already received this, so we didn’t send it again.")
    }

    var explanation: String? {
        switch self {
        case .notSent(let reason), .rejected(let reason), .checkFailed(let reason): reason
        case .checking:
            String(
                localized: "We sent this to Jira but didn’t get confirmation. We’re checking whether it went through.")
        case .waiting:
            String(
                localized:
                    "We sent this to Jira but didn’t get confirmation. We’ll check again when you’re back online.")
        case .unconfirmed:
            String(localized: "Jira didn’t confirm the request. We checked for 30 seconds and couldn’t find it.")
        case .posted(_, _, existing: true): Self.alreadyPosted
        case .posted, .sending: nil
        }
    }

    var symbol: String {
        switch self {
        case .notSent, .waiting: "wifi.slash"
        case .checking, .sending: "arrow.triangle.2.circlepath"
        case .posted: "checkmark.circle.fill"
        default: "exclamationmark.circle"
        }
    }

    var busy: Bool { self == .checking || self == .sending }
}

extension OutboxItem {
    @MainActor func entry(in session: Session) -> DraftEntry {
        let state = session.state(accountID)
        let title: String
        let text: String
        let kind: String
        let symbol: String
        let project: String?
        switch content {
        case .message(let key, let root, let message):
            title = key
            text = message.text
            kind = root == nil ? String(localized: "Comment") : String(localized: "Reply")
            symbol = root == nil ? "bubble.left" : "arrowshape.turn.up.left"
            project = state?.projects.first { key.hasPrefix($0.key + "-") }?.name
        case .create(let draft, _):
            title = draft.displayTitle
            text = draft.text
            kind = draft.type?.name ?? String(localized: "New Issue")
            project = draft.project(in: session)
            symbol = "square.and.pencil"
        }
        return DraftEntry(
            id: draftID, title: title, text: text,
            context: [kind, project, state?.title].compactMap { $0 }.joined(separator: "  ·  "),
            symbol: symbol, date: date)
    }
}

private struct OutboxList: View {
    @Bindable var selection: OutboxSelection
    let search: String
    @Binding var folder: LocalFolder?
    @Environment(Session.self) private var session

    var body: some View {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let visible = selection.rows.filter {
            $0.entry(in: session).matches(query) || $0.delivery.title.localizedStandardContains(query)
                || $0.summary?.localizedStandardContains(query) == true
        }
        List(visible, selection: $selection.id) { item in
            DraftRow(entry: item.entry(in: session), selected: selection.id == item.id, delivery: item.delivery)
                .tag(item.id)
        }
        .listStyle(.inset)
        .focusedSceneValue(\.listActions, nil)
        .focusedSceneValue(\.selectedLinks, nil)
        .overlay {
            if visible.isEmpty && !query.isEmpty { ContentUnavailableView.search(text: query) }
        }
        .onReceive(Outbox.shared.posted) { selection.keep($0) }
        .onChange(of: selection.rows.map(\.id), initial: true) {
            if selection.selected == nil { selection.id = nil }
            if selection.rows.isEmpty && folder == .outbox { folder = nil }
        }
        .onChange(of: session.accounts.map(\.id)) { _, accounts in
            if let receipt = selection.receipt, !accounts.contains(receipt.accountID) { selection.id = nil }
        }
        .onChange(of: search) {
            if !visible.contains(where: { $0.id == selection.id }) { selection.id = nil }
        }
    }
}

struct OutboxDetail: View {
    let selection: OutboxSelection
    let edit: (OutboxItem) -> Void
    var body: some View {
        Group {
            if let item = selection.selected {
                PostDetail(item: item, edit: { edit(item) }).id(item.id)
            } else {
                ContentUnavailableView("Outbox", systemImage: "tray.and.arrow.up")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity).background(Backdrop())
        .focusedSceneValue(\.issueActions, nil)
        .toolbar { ToolbarItem { EmptyView() }.glassTitle() }
    }
}

private struct PostDetail: View {
    let item: OutboxItem
    let edit: () -> Void
    @Environment(Session.self) private var session
    @Environment(\.colorScheme) private var scheme
    @State private var discard = false
    @State private var warning = false
    private var delivery: OutboxItem.Delivery { item.delivery }
    private var account: AccountState? { session.state(item.accountID) }
    private var sentAt: Date {
        if case .posted(_, let date, _) = delivery { return date }
        return item.date
    }
    private var needsEdit: Bool {
        if case .rejected = delivery { return true }
        return false
    }
    private var failed: Bool {
        if case .notSent = delivery { return true }
        return needsEdit
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if failed {
                    HStack {
                        saved
                        Spacer()
                        actions
                    }
                }
                switch item.content {
                case .message(let key, _, let message):
                    let issue = account?.peek[key]
                    HStack(spacing: 7) {
                        RemoteImage(url: issue?.fields.issuetype.iconUrl, placeholder: "checkmark.square")
                            .frame(width: 16, height: 16)
                        Text(verbatim: key).fontWeight(.semibold)
                        if let issue { StatusPill(status: issue.fields.status) }
                        Spacer()
                        if !failed && !delivery.posted { saved }
                    }
                    if let title = item.summary ?? issue?.fields.summary { heading(title).padding(.top, -8) }
                    if failed { failure }
                    GlassCard {
                        if let original = item.original {
                            post(
                                original.author, name: original.author?.displayName ?? "", date: original.created,
                                text: original.body.plainText)
                        }
                        post(account?.me, name: String(localized: "You"), date: sentAt, text: message.text)
                            .padding(.leading, item.original == nil ? 0 : 36)
                        if !failed {
                            Divider().padding(.vertical, 2)
                            status
                        }
                    }
                case .create(let draft, _):
                    heading(draft.displayTitle)
                    if failed { failure } else { GlassCard { status } }
                    TaskPreview(draft: draft)
                }
            }.padding(20)
        }.environment(\.jira, account)
    }

    private func heading(_ text: String) -> some View {
        Text(verbatim: text).font(.system(size: 24, weight: .bold, design: .rounded)).textSelection(.enabled)
    }

    private var saved: some View {
        Label("Saved on this Mac", systemImage: "checkmark").font(.callout).foregroundStyle(.secondary)
    }

    private func post(_ user: JiraUser?, name: String, date: Date, text: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Avatar(user: user, size: 26)
            VStack(alignment: .leading, spacing: 7) {
                HStack(spacing: 7) {
                    Text(verbatim: name).font(.callout.weight(.semibold))
                    RelativeTime(date: date).font(.subheadline).foregroundStyle(.secondary)
                }
                Text(verbatim: text).fixedSize(horizontal: false, vertical: true).lineSpacing(2).textSelection(.enabled)
            }
        }
    }

    private var failure: some View {
        status.padding(14).frame(maxWidth: .infinity, alignment: .leading)
            .background(.orange.opacity(0.085), in: .rect(cornerRadius: 13))
    }

    @ViewBuilder private var status: some View {
        HStack(alignment: delivery.posted ? .center : .top, spacing: 10) {
            Group {
                if delivery.busy {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: delivery.symbol).font(.system(size: 16, weight: .medium))
                        .foregroundStyle(delivery.posted ? .green : Color.draftInk(scheme))
                        .accessibilityHidden(true)  // the title beside it says the same
                }
            }.frame(width: 26, height: 17)
            VStack(alignment: .leading, spacing: 5) {
                Text(verbatim: delivery.title).font(.headline)
                if let reason = delivery.explanation {
                    Text(verbatim: reason).font(.callout).lineSpacing(2)
                        .foregroundStyle(.primary.opacity(0.79)).fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
            }
            if case .posted(let key, _, _) = delivery {
                Spacer()
                Button("View in Issue") { session.open(IssueTarget(accountID: item.accountID, key: key)) }.glassButton()
            }
        }
        if !failed && !delivery.posted && !delivery.busy {
            HStack(spacing: 8) {
                Spacer()
                actions
            }.padding(.top, 3)
        }
    }

    @ViewBuilder private var actions: some View {
        Button("Discard", systemImage: "trash") { discard = true }
            .labelStyle(.iconOnly).glassButton().help("Discard")
            .confirmationDialog("Discard this item?", isPresented: $discard) {
                Button("Discard", role: .destructive) { Outbox.shared.remove(item.id) }
            }
        Button("Edit", action: edit).glassButton(prominent: needsEdit)
            .help("Move to Drafts and open the editor")
        switch delivery {
        case .notSent:
            Button("Retry") { Outbox.shared.retry(item, session: session) }.glassButton(prominent: true)
                .disabled(account?.me == nil)
        case .unconfirmed:
            Button("Send Again…") { warning = true }.glassButton()
                .disabled(account?.me == nil)
                .confirmationDialog("Send again?", isPresented: $warning) {
                    Button("Send Again") { Outbox.shared.retry(item, session: session) }
                } message: {
                    Text("If Jira already received it, sending again could create a duplicate.")
                }
        case .checkFailed, .waiting:
            Button("Check Again") {
                if account?.me != nil {
                    Outbox.shared.check(item, session: session)
                } else {
                    Task { await session.reconnect() }
                }
            }.glassButton()
        default: EmptyView()
        }
    }
}
