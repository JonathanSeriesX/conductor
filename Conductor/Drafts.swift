import SwiftUI

/// What is typed on an issue page and not yet sent: the comment box, an open description edit and an open comment
/// edit. Kept per issue and on disk, so a switch to another issue, or a relaunch, finds them exactly as they were.
struct IssueDraft: Codable, Equatable {
    struct Message: Codable, Equatable {
        var text: String
        var mentions: [String: String]
    }
    var comment = ""
    var commentMentions: [String: String] = [:]
    /// Kept separately until Jira answers. The next draft may have exactly the same text.
    var pendingComment: Message?
    /// A reply left while writing in another thread, by parent comment ID.
    var replies: [String: Message]?

    mutating func keepReply(_ root: String, text: String, mentions: [String: String]) {
        var message = Message(text: text, mentions: mentions)
        if let newer = replies?[root] {
            message.text = Drafts.joined(text, newer.text)
            message.mentions.merge(newer.mentions) { _, new in new }
        }
        if replies == nil { replies = [:] }
        replies?[root] = message
    }

    mutating func finishComment(ok: Bool) {
        guard let pendingComment else { return }
        if !ok {
            comment = Drafts.joined(pendingComment.text, comment)
            commentMentions.merge(pendingComment.mentions) { current, _ in current }
        }
        self.pendingComment = nil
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
        comment.isEmpty && pendingComment == nil && replies?.isEmpty != false && description == nil
            && editingComment == nil && summary == nil
    }
}

/// A New Issue window's form, kept while the window is open and after it closes, under File > Drafts.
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
}

@MainActor @Observable
final class Drafts {
    static let shared = Drafts()
    /// The comment on its way to Jira, per issue: gone from the box, kept in its draft on disk until Jira has it.
    private(set) var sending: Set<IssueTarget> = []
    private(set) var issues: [IssueTarget: IssueDraft] = Drafts.load("issueDrafts") ?? [:]
    /// Newest first. Not observed: the File menu reads `createTitles`, which changes only when a draft comes, goes
    /// or is renamed. Reading this, the whole menu bar rebuilt itself on every keystroke in a New Issue window.
    @ObservationIgnored private(set) var creates: [CreateDraft] = Drafts.load("createDrafts") ?? [] {
        didSet {
            let titles = creates.map(Title.init)
            if titles != createTitles { createTitles = titles }
        }
    }
    /// What File > Drafts shows of each draft.
    struct Title: Equatable, Identifiable {
        let request: CreateRequest
        let title: String
        var id: UUID { request.id }
        init(_ d: CreateDraft) { (request, title) = (d.request, String(d.summary.prefix(60))) }
    }
    private(set) var createTitles: [Title] = []
    private let issueWriter = SnapshotWriter<[IssueTarget: IssueDraft]>(defaultsKey: "issueDrafts")
    private let createWriter = SnapshotWriter<[CreateDraft]>(defaultsKey: "createDrafts")

    private init() {
        // A quit during a send left no receipt. Bring the unsent text back on the next launch.
        for (target, draft) in issues where draft.pendingComment != nil {
            issues[target]?.finishComment(ok: false)
        }
        createTitles = creates.map(Title.init)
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
        issues[target] = d.isEmpty ? nil : d
        issueWriter.save(issues)
    }

    /// The box was emptied into the thread.
    func send(_ target: IssueTarget, text: String, mentions: [String: String]) {
        guard sending.insert(target).inserted else { return }
        update(target) {
            $0.pendingComment = IssueDraft.Message(text: text, mentions: mentions)
            ($0.comment, $0.commentMentions) = ("", [:])
        }
    }

    /// Jira answered. Refused, the text goes back in the box, above anything typed there since.
    func sent(_ target: IssueTarget, ok: Bool) {
        guard sending.contains(target) else { return }
        update(target) { $0.finishComment(ok: ok) }
        sending.remove(target)  // last: the box reads its draft again
    }

    nonisolated static func joined(_ a: String, _ b: String) -> String {
        [a, b].filter { !$0.isEmpty }.joined(separator: "\n\n")
    }

    func set(_ d: CreateDraft) {
        Composer.handOverTyping()  // `d` can be a key behind: the window sets the whole next
        // Publish the replacement once. Removing and reinserting it rebuilt the
        // File menu twice per keystroke, even when only the description changed.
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
        Composer.handOverTyping()
        guard
            issues.keys.contains(where: { $0.accountID == id })
                || creates.contains(where: { $0.accountID == id || $0.request.accountID == id })
        else { return }
        sending = sending.filter { $0.accountID != id }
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

    private static func load<T: Decodable>(_ key: String) -> T? {
        UserDefaults.conductor.data(forKey: key).flatMap { try? JSONDecoder().decode(T.self, from: $0) }
    }

}
