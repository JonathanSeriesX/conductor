import SwiftUI

/// The issue windows, by the issue each shows: a request raises the window there is rather than opening a second. They
/// are AppKit's own. A SwiftUI `WindowGroup` made one for every issue opened and tore it down as it closed, toolbar
/// and glass with it, 200 and 130 ms of the main thread. Here a closed window is kept, and the next issue goes into
/// it out of sight, so it comes up with its page in its first frame.
@MainActor enum IssueWindows {
    /// The windows are its own: another one's go with it (each unit test has one).
    static weak var session: Session? {
        didSet {
            _ = observeTyping
            if session !== oldValue { all = [] }
        }
    }
    /// Open windows and at most one spare, the oldest first.
    fileprivate static var all: [IssueWindowController] = []

    /// Only a hint for reading cached pages. AppKit still decides which windows reopen.
    static var lastTargets: [IssueTarget] {
        UserDefaults.conductor.data(forKey: "lastIssueWindows").flatMap {
            try? JSONDecoder().decode([IssueTarget].self, from: $0)
        } ?? []
    }

    /// `front` is not on screen yet, or not in front.
    fileprivate static func remember(front: IssueWindowController? = nil) {
        let open = all.filter { $0.isOpen && $0 !== front }.sorted { $0.window.orderedIndex < $1.window.orderedIndex }
        let targets = ([front].compactMap { $0 } + open).prefix(5).map(\.page.target)
        UserDefaults.conductor.set(try? JSONEncoder().encode(targets), forKey: "lastIssueWindows")
    }

    private static func controller(for target: IssueTarget) -> IssueWindowController? {
        all.first { $0.isOpen && $0.page.target == target }
    }

    static func window(for target: IssueTarget) -> NSWindow? { controller(for: target)?.window }

    static func resumeIfOpen(_ id: DraftID) -> Bool {
        guard let target = id.target, let controller = controller(for: target),
            !controller.page.store.gone, controller.page.store.issue?.fields.softArchived?.isArchived != true
        else { return false }
        if case .message(_, let root?) = id,
            controller.page.store.issue?.thread?.contains(where: { $0.id == root }) != true
        {
            return false
        }
        controller.page.store.draftJump = id
        open(target)
        return true
    }

    static func forget(account id: UUID) {
        preparing?.cancel()
        for controller in all where controller.page.target.accountID == id {
            controller.window.isRestorable = false
            if controller.isOpen { controller.window.close() }
            drop(controller)
        }
    }

    /// The windows on their way up: each waits for the one before it, so that the last one asked for ends in front.
    private(set) static var opening: Task<Void, Never>?

    /// Shows `target` in its window, or in a new one. `activate`: asked for from outside the app.
    static func open(_ target: IssueTarget, activate: Bool = false) {
        guard let session else { return }
        let shown = controller(for: target)
        let c = shown ?? spare(session)
        if shown == nil { c.show(target) }
        let closeCount = c.closeCount
        let readyBy = ContinuousClock.now + .milliseconds(150)
        opening = Task { [opening] in
            await opening?.value
            let current = {
                Self.session === session && c.isOpen && c.closeCount == closeCount && c.page.target == target
            }
            guard current() else { return }
            if !c.window.isVisible || c.window.alphaValue == 0 { await c.ready(until: readyBy) }
            guard current() else { return }
            c.comeForward(placing: shown == nil)
            if activate { NSApp.activate() }
            if shown == nil { session.announceWindow(target) }
            remember(front: c)
            keepSpare()
        }
    }

    /// Reuse the last closed window, or make one if all are open.
    fileprivate static func spare(_ session: Session) -> IssueWindowController {
        if let c = all.first(where: { !$0.isOpen }) { return c }
        let c = IssueWindowController(session, number: (1...).first { n in !all.contains { $0.number == n } }!)
        all.append(c)
        return c
    }

    // Edits delivered straight to a text view need not reset the system's input timer.
    // Preparing a window in the middle of those edits blocked the next key for 70 ms.
    private static var lastEdit = -Double.infinity
    private static let observeTyping = NotificationCenter.default.addObserver(
        forName: NSText.didChangeNotification, object: nil, queue: .main
    ) { _ in MainActor.assumeIsolated { lastEdit = CACurrentMediaTime() } }

    static var idleTime: TimeInterval {
        let any = CGEventType(rawValue: ~0)!  // kCGAnyInputEventType
        return min(
            CACurrentMediaTime() - lastEdit,
            CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: any))
    }

    private static var making: Task<Void, Never>?

    /// Has a window ready for the next issue. Making one takes the main thread some 200 ms, so it waits until the user
    /// has left keyboard, mouse and trackpad alone for two seconds.
    static func keepSpare() {
        guard making == nil, all.allSatisfy(\.isOpen) else { return }
        making = Task {
            defer { making = nil }
            while idleTime < 2 {
                try? await Task.sleep(for: .seconds(1))
            }
            // Its toolbar and glass, that is: a page to warm up with cost 500 ms when it was a long one.
            if let session, session.isSignedIn { spare(session).layOut() }
        }
    }

    private static var preparing: Task<Void, Never>?
    private static var lastPick: ContinuousClock.Instant?

    /// The issue the main window previews: its page is laid out in the spare window once the user has left the Mac
    /// alone for a second, so that opened from the list (↩, a double-click) it only has to come forward, 100 ms
    /// sooner. Laying it out takes the main thread 60 ms, hence the wait.
    static func prepare(_ target: IssueTarget?) {
        preparing?.cancel()
        guard let target else { return }
        let now = ContinuousClock.now
        let stepping = lastPick.map { now - $0 < .seconds(2) } ?? false
        lastPick = now
        preparing = Task {
            // While moving through the list, a pause between rows can look like idle time.
            // Wait for the selection to settle before laying out a second copy of the page.
            if stepping { try? await Task.sleep(for: .seconds(2)) }
            // For 20 s: its page is whole a moment after it is picked, and a draft typed meanwhile goes in too.
            for _ in 0..<80 {
                try? await Task.sleep(for: .milliseconds(250))
                guard !Task.isCancelled, controller(for: target) == nil else { return }
                if idleTime >= 1 {
                    _ = all.first { !$0.isOpen }?.prepare(target)
                }
            }
        }
    }

    /// The window's issue moves to another (a step along its trail). One that has a window already comes forward there
    /// instead, and this window closes.
    fileprivate static func move(_ c: IssueWindowController, to target: IssueTarget) {
        if let other = controller(for: target), other !== c {
            // Not inside the update that asks for it.
            DispatchQueue.main.async {
                other.window.makeKeyAndOrderFront(nil)
                c.window.close()
            }
            return
        }
        c.page.target = target
        c.window.invalidateRestorableState()
        remember(front: c)
    }

    /// A write refused after its window closed. The page's own alert would hang from that window, which AppKit brought
    /// back for it, transparent.
    static func report(_ message: String, title: String? = nil) {
        let alert = NSAlert()
        alert.messageText = title ?? String(localized: "Something went wrong")
        alert.informativeText = message
        if let front = NSApp.orderedWindows.first(where: {
            $0.isVisible && $0.alphaValue > 0 && $0.canBecomeMain && $0.sheetParent == nil
        }) {
            alert.beginSheetModal(for: front)
        } else {
            // Not from inside a block of the main queue, which would stand still until the answer.
            RunLoop.main.perform { MainActor.assumeIsolated { _ = alert.runModal() } }
        }
    }

    fileprivate static func drop(_ c: IssueWindowController) { all.removeAll { $0 === c } }

    /// Keep the last closed window ready for reuse. Even a paused page leaves AppKit a toolbar and
    /// a window to update on every app switch, so the cost must not grow with past windows.
    fileprivate static func keepOnlySpare(_ c: IssueWindowController) {
        all.removeAll { !$0.isOpen && $0 !== c }
    }

    /// ⌘W goes through the menu bar first, 40 ms before the window hears of it: its window is out of sight at the key.
    fileprivate static let closeKey: Any? = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { e in
        if e.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
            e.characters == "w" || e.charactersIgnoringModifiers == "w",
            let c = e.window?.delegate as? IssueWindowController, c.isOpen, e.window?.attachedSheet == nil
        {
            c.hide()
            CATransaction.flush()  // now, not with the frame after the menu bar's work
            // Still open a turn later: the key closed nothing.
            DispatchQueue.main.async { if c.isOpen { c.window.alphaValue = 1 } }
        }
        return e
    }
}

/// One issue window, for one issue after another.
@MainActor final class IssueWindowController: NSObject, NSWindowDelegate, NSWindowRestoration {
    /// What the window's page is drawn from.
    @MainActor @Observable final class Page {
        fileprivate(set) var target: IssueTarget
        /// A store of its own for every opening: nothing of the last issue (its page, a write still out, its error)
        /// reaches the next one's, and the page knows an opening from a step along the trail by it.
        fileprivate(set) var store = IssueDetailStore()
        /// What the page can do now, for the menu bar while the window is key (see `Session.keyIssue`).
        fileprivate(set) var actions: IssueActions?
        fileprivate init(_ target: IssueTarget) { self.target = target }
    }

    let page: Page
    let number: Int
    let window: NSWindow
    private(set) var isOpen = false
    fileprivate private(set) var closeCount = 0
    private let session: Session

    /// All that a page's first frame is made from, other than what it follows live.
    private struct Made: Equatable {
        let seed: PageSeed
        let draft: IssueDraft
        let folds: Set<String>
    }
    private func made(_ seed: PageSeed) -> Made {
        Made(seed: seed, draft: Drafts.shared[seed.target], folds: Folds.load(seed.target.accountID))
    }
    /// What the closed window's page was laid out from ahead of its opening (see `IssueWindows.prepare`).
    private var prepared: Made?

    /// On no issue yet.
    fileprivate init(_ session: Session, number: Int) {
        self.session = session
        self.number = number
        page = Page(IssueTarget(accountID: session.states.first?.id ?? UUID(), key: ""))
        // As SwiftUI made them: `defaultSize`, and the frame its window of this number had last.
        window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 980, height: 820),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered,
            defer: false)
        super.init()
        page.store.paused = true
        window.animationBehavior = .none  // See NoCloseFade.
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.restorationClass = Self.self
        // AppKit pictures a restorable window for the next launch, on a thread of its own: as one was ordered in, the
        // two waited for each other until the window server gave up, half a second, in one opening of five.
        window.disableSnapshotRestoration()
        window.collectionBehavior = [.primary, .fullScreenPrimary]
        window.tabbingIdentifier = "issue"
        window.identifier = NSUserInterfaceItemIdentifier("issue-AppWindow-\(number)")
        window.center()
        window.setFrameUsingName("issue-AppWindow-\(number)")
        window.setFrameAutosaveName("issue-AppWindow-\(number)")
        window.delegate = self
        _ = IssueWindows.closeKey
    }

    /// Lays out the page and the toolbar, made on the first call: a window restored at launch goes to AppKit without,
    /// or making them held up the main window's first frame.
    fileprivate func layOut() {
        if window.contentViewController == nil {
            let host = NSHostingController(
                rootView: IssueWindowRoot(page: page, session: session) { [weak self] in
                    if let self { IssueWindows.move(self, to: $0) }
                })
            host.sceneBridgingOptions = .all
            // The least size as constraints: SwiftUI measures the page for it on every pass, and with no sizing option it
            // takes the window's `contentMinSize` back to zero.
            host.sizingOptions = []
            NSLayoutConstraint.activate([
                host.view.widthAnchor.constraint(greaterThanOrEqualToConstant: 640),
                host.view.safeAreaLayoutGuide.heightAnchor.constraint(greaterThanOrEqualToConstant: Self.leastHeight),
            ])
            let frame = window.frame
            window.contentViewController = host  // takes the size of an empty page
            window.setFrame(frame, display: false)
        }
        window.layoutIfNeeded()
    }

    /// Lays `target`'s page out in the closed window from what is in memory, asking Jira for nothing, unless it is
    /// there as it would be made now. False when there is no such page yet, or no window with a toolbar for it.
    @discardableResult func prepare(_ target: IssueTarget) -> Bool {
        guard !isOpen, window.contentViewController != nil, let state = session.state(target.accountID),
            let seed = IssueDetailStore.recentSeed(target, writes: state.writes)
        else { return false }
        let made = made(seed)
        if page.target == target, prepared == made { return true }
        let store = IssueDetailStore(seed: seed)
        store.paused = true
        page.store = store
        page.target = target
        prepared = made
        layOut()
        LaunchProbe.mark("issue.prepared")
        return true
    }

    /// Puts `target` in the window, still out of sight.
    fileprivate func show(_ target: IssueTarget) {
        isOpen = true
        let seed = session.state(target.accountID).flatMap {
            IssueDetailStore.takeSeed(target, writes: $0.writes)
                ?? IssueDetailStore.recentSeed(target, writes: $0.writes)
        }
        // Laid out ahead, and nothing it was made from has changed since (the page, a draft, a folded card): as it is.
        if let prepared, page.target == target, prepared == seed.map(made) {
            page.store.paused = false
            page.store.shown += 1
            LaunchProbe.mark("issue.asPrepared")
        } else {
            let store = IssueDetailStore(seed: seed)
            if page.target == target { store.content = page.store.content }
            page.store = store
            page.target = target
        }
        prepared = nil
        window.isRestorable = true
        window.invalidateRestorableState()
        layOut()
        window.makeFirstResponder(nil)
    }

    /// Give the cached page a few frames from the time it was requested. A burst shares that time while waiting
    /// its turn to come forward, and a page that needs Jira can finish loading in its visible window.
    fileprivate func ready(until deadline: ContinuousClock.Instant) async {
        while page.store.displayed != page.target, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    fileprivate func comeForward(placing: Bool) {
        if placing {
            place()
            commit()
            window.alphaValue = 1  // see `hide`
        }
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
        LaunchProbe.mark("issue.shown")
    }

    /// The new page to the window server before the window: shown first, it had the last page for a frame.
    private func commit() {
        window.layoutIfNeeded()
        window.displayIfNeeded()
        CATransaction.flush()
    }

    /// Offsets the window from the one opened before it, as document windows do: it comes back where it closed, which
    /// could be exactly on another (CON-260).
    private func place() {
        let others = IssueWindows.all.filter { $0 !== self && $0.window.isVisible }.map(\.window)
        let covered = { others.first { WindowFit.covers($0.frame, [self.window.frame]) } }
        // From the window it would cover, else the frontmost, until it covers none. Bounded: at the screen's
        // edge the cascade starts over and can come back to a covered spot.
        var from = covered() ?? others.min(by: { $0.orderedIndex < $1.orderedIndex })
        for _ in others {
            guard let f = from?.frame else { break }
            window.setFrameTopLeftPoint(window.cascadeTopLeft(from: NSPoint(x: f.minX, y: f.maxY)))
            from = covered()
        }
        fit()
    }

    /// The page's, below the toolbar and the tabs.
    private static let leastHeight: CGFloat = 480

    /// Clear of the Dock, also after a cascade step (CON-306), other than where the user puts it.
    private func fit() {
        guard !window.inLiveResize, !window.styleMask.contains(.fullScreen),
            let visible = (window.screen ?? NSScreen.main)?.visibleFrame
        else { return }
        // As layout has it (see `layOut`): fitted lower, the two undid each other until the app crashed (CON-659).
        let bars = window.contentView.map { $0.safeAreaInsets.top + $0.safeAreaInsets.bottom } ?? 0
        let frame = WindowFit.fitted(window.frame, in: visible, minHeight: Self.leastHeight + bars)
        if frame != window.frame { window.setFrame(frame, display: true) }
    }

    /// Come back to, a window left open says how old things are now.
    func windowDidBecomeKey(_ notification: Notification) {
        page.store.shown += 1
        session.keyIssue = page
    }

    func windowDidResignKey(_ notification: Notification) { if session.keyIssue === page { session.keyIssue = nil } }

    func windowDidResize(_ notification: Notification) { if isOpen { fit() } }

    /// Out of sight at once, for a window on its way out: closed, it left the screen only with the main window's next
    /// frame, 120 ms after ⌘W. Not one in tabs or full screen, whose place another window takes.
    fileprivate func hide() {
        guard !window.styleMask.contains(.fullScreen), (window.tabbedWindows?.count ?? 0) <= 1 else { return }
        window.alphaValue = 0
    }

    func windowWillClose(_ notification: Notification) {
        LaunchProbe.mark("issue.closing")
        hide()
        isOpen = false
        closeCount += 1
        // On Sequoia the spare window keeps its undo manager, even when it opens on another issue.
        window.undoManager?.removeAllActions()
        page.store.paused = true
        // A turn later, which a quit never reaches: AppKit closes the windows on the way out, and the next launch is to
        // bring them back and read their pages ahead.
        DispatchQueue.main.async { [self] in
            guard !isOpen else { return }
            window.isRestorable = false
            IssueWindows.remember()
        }
        // Not worth taking back out of its screen or tabs. (Not `tabGroup`: asked for, AppKit makes one, 30 ms.)
        if window.styleMask.contains(.fullScreen) || (window.tabbedWindows?.count ?? 0) > 1 {
            IssueWindows.drop(self)
        } else {
            IssueWindows.keepOnlySpare(self)
        }
    }

    // MARK: Restoration

    func window(_ window: NSWindow, willEncodeRestorableState state: NSCoder) {
        state.encode((try? JSONEncoder().encode(page.target)) as NSData?, forKey: "issue")
    }

    /// AppKit gives the window its frame, order and keyboard back; it only needs its issue. Its page is read behind
    /// the launch (see `IssueDetailStore.prepare`), and until it is there, half a second at most, the window is
    /// transparent: it stood blank. AppKit shows no window, the main one either, before it has this one.
    static func restoreWindow(
        withIdentifier identifier: NSUserInterfaceItemIdentifier, state: NSCoder,
        completionHandler: @escaping (NSWindow?, (any Error)?) -> Void
    ) {
        guard let session = IssueWindows.session,
            let data = state.decodeObject(of: NSData.self, forKey: "issue"),
            let target = try? JSONDecoder().decode(IssueTarget.self, from: data as Data),
            Keychain.isLocked || session.accounts.contains(where: { $0.id == target.accountID })
        else { return completionHandler(nil, nil) }
        let c = IssueWindows.spare(session)
        c.isOpen = true  // a link to the same issue finds it
        c.page.target = target
        c.window.alphaValue = 0
        let closeCount = c.closeCount
        completionHandler(c.window, nil)
        Task {
            for _ in 0..<50 where IssueDetailStore.isSeeding(target) { try? await Task.sleep(for: .milliseconds(10)) }
            guard c.isOpen, c.closeCount == closeCount else { return }
            if c.page.target == target {
                c.show(target)
                c.commit()
                session.announceWindow(target)
            }
            c.window.alphaValue = 1
        }
    }
}

/// A kept page has no visible controls to dim when the app loses focus. Follow the window again
/// as soon as the page is shown, including when a link opens behind another app.
struct KeptPageAppearance: ViewModifier {
    let store: IssueDetailStore

    func body(content: Content) -> some View {
        let paused = store.paused
        content
            .transformEnvironment(\.controlActiveState) { if paused { $0 = .inactive } }
            .transformEnvironment(\.appearsActive) { if paused { $0 = false } }
    }
}

private struct IssueWindowRoot: View {
    let page: IssueWindowController.Page
    let session: Session
    let move: @MainActor @Sendable (IssueTarget) -> Void

    var body: some View {
        IssueWindow(target: Binding(get: { page.target }, set: move), store: page.store)
            .safeAreaInset(edge: .bottom, spacing: 0) { QuotaBanners { $0 == page.target.accountID } }
            .interfaceZoom()
            .background(MenuActions(page: page)).environment(session)
            .modifier(KeptPageAppearance(store: page.store))
    }
}

/// Hands the page's actions to the menu bar. A view of its own, as `IssueKeyMonitor` is.
private struct MenuActions: View {
    let page: IssueWindowController.Page
    @FocusedValue(\.issueActions) private var issue

    var body: some View { Color.clear.onChange(of: issue, initial: true) { page.actions = issue } }
}
