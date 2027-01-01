import AppKit
import CoreSpotlight
import UserNotifications

extension Account {
    /// A queued write needs the stable owner for the next launch and this sign-in's lifetime for cancellation.
    struct WriteOwner {
        let id: UUID
        let access: CacheAccess
    }
    var writeOwner: WriteOwner { WriteOwner(id: id, access: cacheAccess) }
}

/// Every write from the action that made it to Jira's answer, its turn in the queue and a wait for the rate limiter
/// included, whatever the account. Quit waits for them: it left those still queued unsent, without a word.
@MainActor final class OutgoingWrites {
    static let shared = OutgoingWrites()

    private struct Write {
        let names: [String]
        let owner: Account.WriteOwner?
        var cancel: () -> Void = {}
    }
    private var running: [Int: Write] = [:]
    private var sequence = 0
    /// The app is on its way out: text of a refused write goes to a draft on disk, not back to a page about to go.
    private(set) var quitting = false
    /// What Jira refused meanwhile, its alert going with the app.
    private var refusals: [Write] = []
    private let defaults: UserDefaults
    private static let key = "unsentWrites"

    init(defaults: UserDefaults = .conductor) { self.defaults = defaults }

    /// `names`: the issues written to, as the next launch names them if it comes to that. `end` it with the id.
    func begin(_ names: [String], owner: Account.WriteOwner?) -> Int {
        sequence += 1
        running[sequence] = Write(names: names, owner: owner)
        return sequence
    }

    func end(_ id: Int) { running[id] = nil }

    func track<T: Sendable>(
        _ names: [String], owner: Account.WriteOwner? = nil,
        _ op: @escaping @MainActor () async -> T
    ) -> Task<T, Never> {
        let id = begin(names, owner: owner)
        let task = Task {
            defer { end(id) }
            return await op()
        }
        running[id]?.cancel = { task.cancel() }
        return task
    }

    /// Every refusal comes through here, so here VoiceOver hears of it.
    func refused(_ names: [String], _ error: any Error, owner: Account.WriteOwner?) {
        Speech.failed(names.joined(separator: ", "), error)
        if quitting { refusals.append(Write(names: names, owner: owner)) }
    }

    func cancel(_ access: Account.CacheAccess) {
        for (id, write) in running where write.owner?.access === access {
            write.cancel()
            running[id] = nil
        }
    }

    /// Whether the app may go at once. If not, `reply` is called when every write has its answer, or after `limit`.
    /// Those left then are dropped as if Jira had refused them, which puts typed text in its draft. They are not sent
    /// at the next launch: Jira may have taken one whose answer was still out, and a comment would be there twice.
    func mayQuit(within limit: Duration = .seconds(5), reply: @escaping @MainActor () -> Void) -> Bool {
        guard !running.isEmpty else { return true }
        quitting = true
        note()  // now: a logout can end the app before the limit does
        var replied = false
        let once: @MainActor @Sendable () -> Void = {
            guard !replied else { return }
            replied = true
            reply()
        }
        // AppKit waits in a loop of its own. Called from inside a block of the main queue, that loop keeps the queue
        // still and no write ever lands: a timer runs even there.
        let last = Timer(timeInterval: TimeInterval(limit.components.seconds) + 2, repeats: false) { _ in
            MainActor.assumeIsolated(once)
        }
        RunLoop.main.add(last, forMode: .common)
        Task {
            await landed(within: limit)
            note()
            if !running.isEmpty {
                for write in running.values { write.cancel() }
                await landed(within: .seconds(1))
            }
            // What waited for the last answer runs before this returns: the box that clears a sent comment's draft, or
            // text going back into one.
            try? await Task.sleep(for: .milliseconds(20))
            once()
        }
        return false
    }

    /// Returns once every write has its answer, or after `limit`.
    func landed(within limit: Duration) async {
        let end = ContinuousClock.now + limit
        while !running.isEmpty, .now < end { try? await Task.sleep(for: .milliseconds(10)) }
    }

    private struct Unsent: Codable, Hashable {
        let accountID: UUID
        let name: String
    }

    private static func save(_ entries: [Unsent], defaults: UserDefaults) {
        if entries.isEmpty {
            defaults.removeObject(forKey: key)
        } else {
            defaults.set(try? JSONEncoder().encode(entries), forKey: key)
        }
    }

    /// The old array of display names cannot be attributed to an account.
    private static func load(_ defaults: UserDefaults) -> [Unsent] {
        guard let data = defaults.data(forKey: key) else { return [] }
        return (try? JSONDecoder().decode([Unsent].self, from: data)) ?? []
    }

    static func keepUnsent(for accounts: Set<UUID>, defaults: UserDefaults) {
        guard defaults.object(forKey: key) != nil else { return }
        let entries = load(defaults)
        let kept = entries.filter { accounts.contains($0.accountID) }
        if kept.isEmpty || kept.count != entries.count { save(kept, defaults: defaults) }
    }

    private func note() {
        var entries: [Unsent] = []
        var seen = Set<Unsent>()
        for write in refusals + running.sorted(by: { $0.key < $1.key }).map(\.value) {
            guard let owner = write.owner, !owner.access.isRemoved else { continue }
            for name in write.names where !name.isEmpty {
                let entry = Unsent(accountID: owner.id, name: name)
                if seen.insert(entry).inserted { entries.append(entry) }
            }
        }
        Self.save(entries, defaults: defaults)
    }

    /// What the last quit left unsent, once. Combine identical display names only after filtering by owner.
    func takeUnsent() -> String? {
        let entries = Self.load(defaults)
        guard !entries.isEmpty else { return nil }
        defaults.removeObject(forKey: Self.key)
        var seen = Set<String>()
        let names = entries.map(\.name).filter { seen.insert($0).inserted }
        let shown = names.count > 10 ? names.prefix(10) + ["…"] : names[...]
        return String(
            localized:
                "Some changes may not have reached Jira before Conductor quit. Check \(shown.joined(separator: ", ")).")
    }
}

final class QuitDelegate: NSObject, NSApplicationDelegate {
    /// Apple wants this set before the launch ends: a click on a notification may be what launched the app.
    func applicationWillFinishLaunching(_ notification: Notification) {
        UNUserNotificationCenter.current().delegate = Notifier.shared
        if #unavailable(macOS 26) {
            NotificationCenter.default.addObserver(
                self, selector: #selector(layOutForLink), name: NSApplication.didFinishRestoringWindowsNotification,
                object: nil)
        }
    }

    /// macOS 15 hands SwiftUI the link that launched the app as soon as the saved windows are back, before their first
    /// layout: it did not know yet that the main window takes links, and made a second one (CON-520).
    @MainActor @objc private func layOutForLink() {
        guard NSAppleEventManager.shared().currentAppleEvent?.eventID == AEEventID(kAEGetURL) else { return }
        for w in NSApp.windows where w.identifier?.rawValue.hasPrefix("main") == true { w.layoutIfNeeded() }
    }

    /// Not before: the link that launched the app is SwiftUI's, which brings the windows up with it.
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSAppleEventManager.shared().setEventHandler(
            self, andSelector: #selector(openLink), forEventClass: AEEventClass(kInternetEventClass),
            andEventID: AEEventID(kAEGetURL))
    }

    /// SwiftUI raises the main window to hand it a link, over the board or the issue the reader is in, and it then took
    /// the keyboard as the link's window closed (CON-508). Only with no main window up is the link SwiftUI's: it makes one.
    @MainActor @objc private func openLink(_ event: NSAppleEventDescriptor, reply: NSAppleEventDescriptor) {
        guard let url = event.paramDescriptor(forKeyword: keyDirectObject)?.stringValue.flatMap(URL.init(string:))
        else { return }
        if NSApp.windows.contains(where: { $0.identifier?.rawValue.hasPrefix("main") == true && $0.isVisible }),
            let session = IssueWindows.session
        {
            session.open(url: url)
        } else {
            NSApp.delegate?.application?(NSApp, open: [url])
        }
    }

    /// A Spotlight result. SwiftUI hands an activity without a `targetContentIdentifier` to no window, and Spotlight's has
    /// none: `onContinueUserActivity` never ran, and the app came to the front without the issue (CON-525).
    @MainActor func application(
        _ application: NSApplication, continue activity: NSUserActivity,
        restorationHandler: @escaping ([any NSUserActivityRestoring]) -> Void
    ) -> Bool {
        guard activity.activityType == CSSearchableItemActionType,
            let id = activity.userInfo?[CSSearchableItemActivityIdentifier] as? String,
            let session = IssueWindows.session
        else { return false }
        session.open(spotlightID: id)
        return true
    }

    /// ⌘Q, the Dock's Quit, a logout and a restart all ask here first.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        OutgoingWrites.shared.mayQuit { sender.reply(toApplicationShouldTerminate: true) }
            ? .terminateNow : .terminateLater
    }
}
