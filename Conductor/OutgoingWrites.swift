import AppKit

/// Every write from the action that made it to Jira's answer, its turn in the queue and a wait for the rate limiter
/// included, whatever the account. Quit waits for them: it left those still queued unsent, without a word.
@MainActor final class OutgoingWrites {
    static let shared = OutgoingWrites()

    private struct Write {
        let names: [String]
        let access: Account.CacheAccess?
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

    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    /// `names`: the issues written to, as the next launch names them if it comes to that. `end` it with the id.
    func begin(_ names: [String], access: Account.CacheAccess? = nil) -> Int {
        sequence += 1
        running[sequence] = Write(names: names, access: access)
        return sequence
    }

    func end(_ id: Int) { running[id] = nil }

    func track<T: Sendable>(
        _ names: [String], access: Account.CacheAccess? = nil,
        _ op: @escaping @MainActor () async -> T
    ) -> Task<T, Never> {
        let id = begin(names, access: access)
        let task = Task {
            defer { end(id) }
            return await op()
        }
        running[id]?.cancel = { task.cancel() }
        return task
    }

    func refused(_ names: [String], access: Account.CacheAccess? = nil) {
        if quitting { refusals.append(Write(names: names, access: access)) }
    }

    func cancel(_ access: Account.CacheAccess) {
        for (id, write) in running where write.access === access {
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

    private func note() {
        var names: [String] = []
        for write in refusals + running.sorted(by: { $0.key < $1.key }).map(\.value)
        where write.access?.isRemoved != true {
            for name in write.names where !name.isEmpty && !names.contains(name) { names.append(name) }
        }
        if names.isEmpty { defaults.removeObject(forKey: Self.key) } else { defaults.set(names, forKey: Self.key) }
    }

    /// What the last quit left unsent, once: nil when it left nothing.
    func takeUnsent() -> String? {
        guard let names = defaults.stringArray(forKey: Self.key), !names.isEmpty else { return nil }
        defaults.removeObject(forKey: Self.key)
        let shown = names.count > 10 ? names.prefix(10) + ["…"] : names[...]
        return String(
            localized:
                "Some changes may not have reached Jira before Conductor quit. Check \(shown.joined(separator: ", ")).")
    }
}

/// ⌘Q, the Dock's Quit, a logout and a restart all ask here first.
final class QuitDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        OutgoingWrites.shared.mayQuit { sender.reply(toApplicationShouldTerminate: true) }
            ? .terminateNow : .terminateLater
    }
}
