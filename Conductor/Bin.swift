import SwiftUI

/// What a deletion, or a change that is hard to take back, leaves behind: enough to put it back from the Bin.
struct BinItem: Codable, Identifiable {
    enum Kind: Codable {
        /// `parent`: the comment it replied to; missing from what was saved before replies kept it.
        case comment(ADFNode, parent: String?)
        /// The bytes are in the Bin's folder under `file`.
        case attachment(filename: String, file: String)
        case link(type: String, from: String, to: String)
        case worklog(seconds: Int, comment: ADFNode?, started: Date)
        /// The parent before it was removed or replaced.
        case parent(String?)
        /// The status before the transition.
        case status(Status)
        case preset(CustomPreset)
    }
    let id: UUID
    let date: Date
    /// nil for a filter over all accounts.
    let accountID: UUID?
    let key: String
    let kind: Kind

    var title: String {
        switch kind {
        case .comment: String(localized: "Comment on \(key)")
        case .attachment: String(localized: "Attachment on \(key)")
        case .link(_, let from, let to): String(localized: "Link between \(from) and \(to)")
        case .worklog: String(localized: "Work log on \(key)")
        case .parent: String(localized: "Parent of \(key)")
        case .status: String(localized: "Status of \(key)")
        case .preset: String(localized: "Filter")
        }
    }

    var detail: String {
        switch kind {
        case .comment(let body, _): body.plainText
        case .attachment(let name, _): name
        case .link(let type, _, _): type
        case .worklog(let seconds, _, _): Duration.seconds(seconds).formatted(.units(allowed: [.hours, .minutes]))
        case .parent(let p): p ?? String(localized: "None")
        case .status(let s): String(localized: "Was \(s.name)")
        case .preset(let p): p.name
        }
    }

    var symbol: String {
        switch kind {
        case .comment: "text.bubble"
        case .attachment: "paperclip"
        case .link: "link"
        case .worklog: "clock"
        case .parent: "arrow.turn.left.up"
        case .status: "arrow.triangle.2.circlepath"
        case .preset(let p): p.symbol
        }
    }
}

struct BinError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

/// ⌘Z outside a text view opens the Bin, this app's undo: the Edit menu's Undo reads "Undo…" and is enabled while
/// the Bin holds something. A text view being edited keeps its own undo, title and all. SwiftUI builds the Edit
/// menu and rebuilds it as focus moves, so the item is retargeted whenever one is added.
@MainActor final class BinUndo: NSObject, NSMenuItemValidation {
    static let shared = BinUndo()
    static var openBin: () -> Void = {}
    private static let undo = Selector(("undo:"))

    static func install() {
        NotificationCenter.default.addObserver(forName: NSMenu.didAddItemNotification, object: nil, queue: .main) {
            note in
            nonisolated(unsafe) let menu = note.object as? NSMenu  // read on the main queue, where it was posted
            let i = note.userInfo?["NSMenuItemIndex"] as? Int
            MainActor.assumeIsolated {
                guard let menu, let i, i < menu.items.count, menu.items[i].action == undo else { return }
                menu.items[i].target = shared
                menu.items[i].action = #selector(undoOrBin(_:))
            }
        }
    }

    private var editingText: Bool { NSApp.keyWindow?.firstResponder is NSTextView }

    @objc func undoOrBin(_ sender: Any?) {
        if editingText { NSApp.sendAction(Self.undo, to: nil, from: sender) } else { Self.openBin() }
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        // The text's own answer, asked of whoever would get undo: (the window, from its undo manager).
        if editingText, let t = NSApp.target(forAction: Self.undo) as? NSMenuItemValidation {
            let probe = NSMenuItem(title: item.title, action: Self.undo, keyEquivalent: "")
            let can = t.validateMenuItem(probe)
            item.title = probe.title
            return can
        }
        item.title = String(localized: "Undo…")
        return !Bin.shared.items.isEmpty
    }
}

/// Deleted things, newest first, on disk. Replaces confirmation dialogs: deleting is one click, and so is undoing it.
@MainActor @Observable
final class Bin {
    static let shared = Bin()
    private(set) var items: [BinItem]
    /// On their way back to Jira: out of sight at once, but in the Bin and on disk until Jira has them.
    private var restoring: Set<UUID> = []
    /// What the Bin shows.
    var shown: [BinItem] { items.filter { !restoring.contains($0.id) } }

    nonisolated private static let dir = URL.applicationSupportDirectory.appending(
        path: "Conductor/bin", directoryHint: .isDirectory)
    nonisolated private static let file = dir.appending(path: "items.json")
    private let directory: URL

    /// Deletes a file from Jira once its bytes are beside the list: with no room for them there, it stays in Jira.
    nonisolated func delete(_ a: Attachment, of key: String, client: JiraClient) async throws {
        let data = try await client.data(for: a.content)
        let file = UUID().uuidString  // without the file's name, which can be as long as the disk allows
        let copy = directory.appending(path: file)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try data.write(to: copy, options: .atomic)
        do { try await client.deleteAttachment(id: a.id) } catch {
            try? FileManager.default.removeItem(at: copy)
            throw error
        }
        await put(.attachment(filename: a.filename, file: file), account: client.account, key: key)
    }

    /// A deletion can finish after sign-out, even after the same account has been added again.
    func put(_ kind: BinItem.Kind, account: Account, key: String) {
        guard !account.cacheAccess.isRemoved else {
            discard(kind)
            return
        }
        put(kind, account: account.id, key: key)
    }

    func put(_ kind: BinItem.Kind, account: UUID?, key: String) {
        items.insert(BinItem(id: UUID(), date: .now, accountID: account, key: key, kind: kind), at: 0)
        for old in items.dropFirst(100) { discard(old.kind) }
        items = Array(items.prefix(100))
        save()
    }

    func remove(_ item: BinItem) {
        discard(item.kind)
        items.removeAll { $0.id == item.id }
        save()
    }

    /// All it shows: Jira may yet refuse one on its way, and it comes back here.
    func empty() {
        for i in shown { discard(i.kind) }
        items.removeAll { !restoring.contains($0.id) }
        save()
    }

    /// Puts the item back in Jira (or the sidebar) and takes it out of the Bin: out of sight now, and back in its
    /// place if Jira refuses it.
    func restore(_ item: BinItem, session: Session) -> Task<Void, any Error> {
        restoring.insert(item.id)
        let owner = item.accountID.flatMap(session.state)?.account.writeOwner
        let id = OutgoingWrites.shared.begin([item.key], owner: owner)
        return Task {
            defer {
                restoring.remove(item.id)
                OutgoingWrites.shared.end(id)
            }
            // Sign-out may have removed the item or narrowed a shared preset before this task ran.
            guard let current = items.first(where: { $0.id == item.id }) else { return }
            do {
                try await send(current, session: session)
                if case .status(let status) = current.kind {
                    Speech.transition(status.name).confirmed(item.key)
                } else {
                    Speech.save.confirmed(item.key)
                }
            } catch {
                OutgoingWrites.shared.refused([item.key], error, owner: owner)
                throw error
            }
        }
    }

    private func send(_ item: BinItem, session: Session) async throws {
        if case .preset(let p) = item.kind {
            session.restorePreset(p)
            remove(item)
            return
        }
        guard let st = item.accountID.flatMap(session.state) else {
            throw BinError(message: String(localized: "The account this issue belongs to is no longer signed in."))
        }
        let c = st.client
        switch item.kind {
        case .comment(let body, let parent):
            do { try await c.addComment(item.key, body: body, parentId: parent) } catch {
                // Jira's 400 once the parent and its last reply are gone: the text goes back on its own.
                guard parent != nil, (error as? JiraError)?.status == 400 else { throw error }
                try await c.addComment(item.key, body: body)
            }
        case .attachment(let name, let file):
            try await c.uploadAttachment(
                item.key, data: try Data(contentsOf: directory.appending(path: file)), filename: name)
        case .link(let type, let from, let to): try await c.link(type: type, from: from, to: to)
        case .worklog(let seconds, let comment, let started):
            try await c.addWorklog(
                item.key, seconds: seconds, comment: comment, started: started, adjustsEstimate: false)
        case .parent(let p):
            // Only a standard issue's parent ever lands here: Server never lets a subtask change its own.
            try await c.editIssue(item.key, fields: c.parentFields(p, subtask: false))
        case .status(let old):
            guard let t = try await c.transitions(item.key).first(where: { $0.to.id == old.id }) else {
                throw BinError(
                    message: String(localized: "No transition back to \(old.name) is allowed for \(item.key)."))
            }
            try await c.transition(item.key, to: t.id)
        case .preset: break
        }
        remove(item)
        st.writes.committed(item.key, id: st.peek[item.key]?.id)
        session.touched(item.key)
    }

    private func discard(_ kind: BinItem.Kind) {
        if case .attachment(_, let file) = kind {
            try? FileManager.default.removeItem(at: directory.appending(path: file))
        }
    }

    func forget(account id: UUID) {
        guard
            items.contains(where: {
                if case .preset(let p) = $0.kind {
                    return p.filters.account == id || p.filters.accounts?.contains(id) == true
                }
                return $0.accountID == id
            })
        else { return }
        items = items.compactMap { item in
            if case .preset(var p) = item.kind {
                guard let filters = p.filters.excluding(id) else { return nil }
                p.filters = filters
                return BinItem(
                    id: item.id, date: item.date, accountID: filters.account, key: item.key, kind: .preset(p))
            }
            guard item.accountID == id else { return item }
            discard(item.kind)
            return nil
        }
        save()
        writer.flush()
    }

    private let writer: SnapshotWriter<[BinItem]>

    init(file: URL = Bin.file) {
        directory = file.deletingLastPathComponent()
        items = (try? JSONDecoder().decode([BinItem].self, from: Data(contentsOf: file))) ?? []
        writer = SnapshotWriter(file: file)
        // Quitting writes what is still waiting, before the app goes.
        NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { [writer] _ in writer.flush() }
    }

    private func save() { writer.save(items) }
}

/// Encodes the newest snapshot on the disk queue. Bulk Bin changes and edits arriving
/// while an earlier save is writing each replace the queued snapshot.
final class SnapshotWriter<Value: Encodable & Sendable>: @unchecked Sendable {
    private let persist: @Sendable (Data) throws -> Void
    private let delay: TimeInterval
    private let queue = DispatchQueue(label: "org.evgenii.conductor.snapshot", qos: .utility)
    /// Guards `pending` and `scheduled`.
    private let lock = NSLock()
    private var pending: Value?
    private var scheduled = false

    init(file: URL, delay: TimeInterval = 0.3) {
        self.delay = delay
        persist = { data in
            try FileManager.default.createDirectory(
                at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: file, options: .atomic)
        }
    }

    init(defaultsKey key: String, defaults: UserDefaults = .conductor, delay: TimeInterval = 0) {
        self.delay = delay
        nonisolated(unsafe) let defaults = defaults
        persist = { defaults.set($0, forKey: key) }
    }

    /// A later call before the write replaces the queued value.
    func save(_ items: Value) {
        let schedule = lock.withLock {
            pending = items
            defer { scheduled = true }
            return !scheduled
        }
        guard schedule else { return }
        // The system must not kill the app while a write waits.
        ProcessInfo.processInfo.disableSuddenTermination()
        queue.asyncAfter(deadline: .now() + delay) { self.write() }
    }

    /// Writes whatever is waiting, and returns when it is on disk.
    func flush() { queue.sync { write() } }

    private func write() {
        let (items, wasScheduled) = lock.withLock {
            defer { (pending, scheduled) = (nil, false) }
            return (pending, scheduled)
        }
        if let items { try? persist(JSONEncoder().encode(items)) }
        if wasScheduled { ProcessInfo.processInfo.enableSuddenTermination() }
    }
}

struct BinView: View {
    @Environment(\.interfaceScale) private var scale
    @Environment(Session.self) private var session
    @State private var error: String?
    @State private var emptying = false
    private var bin: Bin { Bin.shared }

    var body: some View {
        Group {
            if bin.shown.isEmpty {
                ContentUnavailableView(
                    "The Bin is empty", systemImage: "trash",
                    description: Text("Reversible changes you made are kept here."))
            } else {
                List(bin.shown) { item in
                    HStack(spacing: 10) {
                        FilterIcon.image(item.symbol).foregroundStyle(.secondary).frame(width: 20)
                            .accessibilityHidden(true)  // the title beside it says what the item is
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.title).font(.callout.weight(.semibold))
                            Text(item.detail).font(.callout).foregroundStyle(.secondary).lineLimit(2)
                        }
                        Spacer()
                        RelativeTime(date: item.date).font(.caption)
                            .foregroundStyle(.tertiary).help(item.date.formatted())
                        Button("Restore") { restore(item) }.glassButton()
                    }
                    .padding(.vertical, 4)
                }
                .scrollContentBackground(.hidden)
            }
        }
        .frame(minWidth: 480, maxWidth: .infinity, minHeight: 320, maxHeight: .infinity)
        .background(Backdrop())
        .zoomTitle(Text("Bin"))
        .toolbar {
            ToolbarItem {
                Button("Empty Bin", systemImage: "trash.slash") { emptying = true }
                    .disabled(bin.shown.isEmpty)
                    .toolbarIcon(scale)
                    // The one dialog left, as the Finder's: this is the step that cannot be taken back.
                    .confirmationDialog("Empty the Bin?", isPresented: $emptying, titleVisibility: .visible) {
                        Button("Empty Bin", role: .destructive) { bin.empty() }
                    } message: {
                        Text("This can't be undone.")
                    }
            }
        }
        .errorAlert($error)
    }

    private func restore(_ item: BinItem) {
        let sent = bin.restore(item, session: session)
        Task { do { try await sent.value } catch { self.error = error.localizedDescription } }
    }
}
