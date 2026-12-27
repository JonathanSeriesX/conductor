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
        UNUserNotificationCenter.current().delegate = self
        NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { _ in
            Task { @MainActor in Notifier.shared.clearBadge() }
        }
        task?.cancel()
        task = Task { [weak self] in
            while !Task.isCancelled {
                await self?.poll()
                let minutes = UserDefaults.standard.integer(forKey: "pollMinutes")
                try? await Task.sleep(for: .seconds(max(1, minutes == 0 ? 3 : minutes) * 60))
            }
        }
    }

    private var enabled: Bool { UserDefaults.standard.object(forKey: "notificationsEnabled") as? Bool ?? true }

    private func poll() async {
        guard enabled, let session, session.isSignedIn else { return }
        let granted =
            (try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]))
            ?? false
        guard granted else { return }
        // While one site was answering, another may have signed out or changed credentials.
        for id in session.accounts.map(\.id) {
            guard let account = session.accounts.first(where: { $0.id == id }) else { continue }
            await poll(account, at: Date(), deliver: notify)
        }
    }

    /// The same ID can sign back in or move to another server. Drop the old user and any replies still in flight.
    func reset(_ id: UUID, signedInAt date: Date? = nil) {
        windows[id] = date.map(PollWindow.init)
    }

    func poll(_ account: Account, at now: Date, deliver: (Notice) -> Void) async {
        guard !Task.isCancelled else { return }
        guard let window = windows[account.id] else {
            // First pass only seeds the clock; nothing from before launch is news.
            reset(account.id, signedInAt: now)
            return
        }
        func current() -> Bool { !Task.isCancelled && windows[account.id] === window }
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
            if complete { window.readThrough[scan] = now }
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
        UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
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

    private static func reminderID(_ url: URL) -> String { "remind|" + url.absoluteString }

    /// One reminder per issue: setting another replaces it. Clicking the banner opens the issue.
    static func remind(_ url: URL, key: String, summary: String, at date: Date) async throws {
        let center = UNUserNotificationCenter.current()
        guard try await center.requestAuthorization(options: [.alert, .sound]) else {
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
        content.userInfo = ["url": url.absoluteString]
        let when = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute], from: date)
        try await center.add(
            UNNotificationRequest(
                identifier: reminderID(url), content: content,
                trigger: UNCalendarNotificationTrigger(dateMatching: when, repeats: false)))
    }

    static func reminder(for url: URL) async -> Date? {
        let pending = await UNUserNotificationCenter.current().pendingNotificationRequests()
        return (pending.first { $0.identifier == reminderID(url) }?.trigger as? UNCalendarNotificationTrigger)?
            .nextTriggerDate()
    }

    static func cancelReminder(for url: URL) {
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [reminderID(url)])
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
                if let session = Notifier.shared.session,
                    let account = session.accounts.first(where: { $0.id == id }),
                    JiraClient(account: account).browseURL(key) == url
                {
                    session.open(IssueTarget(accountID: id, key: key))
                }
            }
        } else {
            await MainActor.run { Notifier.shared.session?.open(url: url) }
        }
    }
}
