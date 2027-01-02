import AppKit
import UserNotifications

/// Polls every account for things worth a banner: assignments to you, status changes and new
/// comments on issues you're involved in. Jira Cloud has no push feed, so this is the honest option.
@MainActor
final class Notifier: NSObject, UNUserNotificationCenterDelegate {
    static let shared = Notifier()
    private weak var session: Session?
    private var task: Task<Void, Never>?
    private enum Scan: String, CaseIterable {
        case assignee, status, comment
    }

    private final class PollWindow {
        let started: Date
        var lastPoll: Date?
        var me: JiraUser?
        /// A failed scan keeps its cutoff while other scans can advance.
        var readThrough: [Scan: Date] = [:]

        init(started: Date) { self.started = started }
    }

    private struct EventID: Hashable {
        let site: URL
        let issue: String
        let scan: Scan
        let event: String
    }

    struct Notice: Equatable {
        let title: String
        let body: String
        let target: IssueTarget
        let url: URL
    }

    private var windows: [UUID: PollWindow] = [:]
    private var announced: Set<EventID> = []
    private var unread = 0

    func start(_ session: Session) {
        guard self.session !== session else { return }
        self.session = session
        NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { _ in
            Task { @MainActor in
                Notifier.shared.clearBadge()
                await Notifier.shared.poll(returning: true)
            }
        }
        task?.cancel()
        task = Task { [weak self] in
            while !Task.isCancelled {
                await self?.poll()
                try? await Task.sleep(for: .seconds(60))
            }
        }
    }

    /// Whether macOS shows the app's notifications; the first time, it asks the user.
    var authorize: () async throws -> Bool = {
        try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge])
    }

    private var enabled: Bool { UserDefaults.conductor.object(forKey: "notificationsEnabled") as? Bool ?? true }

    #if APP_STORE
        static let appStore = true
    #else
        static let appStore = false
    #endif

    static func minutes(
        _ account: Account, setting: Int, background: Bool = false, appStore: Bool = Notifier.appStore
    ) -> Int {
        if setting != 0 { return max(1, setting) }
        guard account.oauth != nil else { return 3 }
        if background, !appStore { return 10 }
        return 5
    }

    func due(_ account: Account, at now: Date, setting: Int, background: Bool, returning: Bool) -> Bool {
        if returning && account.oauth == nil || Quota.shared.holds(account.id) { return false }
        guard let last = windows[account.id]?.lastPoll else { return true }
        let minutes = Self.minutes(account, setting: setting, background: background)
        return now.timeIntervalSince(last) >= Double(minutes) * 60
    }

    func poll(returning: Bool = false) async {
        guard enabled else { return skip() }
        guard let session, session.isSignedIn else { return }
        let setting = UserDefaults.conductor.integer(forKey: "pollMinutes")
        func due(_ account: Account) -> Bool {
            self.due(account, at: Date(), setting: setting, background: !NSApp.isActive, returning: returning)
        }
        guard session.accounts.contains(where: due) else { return }
        do {
            guard try await authorize() else { return skip() }
        } catch {
            // Off in System Settings comes as an error of its own; any other says nothing.
            return (error as? UNError)?.code == .notificationsNotAllowed ? skip() : ()
        }
        // While one site was answering, another may have signed out or changed credentials.
        for id in session.accounts.map(\.id) {
            guard let account = session.accounts.first(where: { $0.id == id }), due(account) else { continue }
            await poll(account, at: Date(), deliver: notify)
        }
    }

    /// What happens while notifications are off, here or in System Settings, is no news once they are back on.
    private func skip() {
        for id in windows.keys { reset(id, signedInAt: Date()) }
    }

    /// The same ID can sign back in or move to another server. Drop the old user and any replies still in flight.
    func reset(_ id: UUID, signedInAt date: Date? = nil) {
        windows[id] = date.map(PollWindow.init)
    }

    /// An add can still be in flight when sign-out enumerates notifications. Finish it first, and
    /// hold additions from a new sign-in until the old one's requests are gone.
    private static var writing: Task<Void, Error>?
    @discardableResult private static func write(_ operation: @escaping @MainActor () async throws -> Void)
        -> Task<Void, Error>
    {
        let task = Task { [writing] in
            _ = await writing?.result
            try await operation()
        }
        writing = task
        return task
    }

    static func belongs(_ request: UNNotificationRequest, to account: Account) -> Bool {
        let info = request.content.userInfo
        if let id = info["accountID"] as? String { return UUID(uuidString: id) == account.id }
        // Older reminders only identify the site. They cannot safely outlive either login on that site.
        guard let raw = info["url"] as? String, let url = URL(string: raw) else { return false }
        return JiraClient(account: account).browseURL(url.lastPathComponent) == url
    }

    func forget(_ account: Account) {
        reset(account.id)
        if session?.accounts.contains(where: { $0.site == account.site }) != true {
            announced = announced.filter { $0.site != account.site }
        }
        guard !ConductorApp.hostingTests else { return }
        let cleanup = Self.write {
            let center = UNUserNotificationCenter.current()
            let pending = await center.pendingNotificationRequests()
            let ids = pending.filter { Self.belongs($0, to: account) }.map(\.identifier)
            center.removePendingNotificationRequests(withIdentifiers: ids)
            let delivered = await center.deliveredNotifications()
            let shown = delivered.map(\.request).filter { Self.belongs($0, to: account) }.map(\.identifier)
            center.removeDeliveredNotifications(withIdentifiers: shown)
        }
        _ = OutgoingWrites.shared.track([]) { _ = await cleanup.result }
    }

    func poll(_ account: Account, at now: Date, deliver: (Notice) -> Void) async {
        guard !Task.isCancelled else { return }
        guard let window = windows[account.id] else {
            // First pass only seeds the clock; nothing from before launch is news.
            reset(account.id, signedInAt: now)
            windows[account.id]?.lastPoll = now
            return
        }
        window.lastPoll = now
        func current() -> Bool {
            !Task.isCancelled && windows[account.id] === window && !Quota.shared.holds(account.id)
        }
        let client = JiraClient(account: account)
        if window.me == nil {
            if let cached = session?.state(account.id)?.me, !account.isServer || cached.serverKey != nil {
                window.me = cached
            } else {
                window.me = try? await client.myself()
            }
        }
        guard let me = window.me, current() else { return }
        let involved = "(assignee = currentUser() OR reporter = currentUser() OR watcher = currentUser())"
        var histories: [String: [ChangeGroup]] = [:]
        for scan in Scan.allCases {
            // Cloud search can index a change after we pass its timestamp. Read the last minute again.
            let since = min(
                now, max(window.started, (window.readThrough[scan] ?? window.started).addingTimeInterval(-60)))
            let dates = since...now
            let minutes = max(1, Int(now.timeIntervalSince(since) / 60) + 1)
            // Data Center's CHANGED AFTER can omit the first partial minute. Filter the extra history by date below.
            let historyMinutes = account.isServer ? minutes + 1 : minutes
            let condition =
                switch scan {
                case .assignee: "assignee CHANGED TO currentUser() AFTER -\(historyMinutes)m"
                case .status: "\(involved) AND status CHANGED AFTER -\(historyMinutes)m"
                case .comment: "\(involved) AND updated >= -\(minutes)m"
                }
            let fields = "summary,status,issuetype" + (scan == .comment ? ",comment" : "")
            var token: String?
            var complete = true
            repeat {
                guard current() else { return }
                guard
                    let page = try? await client.search(
                        jql: "\(condition) ORDER BY updated DESC", nextPageToken: token, fields: fields)
                else {
                    complete = false
                    break
                }
                for issue in page.issues {
                    guard current() else { return }
                    func send(_ event: String, title: String, body: String) {
                        guard current() else { return }
                        let id = EventID(site: account.site, issue: issue.id, scan: scan, event: event)
                        guard announced.insert(id).inserted else { return }
                        deliver(
                            Notice(
                                title: title, body: body, target: IssueTarget(accountID: account.id, key: issue.key),
                                url: client.browseURL(issue.key)))
                    }
                    do {
                        if scan == .comment {
                            let comments =
                                if issue.hasAllComments {
                                    issue.fields.comment?.comments ?? []
                                } else {
                                    try await client.recentComments(issue.key, since: since)
                                }
                            for c in comments where dates.contains(c.created) && c.author?.accountId != me.accountId {
                                let author = c.author?.displayName ?? String(localized: "Someone")
                                let text = c.body.plainText.replacingOccurrences(of: "\n", with: " ")
                                send(
                                    c.id, title: String(localized: "\(author) commented on \(issue.key)"),
                                    body: String(text.prefix(140)))
                            }
                        } else {
                            let history: [ChangeGroup]
                            if let existing = histories[issue.id] {
                                history = existing
                            } else {
                                history = try await client.changelog(issue.key)
                                histories[issue.id] = history
                            }
                            for change in history
                            where dates.contains(change.created) && change.author?.accountId != me.accountId {
                                for item in change.items where item.field.lowercased() == scan.rawValue {
                                    if scan == .assignee,
                                        item.to == (me.serverKey ?? me.accountId) || item.to == me.accountId
                                    {
                                        send(
                                            change.id, title: String(localized: "\(issue.key) is assigned to you"),
                                            body: issue.fields.summary)
                                    } else if scan == .status, let status = item.toString {
                                        send(
                                            change.id, title: String(localized: "\(issue.key) is now \(status)"),
                                            body: issue.fields.summary)
                                    }
                                }
                            }
                        }
                    } catch {
                        complete = false
                    }
                }
                token = page.nextPageToken
            } while token != nil && !Task.isCancelled
            if complete, current() { window.readThrough[scan] = now }
        }
    }

    private func notify(_ notice: Notice) {
        let content = UNMutableNotificationContent()
        content.title = notice.title
        content.body = notice.body
        content.sound = .default
        content.userInfo = [
            "url": notice.url.absoluteString, "accountID": notice.target.accountID.uuidString,
            "issueKey": notice.target.key,
        ]
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        Self.write { try await UNUserNotificationCenter.current().add(request) }
        if !NSApp.isActive {
            unread += 1
            NSApp.dockTile.badgeLabel = "\(unread)"
        }
    }

    private func clearBadge() {
        unread = 0
        NSApp.dockTile.badgeLabel = nil
    }

    // MARK: Reminders

    static func reminderID(_ account: Account, key: String) -> String { "remind|\(account.id)|\(key)" }
    private static func legacyID(_ account: Account, key: String) -> String {
        "remind|" + JiraClient(account: account).browseURL(key).absoluteString
    }

    /// One reminder per issue: setting another replaces it. Clicking the banner opens the issue.
    static func remind(_ account: Account, key: String, summary: String, at date: Date) async throws {
        guard !account.cacheAccess.isRemoved else { throw CancellationError() }
        let center = UNUserNotificationCenter.current()
        let allowed: Bool
        do {
            allowed = try await center.requestAuthorization(options: [.alert, .sound])
        } catch UNError.notificationsNotAllowed { allowed = false }  // turned off, macOS throws (CON-515)
        guard allowed else {
            throw CocoaError(
                .userCancelled,
                userInfo: [
                    NSLocalizedDescriptionKey: String(
                        localized:
                            "Notifications are off for Conductor. Turn them on in System Settings › Notifications.")
                ])
        }
        let content = UNMutableNotificationContent()
        content.title = String(localized: "Reminder: \(key)")
        content.body = summary
        content.sound = .default
        content.userInfo = [
            "url": JiraClient(account: account).browseURL(key).absoluteString,
            "accountID": account.id.uuidString, "issueKey": key,
        ]
        let when = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute], from: date)
        let request = UNNotificationRequest(
            identifier: reminderID(account, key: key), content: content,
            trigger: UNCalendarNotificationTrigger(dateMatching: when, repeats: false))
        try await write {
            guard !account.cacheAccess.isRemoved else { throw CancellationError() }
            try await center.add(request)
            center.removePendingNotificationRequests(withIdentifiers: [legacyID(account, key: key)])
        }.value
    }

    static func reminder(for account: Account, key: String) async -> Date? {
        _ = await writing?.result
        guard !account.cacheAccess.isRemoved else { return nil }
        let ids = [reminderID(account, key: key), legacyID(account, key: key)]
        let pending = await UNUserNotificationCenter.current().pendingNotificationRequests()
        return (pending.first { ids.contains($0.identifier) }?.trigger as? UNCalendarNotificationTrigger)?
            .nextTriggerDate()
    }

    static func cancelReminder(for account: Account, key: String) {
        write {
            guard !account.cacheAccess.isRemoved else { return }
            let ids = [reminderID(account, key: key), legacyID(account, key: key)]
            UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: ids)
        }
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .sound]
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse
    ) async {
        let info = response.notification.request.content.userInfo
        guard let raw = info["url"] as? String, let url = URL(string: raw) else { return }
        if let raw = info["accountID"] as? String, let id = UUID(uuidString: raw), let key = info["issueKey"] as? String
        {
            await MainActor.run {
                if let session = IssueWindows.session,
                    let account = session.accounts.first(where: { $0.id == id }),
                    JiraClient(account: account).browseURL(key) == url
                {
                    session.open(IssueTarget(accountID: id, key: key))
                }
            }
        } else {
            await MainActor.run { IssueWindows.session?.open(url: url) }
        }
    }
}
