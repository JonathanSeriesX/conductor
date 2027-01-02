import Combine
import Foundation
import Observation

struct OutboxItem: Identifiable, Codable, Equatable, Sendable {
    enum Content: Codable, Equatable, Sendable {
        case message(key: String, root: String?, message: IssueDraft.Message)
        case create(CreateDraft, fields: [String: JSONValue])
    }

    enum Delivery: Codable, Equatable, Sendable {
        case notSent(String)
        case rejected(String)
        case checking, waiting, unconfirmed
        case checkFailed(String)
        case sending
        case posted(key: String, date: Date, existing: Bool)

        var posted: Bool {
            if case .posted = self { return true }
            return false
        }

        static func failure(_ error: any Error) -> Self {
            if let status = (error as? JiraError)?.status, (400..<500).contains(status), status != 408 {
                return status == 429 || status == 401
                    ? .notSent(error.localizedDescription) : .rejected(error.localizedDescription)
            }
            if let code = (error as? URLError)?.code,
                [.notConnectedToInternet, .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed].contains(code)
            {
                return .notSent(error.localizedDescription)
            }
            // The sign-in could not be renewed, so Jira never took the write.
            if error is OAuth.Failure || (error as? URLError)?.failingURL?.host() == OAuth.service.host() {
                return .notSent(error.localizedDescription)
            }
            // A timeout, a dropped connection or a gateway error can follow a successful write.
            return .checking
        }
    }

    var id = UUID()
    let accountID: UUID
    let content: Content
    var date = Date.now
    /// Retrying changes the search window of a new issue, never the row's position.
    var retriedAt: Date?
    var sentAt: Date { retriedAt ?? date }
    var delivery: Delivery = .checking
    var summary: String?
    var original: Comment?

    var draftID: DraftID {
        switch content {
        case .message(let key, let root, _): .message(.init(accountID: accountID, key: key), root: root)
        case .create(let draft, _): .create(draft.id)
        }
    }

    /// Jira supplies the creator filter through currentUser(). Compare the fields actually sent, since
    /// a project's create screen may have hidden some of the values still in the form.
    func matches(_ issue: Issue, server: Bool) throws -> Bool {
        guard case .create(let draft, let fields) = content, let created = issue.fields.created,
            (-60...300).contains(created.timeIntervalSince(sentAt)),
            issue.fields.project?.key == draft.projectKey, issue.fields.issuetype.id == draft.type?.id,
            issue.fields.summary == fields["summary"]?.string,
            (issue.fields.parent?.key ?? "") == draft.parentKey.trimmingCharacters(in: .whitespaces).uppercased(),
            fields["assignee"] == nil || issue.fields.assignee?.accountId == draft.assignee?.accountId,
            fields["priority"] == nil || issue.fields.priority?.id == draft.priority?.id,
            fields["labels"] == nil || Set(issue.fields.labels ?? []) == Set(draft.labels)
        else { return false }
        guard let description = fields["description"] else { return issue.fields.description == nil }
        let doc = try JSONDecoder().decode(ADFNode.self, from: JSONEncoder().encode(description))
        return issue.fields.description?.sameSubmission(as: doc, server: server) == true
    }
}

extension IssueDraft.Message {
    var document: ADFNode {
        .document(markdown: text.trimmingCharacters(in: .whitespacesAndNewlines), mentions: mentions)
    }
}

extension ADFNode {
    /// Local task IDs change on each parse. Jira may also supply a display name for a mention.
    /// Keep the actual user, file and link identities, formatting and checklist states.
    private var comparable: Self {
        var node = self
        node.attrs?["localId"] = nil
        node.attrs?["wiki"] = nil  // which the document was read from
        if type == "mention", let id = attr("id") { node.attrs = ["id": .string(id)] }
        if node.attrs?.isEmpty == true { node.attrs = nil }
        if node.marks?.isEmpty == true { node.marks = nil }
        node.content = content?.map(\.comparable)
        if node.content?.isEmpty == true { node.content = nil }  // Cloud returns an empty block without it
        return node
    }

    func sameSubmission(as sent: ADFNode, server: Bool) -> Bool {
        comparable == (server ? Self.document(wiki: sent.attr("wiki") ?? sent.wiki) : sent).comparable
    }
}

extension Comment {
    func matches(author: String, root: String?, body: ADFNode, server: Bool) -> Bool {
        !PendingID.holds(id) && self.author?.accountId == author && parentId == root
            && self.body.sameSubmission(as: body, server: server)
    }
}

struct PostReceipt: Sendable {
    let key: String
    var issueID: String?
    var date = Date.now
}

extension JiraClient {
    func findPost(_ item: OutboxItem, author: String) async throws -> PostReceipt? {
        guard account.id == item.accountID else { throw CancellationError() }
        switch item.content {
        case .message(let key, let root, let message):
            let doc = message.document
            if let match = try await matchingComment(key, author: author, root: root, body: doc, firstSent: item.date) {
                return PostReceipt(key: key, date: match.created)
            }
        case .create(let draft, _):
            guard let project = draft.projectKey, let type = draft.type?.id else { throw URLError(.badURL) }
            let minutes = max(2, Int(-item.sentAt.timeIntervalSinceNow / 60) + 2)
            let jql =
                "project = \"\(project)\" AND issuetype = \(type) AND creator = currentUser() AND created >= -\(minutes)m ORDER BY created DESC"
            var fields = "summary,status,issuetype,project,created,description,parent,assignee,priority,labels"
            if let link = epics?.link { fields += ",\(link)" }
            var token: String?
            repeat {
                let page = try await search(jql: jql, nextPageToken: token, fields: fields, maxResults: 20)
                for issue in page.issues {
                    if try item.matches(issue, server: account.isServer) {
                        return PostReceipt(key: issue.key, issueID: issue.id, date: issue.fields.created ?? item.sentAt)
                    }
                }
                token = page.nextPageToken
            } while token != nil
        }
        return nil
    }
}

@MainActor @Observable
final class Outbox {
    static let shared = Outbox()
    private let defaults: UserDefaults
    private static let key = "outbox"
    private(set) var items: [OutboxItem] {
        didSet {
            if items.isEmpty {
                defaults.removeObject(forKey: Self.key)
            } else if let data = try? JSONEncoder().encode(items) {
                defaults.set(data, forKey: Self.key)
            }
        }
    }
    let posted = PassthroughSubject<OutboxItem, Never>()
    @ObservationIgnored private var checks: [UUID: (client: JiraClient, task: Task<Void, Never>)] = [:]

    init(defaults: UserDefaults = .conductor) {
        self.defaults = defaults
        items = defaults.data(forKey: Self.key).flatMap { try? JSONDecoder().decode([OutboxItem].self, from: $0) } ?? []
    }

    func add(_ item: OutboxItem) {
        guard !items.contains(where: { $0.id == item.id }) else { return }
        items.insert(item, at: items.firstIndex { $0.date <= item.date } ?? items.endIndex)
    }

    func message(_ target: IssueTarget, root: String?, body: ADFNode) -> OutboxItem? {
        items.first { item in
            guard item.draftID == .message(target, root: root),
                case .message(_, _, let message) = item.content
            else { return false }
            return body.sameSubmission(as: message.document, server: false)
        }
    }

    func failed(_ item: OutboxItem, error: any Error, session: Session) {
        var failed = item
        failed.delivery = .failure(error)
        add(failed)
        if failed.delivery == .checking { check(failed, session: session) }
    }

    func resume(in session: Session, launch: Bool = false, host: String? = nil) {
        for item in items {
            if let host, session.state(item.accountID)?.host != host { continue }
            switch item.delivery {
            case .waiting, .checking: check(item, session: session)
            case .sending, .unconfirmed, .checkFailed: if launch { check(item, session: session) }
            default: break
            }
        }
    }

    func remove(_ id: UUID) {
        checks.removeValue(forKey: id)?.task.cancel()
        items.removeAll { $0.id == id }
    }

    func forget(account id: UUID) {
        for item in items where item.accountID == id { remove(item.id) }
    }

    func edit(_ item: OutboxItem) -> DraftID? {
        Composer.handOverTyping()
        guard items.contains(item), item.delivery != .sending else { return nil }
        let drafts = Drafts.shared
        switch item.content {
        case .create(var draft, _):
            draft.updated = .now
            drafts.set(draft)
        case .message(let key, let root, let message):
            let target = IssueTarget(accountID: item.accountID, key: key)
            drafts.update(target) { draft in
                draft.firstSent = (draft.firstSent ?? [:]).merging([root ?? "": item.date]) { $1 }
                if let root {
                    draft.keepReply(root, text: message.text, mentions: message.mentions)
                } else {
                    draft.comment = Drafts.joined(message.text, draft.comment)
                    draft.commentMentions.merge(message.mentions) { current, _ in current }
                }
            }
        }
        remove(item.id)
        return item.draftID
    }

    @discardableResult
    private func set(_ id: UUID, _ delivery: OutboxItem.Delivery) -> Bool {
        guard let i = items.firstIndex(where: { $0.id == id }) else { return false }
        items[i].delivery = delivery
        return true
    }

    /// `existing`: a resend found it in Jira and posted nothing.
    private func confirmed(_ item: OutboxItem, _ receipt: PostReceipt, existing: Bool = false, session: Session) {
        guard items.contains(where: { $0.id == item.id }) else { return }
        var copy = item
        copy.delivery = .posted(key: receipt.key, date: receipt.date, existing: existing)
        posted.send(copy)
        items.removeAll { $0.id == item.id }
        session.state(item.accountID)?.writes.committed(receipt.key, id: receipt.issueID)
        session.touched(receipt.key)
        if case .create(let draft, _) = item.content {
            session.created.send(IssueTarget(accountID: item.accountID, key: receipt.key))
            if !draft.parentKey.isEmpty {
                session.touched(draft.parentKey.trimmingCharacters(in: .whitespaces).uppercased())
            }
        }
    }

    /// These are read deadlines relative to the first check. No timer ever repeats a write.
    static let deadlines = [0, 1, 2, 4, 8, 15, 30]

    func check(_ item: OutboxItem, session: Session) {
        guard items.contains(item) else { return }
        guard let state = session.state(item.accountID), let author = state.me?.accountId else {
            set(item.id, .waiting)
            return
        }
        if let running = checks[item.id] {
            // A check begun with an earlier sign-in can take no answer any more: start over with the new one.
            guard !state.accepts(running.client) else { return }
            running.task.cancel()
        }
        let client = state.client
        set(item.id, .checking)
        let task = Task {
            defer { if !Task.isCancelled { checks[item.id] = nil } }
            let start = ContinuousClock.now
            for second in Self.deadlines {
                try? await Task.sleep(until: start.advanced(by: .seconds(second)), clock: .continuous)
                guard state.accepts(client) else { return }
                do {
                    let result = try await client.findPost(item, author: author)
                    guard state.accepts(client) else { return }
                    if let result {
                        confirmed(item, result, session: session)
                        return
                    }
                    set(item.id, .checking)
                } catch {
                    guard state.accepts(client) else { return }
                    if error.isOffline {
                        set(item.id, .waiting)
                        if second == Self.deadlines.last { return }
                    } else if let status = (error as? JiraError)?.status, (500...599).contains(status),
                        second != Self.deadlines.last
                    {
                        continue
                    } else {
                        set(item.id, .checkFailed(error.localizedDescription))
                        return
                    }
                }
            }
            set(item.id, .unconfirmed)
        }
        checks[item.id] = (client, task)
    }

    func retry(_ item: OutboxItem, session: Session) {
        guard items.contains(item), let state = session.state(item.accountID), let author = state.me?.accountId else {
            return
        }
        switch item.delivery {
        case .notSent, .unconfirmed: break
        default: return
        }
        let client = state.client
        let key = item.draftID.target?.key ?? String(localized: "New Issue")
        set(item.id, .sending)
        _ = state.writes.enqueue([key]) {
            defer {
                // A credential change can interrupt the preflight or the write itself: look with the new sign-in.
                if let item = self.items.first(where: { $0.id == item.id && $0.delivery == .sending }) {
                    self.check(item, session: session)
                }
            }
            guard state.accepts(client) else { return }
            // Recheck inside the same queue as ordinary posts, even for an explicit Send Again.
            do {
                if let receipt = try await client.findPost(item, author: author) {
                    if state.accepts(client) { self.confirmed(item, receipt, existing: true, session: session) }
                    return
                }
            } catch {
                if !client.account.cacheAccess.isRemoved {
                    if case .notSent = item.delivery {
                        self.set(item.id, .notSent(error.localizedDescription))
                    } else {
                        self.set(item.id, error.isOffline ? .waiting : .checkFailed(error.localizedDescription))
                    }
                }
                return
            }
            guard state.accepts(client), let index = self.items.firstIndex(where: { $0.id == item.id }) else { return }
            var attempt = item
            attempt.retriedAt = .now
            self.items[index].retriedAt = attempt.retriedAt
            do {
                let receipt: PostReceipt
                switch item.content {
                case .message(let key, let root, let message):
                    let comment = try await client.addComment(key, body: message.document, parentId: root)
                    receipt = PostReceipt(key: key, date: comment?.created ?? .now)
                case .create(_, let fields):
                    let created = try await client.createIssue(fields: fields)
                    receipt = PostReceipt(key: created.key, issueID: created.id)
                }
                self.confirmed(attempt, receipt, session: session)
            } catch {
                guard !client.account.cacheAccess.isRemoved else { return }
                attempt.delivery = .failure(error)
                guard self.set(item.id, attempt.delivery) else { return }
                if attempt.delivery == .checking { self.check(attempt, session: session) }
            }
        }
    }
}
