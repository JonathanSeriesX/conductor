import Combine
import SwiftUI

/// What is typed on an issue page and not yet sent: the comment box, an open description edit and an open comment
/// edit. Kept per issue and on disk, so a switch to another issue, or a relaunch, finds them exactly as they were.
struct IssueDraft: Codable, Equatable {
    struct Message: Codable, Equatable {
        var text: String
        var mentions: [String: String]
    }
    var commentDate: Date?
    var replyDates: [String: Date]?
    var comment = ""
    var commentMentions: [String: String] = [:]
    /// Kept separately until Jira answers. The next draft may have exactly the same text.
    var pendingComment: Message?
    var commentSentAt: Date?
    var replySentAt: Date?
    /// When a text that Edit took back from Outbox first went out, by thread root ("" for a comment). Jira may have it.
    var firstSent: [String: Date]?
    /// Replies stay here even while their editors are open, keyed by thread root.
    var replies: [String: Message]?
    struct PendingReply: Codable, Equatable {
        let root: String
        let message: Message
    }
    var pendingReply: PendingReply?

    struct Mark: Equatable {
        let comment: Bool
        let replies: Set<String>
        var count: Int { (comment ? 1 : 0) + replies.count }

        /// A parent can still arrive on an older page.
        func missingParents(in page: CommentPage?) -> [String] {
            guard !replies.isEmpty, let page, page.comments.count >= page.total else { return [] }
            return replies.subtracting(page.comments.lazy.map(\.id)).sorted()
        }
    }

    var mark: Mark? {
        let roots = (replies ?? [:]).compactMap { hasText($0.value.text) ? $0.key : nil }
        let mark = Mark(comment: hasText(comment), replies: Set(roots))
        return mark.count == 0 ? nil : mark
    }

    mutating func setReply(_ root: String, _ message: Message?) {
        if replies == nil, message != nil { replies = [:] }
        if replies?[root] != message {
            if replyDates == nil, message != nil { replyDates = [:] }
            replyDates?[root] = message == nil ? nil : .now
        }
        replies?[root] = message
    }

    mutating func moveToComment(_ root: String) {
        guard let message = replies?[root] else { return }
        setReply(root, nil)
        comment = Drafts.joined(comment, message.text)
        commentMentions.merge(message.mentions) { current, _ in current }
    }

    mutating func keepReply(_ root: String, text: String, mentions: [String: String]) {
        var message = Message(text: text, mentions: mentions)
        if let newer = replies?[root] {
            message.text = Drafts.joined(text, newer.text)
            message.mentions.merge(newer.mentions) { _, new in new }
        }
        setReply(root, message)
    }

    mutating func finishReply(ok: Bool) {
        guard let pendingReply else { return }
        if !ok {
            let message = pendingReply.message
            keepReply(pendingReply.root, text: message.text, mentions: message.mentions)
        } else {
            firstSent?[pendingReply.root] = nil
        }
        self.pendingReply = nil
        replySentAt = nil
    }

    mutating func finishComment(ok: Bool) {
        guard let pendingComment else { return }
        if !ok {
            comment = Drafts.joined(pendingComment.text, comment)
            commentMentions.merge(pendingComment.mentions) { current, _ in current }
        } else {
            firstSent?[""] = nil
        }
        self.pendingComment = nil
        commentSentAt = nil
    }
    /// The description editor is open with this text; nil when it is closed.
    var description: String?
    var descriptionMentions: [String: String] = [:]
    /// What the editor opened with, so an untouched draft is never written back.
    var descriptionOriginal = ""
    /// The comment whose editor is open, with its text.
    var editingComment: String?
    var edit = ""
    var editMentions: [String: String] = [:]
    var editOriginal = ""
    /// A title Jira refused once the page had moved on, for the way back.
    var summary: String?
    var isEmpty: Bool {
        comment.isEmpty && pendingComment == nil && pendingReply == nil && replies?.isEmpty != false
            && description == nil
            && editingComment == nil && summary == nil
    }
}

/// A New Issue window's form, kept while the window is open and after it closes, in Drafts.
struct CreateDraft: Codable, Equatable, Identifiable {
    var request: CreateRequest
    var id: UUID { request.id }
    var accountID: UUID?
    var projectKey: String?
    var type: IssueType?
    var summary = ""
    var text = ""
    var mentions: [String: String] = [:]
    var assignee: JiraUser?
    var priority: Priority?
    var labels: [String] = []
    var parentKey = ""
    /// The cloned issue on the web, when its description held what the editor can't keep: a reopened draft still
    /// warns. Missing from drafts saved before it, which decode with none.
    var lossyClone: URL?
    var updated: Date?
    var pendingFields: [String: JSONValue]?
}

func hasText(_ text: String) -> Bool {
    text.unicodeScalars.contains { !CharacterSet.whitespacesAndNewlines.contains($0) }
}

enum DraftID: Hashable {
    case create(UUID)
    case message(IssueTarget, root: String?)

    var target: IssueTarget? {
        if case .message(let target, _) = self { return target }
        return nil
    }
}

@MainActor @Observable
final class Drafts {
    static let shared = Drafts()
    /// The comment on its way to Jira, per issue: gone from the box, kept in its draft on disk until Jira has it.
    private(set) var sending: Set<IssueTarget> = []
    private(set) var sendingReplies: Set<IssueTarget> = []
    // The list and the thread only need to know which editors have text, never each keystroke.
    private(set) var marks: [IssueTarget: IssueDraft.Mark] = [:]
    @ObservationIgnored private(set) var issues: [IssueTarget: IssueDraft]
    @ObservationIgnored private(set) var creates: [CreateDraft] {
        didSet {
            updateCreates()
            revision += 1
        }
    }
    // Only the open folder reads the revision. The sidebar and Go menu observe membership alone.
    private(set) var revision = 0 { didSet { changes.send() } }
    let changes = PassthroughSubject<Void, Never>()
    // Emptying an editor to rewrite the text must not close it. Only an explicit discard or send ends editing.
    let completed = PassthroughSubject<DraftID, Never>()
    let movedToOutbox = PassthroughSubject<OutboxItem, Never>()
    /// Edit in Outbox, or Move to Comment, added to a draft. Its editor, if one is open, reads it, or the next key writes
    /// over what came back.
    let takenBack = PassthroughSubject<DraftID, Never>()

    func discardMessage(_ target: IssueTarget, root: String?) {
        update(target) {
            if let root { $0.setReply(root, nil) } else { ($0.comment, $0.commentMentions) = ("", [:]) }
            $0.firstSent?[root ?? ""] = nil
        }
        completed.send(.message(target, root: root))
    }

    /// A reply whose parent is gone goes on as the issue's comment.
    func moveToComment(_ target: IssueTarget, root: String) {
        update(target) { $0.moveToComment(root) }
        takenBack.send(.message(target, root: nil))
    }

    private(set) var createIDs: Set<UUID> = []
    private func updateCreates() {
        let ids = Set(
            creates.lazy.filter { $0.pendingFields == nil && (hasText($0.summary) || hasText($0.text)) }.map(\.id))
        if ids != createIDs { createIDs = ids }
    }

    var count: Int { marks.values.reduce(createIDs.count) { $0 + $1.count } }

    func contains(_ id: DraftID) -> Bool {
        switch id {
        case .create(let uuid): createIDs.contains(uuid)
        case .message(let target, nil): marks[target]?.comment == true
        case .message(let target, let root?): marks[target]?.replies.contains(root) == true
        }
    }

    private let issueWriter: SnapshotWriter<[IssueTarget: IssueDraft]>
    private let createWriter: SnapshotWriter<[CreateDraft]>

    init(defaults: UserDefaults = .conductor) {
        issues = Self.load("issueDrafts", defaults) ?? [:]
        creates = Self.load("createDrafts", defaults) ?? []
        issueWriter = SnapshotWriter(defaultsKey: "issueDrafts", defaults: defaults)
        createWriter = SnapshotWriter(defaultsKey: "createDrafts", defaults: defaults)
        // A quit after submit doesn't tell us whether Jira accepted it. Recover the exact attempt
        // separately, leaving any subsequent typing in its editor.
        for (target, draft) in issues where draft.pendingComment != nil || draft.pendingReply != nil {
            if let message = draft.pendingComment {
                Outbox.shared.add(
                    OutboxItem(
                        accountID: target.accountID, content: .message(key: target.key, root: nil, message: message),
                        date: draft.commentSentAt ?? .now))
            }
            if let reply = draft.pendingReply {
                Outbox.shared.add(
                    OutboxItem(
                        accountID: target.accountID,
                        content: .message(key: target.key, root: reply.root, message: reply.message),
                        date: draft.replySentAt ?? .now))
            }
            keep(target) {
                $0.finishComment(ok: true)
                $0.finishReply(ok: true)
            }
        }
        for var draft in creates {
            guard let fields = draft.pendingFields, let accountID = draft.accountID else { continue }
            draft.pendingFields = nil
            Outbox.shared.add(
                OutboxItem(
                    id: draft.id, accountID: accountID, content: .create(draft, fields: fields),
                    date: draft.updated ?? .now))
            removeCreate(draft.id)
        }
        marks = issues.compactMapValues(\.mark)
        updateCreates()
        NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { [issueWriter, createWriter] _ in
            issueWriter.flush()
            createWriter.flush()
        }
    }

    subscript(target: IssueTarget) -> IssueDraft {
        Composer.handOverTyping()
        return issues[target] ?? IssueDraft()
    }

    func update(_ target: IssueTarget, _ change: (inout IssueDraft) -> Void) {
        Composer.handOverTyping()
        keep(target, change)
    }

    /// `update` by the composer itself, for a text its owner has not been told of.
    func keep(_ target: IssueTarget, _ change: (inout IssueDraft) -> Void) {
        var d = issues[target] ?? IssueDraft()
        change(&d)
        if d.comment != (issues[target]?.comment ?? "") { d.commentDate = d.comment.isEmpty ? nil : .now }
        issues[target] = d.isEmpty ? nil : d
        let mark = d.mark
        if marks[target] != mark { marks[target] = mark }
        revision += 1
        issueWriter.save(issues)
    }

    func waitForSave() async {
        await Task.detached(priority: .utility) { [issueWriter] in issueWriter.flush() }.value
    }

    /// The box was emptied into the thread.
    func send(_ target: IssueTarget, text: String, mentions: [String: String]) {
        guard sending.insert(target).inserted else { return }
        update(target) {
            $0.commentSentAt = $0.firstSent?[""] ?? .now
            $0.pendingComment = IssueDraft.Message(text: text, mentions: mentions)
            ($0.comment, $0.commentMentions) = ("", [:])
        }
    }

    /// Only a write that never reached the submit path returns to the editor.
    func failedMessage(_ target: IssueTarget, root: String?, issue: Issue?, error: any Error, session: Session) {
        guard let draft = issues[target],
            let message = root == nil ? draft.pendingComment : draft.pendingReply?.message
        else { return }
        let item = OutboxItem(
            accountID: target.accountID, content: .message(key: target.key, root: root, message: message),
            date: (root == nil ? draft.commentSentAt : draft.replySentAt) ?? .now,
            summary: issue?.fields.summary, original: root.flatMap { id in issue?.thread?.first { $0.id == id } })
        Outbox.shared.failed(item, error: error, session: session)
        update(target) {
            if root == nil { $0.finishComment(ok: true) } else { $0.finishReply(ok: true) }
        }
        movedToOutbox.send(item)
        completed.send(item.draftID)
    }

    func sent(_ target: IssueTarget, ok: Bool) {
        guard sending.contains(target) else { return }
        update(target) { $0.finishComment(ok: ok) }
        sending.remove(target)  // the box reads its draft again
        if ok { completed.send(.message(target, root: nil)) }
    }

    func sendReply(_ target: IssueTarget, root: String, message: IssueDraft.Message) {
        guard sendingReplies.insert(target).inserted else { return }
        update(target) {
            $0.replySentAt = $0.firstSent?[root] ?? .now
            $0.pendingReply = .init(root: root, message: message)
            $0.setReply(root, nil)
        }
    }

    func sentReply(_ target: IssueTarget, ok: Bool) {
        guard sendingReplies.contains(target) else { return }
        let root = issues[target]?.pendingReply?.root
        update(target) { $0.finishReply(ok: ok) }
        sendingReplies.remove(target)
        if ok, let root { completed.send(.message(target, root: root)) }
    }

    nonisolated static func joined(_ a: String, _ b: String) -> String {
        [a, b].filter { !$0.isEmpty }.joined(separator: "\n\n")
    }

    func set(_ d: CreateDraft) {
        Composer.handOverTyping()  // `d` can be a key behind: the window sets the whole next
        // Publish the replacement once.
        if creates.first?.id == d.id {
            creates[0] = d
        } else {
            creates = [d] + creates.filter { $0.id != d.id }
        }
        createWriter.save(creates)
    }

    /// The description still being typed in a New Issue window that has a draft: its first letter makes one.
    func keep(_ id: UUID, text: String) {
        guard let i = creates.firstIndex(where: { $0.id == id }) else { return }
        creates[i].text = text
        creates[i].updated = .now
        createWriter.save(creates)
    }

    func removeCreate(_ id: UUID) {
        Composer.handOverTyping()  // now, not after: it would save the draft again
        // An empty form calls this on every change from its first frame: a removal of nothing still wrote the
        // defaults and had the File menu, which reads `creates`, rebuild itself a few times per window (CON-244).
        guard creates.contains(where: { $0.id == id }) else { return }
        creates.removeAll { $0.id == id }
        createWriter.save(creates)
    }

    func forget(account id: UUID) {
        Outbox.shared.forget(account: id)
        Composer.handOverTyping()
        guard
            issues.keys.contains(where: { $0.accountID == id })
                || creates.contains(where: { $0.accountID == id || $0.request.accountID == id })
        else { return }
        sending = sending.filter { $0.accountID != id }
        sendingReplies = sendingReplies.filter { $0.accountID != id }
        marks = marks.filter { $0.key.accountID != id }
        issues = issues.filter { $0.key.accountID != id }
        creates = creates.compactMap { draft in
            guard (draft.accountID ?? draft.request.accountID) != id else { return nil }
            // The project picker may have moved this draft to another account.
            guard draft.request.accountID == id else { return draft }
            var kept = draft
            kept.request = CreateRequest(id: draft.id, accountID: draft.accountID, projectKey: draft.projectKey)
            kept.lossyClone = nil
            return kept
        }
        // A keystroke or an earlier save may still be on the writer's queue.
        issueWriter.save(issues)
        createWriter.save(creates)
        issueWriter.flush()
        createWriter.flush()
    }

    private static func load<T: Decodable>(_ key: String, _ defaults: UserDefaults) -> T? {
        defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(T.self, from: $0) }
    }

}

extension Color {
    static func draftInk(_ scheme: ColorScheme) -> Color {
        scheme == .light ? Color(red: 0.61, green: 0.30, blue: 0.04) : .orange
    }
}

struct DraftPreview: View {
    let text: String
    var reply = false
    var canResume = true
    var missingParent = false
    let resume: () -> Void
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        Button(action: resume) {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 5) {
                    Image(systemName: "square.and.pencil")
                    Text(reply ? "Draft reply" : "Draft comment")
                    Spacer()
                    if canResume {
                        Text(missingParent ? "Move to Comment" : "Resume")
                        Image(systemName: "chevron.forward").imageScale(.small)
                    }
                }
                .font(.callout.weight(.medium))
                .foregroundStyle(Color.draftInk(scheme))
                Text(verbatim: String(text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(300)))
                    .lineLimit(2).multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 12).padding(.vertical, 10)
            .background(.orange.opacity(0.08), in: .rect(cornerRadius: 10))
            .contentShape(.rect)
        }.buttonStyle(.plain).disabled(!canResume)
    }
}

/// Confirm the first local save without changing the format bar's width as typing continues.
struct DraftActions: View {
    let focused: Bool
    let collapse: () -> Void
    let discard: () -> Void
    @State private var saved = false
    @State private var confirming = false

    var body: some View {
        HStack(spacing: 8) {
            Label("Saved on this Mac", systemImage: "checkmark")
                .font(.caption).foregroundStyle(.secondary).fixedSize().opacity(saved ? 1 : 0)
                .task {
                    await Drafts.shared.waitForSave()
                    saved = true
                }
            Button("Collapse", systemImage: "chevron.up", action: collapse)
                .labelStyle(.iconOnly).buttonStyle(.plain).foregroundStyle(.secondary)
                .help("Collapse").keyboardShortcut(focused ? .cancelAction : nil)
            Button("Delete Draft", systemImage: "trash") { confirming = true }
                .labelStyle(.iconOnly).buttonStyle(.plain).foregroundStyle(.secondary)
                .help("Delete this draft")
                .confirmationDialog("Delete this draft?", isPresented: $confirming) {
                    Button("Delete Draft", role: .destructive, action: discard)
                }
        }
    }
}
