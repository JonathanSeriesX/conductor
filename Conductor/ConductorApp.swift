import SwiftUI
import Synchronization

extension UserDefaults {
    // Every test host gets a fresh domain, including concurrent runs of the same bundle.
    // Choose it before Session or a background snapshot writer first touches preferences.
    static let conductorDomain = ConductorApp.hostingTests ? "ConductorTests.\(UUID())" : Bundle.main.bundleIdentifier!

    nonisolated(unsafe) static let conductor: UserDefaults = {
        guard ConductorApp.hostingTests else { return .standard }
        atexit { UserDefaults.standard.removePersistentDomain(forName: UserDefaults.conductorDomain) }
        return UserDefaults(suiteName: conductorDomain)!
    }()
}

struct BoardTarget: Hashable, Codable {
    let accountID: UUID
    let projectKey: String
}

@main
struct ConductorApp: App {
    @NSApplicationDelegateAdaptor(QuitDelegate.self) private var quitDelegate
    @State private var session = Session()

    /// Hides every separator that would follow another visible one, or open or close `menu`, there and in its submenus.
    private static func hideDoubledSeparators(in menu: NSMenu) {
        var afterSeparator = true  // one at the top goes too
        var last: NSMenuItem?
        for item in menu.items {
            if item.isSeparatorItem {
                if item.isHidden != afterSeparator { item.isHidden = afterSeparator }
                if !afterSeparator { last = item }
                afterSeparator = true
            } else if !item.isHidden {
                afterSeparator = false
                last = nil
            }
            if let sub = item.submenu { hideDoubledSeparators(in: sub) }
        }
        if let last, !last.isHidden { last.isHidden = true }
    }

    /// What AppKit added to each menu of the menu bar as it opened (Enter Full Screen, the tab items), by place, and
    /// how many items SwiftUI has there.
    private static var systemItems: [ObjectIdentifier: (commands: Int, added: [(at: Int, item: NSMenuItem)])] = [:]
    private static var restoring = false

    /// SwiftUI sets a menu's whole list anew when one of its commands changes, in an open menu too. AppKit's items were
    /// gone from it until the next opening, a blank row stood at the end of View, and Hide Sidebar read "Show"
    /// (CON-588). With the last of SwiftUI's in place, the list is set once more with AppKit's where they were, which
    /// also gives the open menu its right height. False while a list is being set.
    /// ponytail: counts on SwiftUI having as many items there as before. True of Edit, View and Window, the menus with
    /// AppKit's items; one whose commands come and go would need the end of the new list told some other way.
    private static func keepSystemItems(in menu: NSMenu, added i: Int) -> Bool {
        guard !restoring else { return false }
        guard menu.supermenu === NSApp.mainMenu, i < menu.numberOfItems, let item = menu.item(at: i) else {
            return true
        }
        func isSystem(_ item: NSMenuItem) -> Bool { Bundle(for: type(of: item)) == Bundle(for: NSMenuItem.self) }
        let id = ObjectIdentifier(menu)
        if isSystem(item) {
            let added = menu.items.enumerated().filter { isSystem($0.element) }.map {
                (at: $0.offset, item: $0.element)
            }
            systemItems[id] = (menu.numberOfItems - added.count, added)
        } else if RunLoop.main.currentMode == .eventTracking, let (commands, added) = systemItems[id],
            added.allSatisfy({ $0.item.menu == nil })
        {
            guard menu.numberOfItems >= commands else { return false }
            var items = menu.items
            // Not the windows: AppKit lists them again itself.
            for (at, item) in added where !(item.target is NSWindow) { items.insert(item, at: min(at, items.count)) }
            restoring = true
            menu.items = items
            restoring = false
            menu.update()
        }
        return true
    }

    // The test host has no Keychain accounts, but shares the installed app's saved window state.
    nonisolated static let hostingTests =
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil

    init() {
        LaunchProbe.install()
        JiraClient.dropHTTPCache()
        // Windows come back after ⌘Q whatever the system-wide "Close windows when quitting" setting says.
        if Self.hostingTests {
            UserDefaults.standard.register(defaults: ["ApplePersistenceIgnoreState": true])
        } else {
            AppZoom.setInitialZoom(in: .conductor, domain: UserDefaults.conductorDomain)
            UserDefaults.standard.set(true, forKey: "NSQuitAlwaysKeepsWindows")
        }
        LaunchProbe.once("defaults.set")
        // The account caches decode on other threads while SwiftUI sets itself up.
        Session.prepare()
        LaunchProbe.once("prepare.done")
        // Build the issue page's nested body type and View conformances while SwiftUI starts up.
        Task.detached(priority: .userInitiated) { IssueDetailView.warmPage() }
        MenuClickThrough.install()
        ToolbarRepaint.install()
        PopoverFocusReturn.install()
        Shortcuts.guardTyping()
        BinUndo.install()
        AttachmentOpener.installQuickLookCopy()
        // SwiftUI draws a separator at both edges of every command group and merges none with its neighbours' or
        // AppKit's, so each group boundary showed two lines, an empty group one at a menu's end, and AppKit's own tab items bring theirs. Hidden as a menu
        // begins tracking, before its submenus show; a hidden item leaves the accessibility tree too.
        NotificationCenter.default.addObserver(
            forName: NSMenu.didBeginTrackingNotification, object: nil, queue: .main
        ) { _ in MainActor.assumeIsolated { if let m = NSApp.mainMenu { Self.hideDoubledSeparators(in: m) } } }
        // The Window menu's window list and the tab commands are AppKit's, added as the menu opens, after tracking
        // began: a menu that gains an item is gone over again (hiding an item changes it, adds none, so this ends).
        NotificationCenter.default.addObserver(forName: NSMenu.didAddItemNotification, object: nil, queue: .main) {
            nonisolated(unsafe) let menu = $0.object as? NSMenu  // on the main queue; NSMenu is not Sendable
            let i = $0.userInfo?["NSMenuItemIndex"] as? Int
            MainActor.assumeIsolated {
                guard let menu, menu.supermenu != nil, let i, Self.keepSystemItems(in: menu, added: i) else { return }
                Self.hideDoubledSeparators(in: menu)
            }
        }
        _ = Self.probe
        LaunchProbe.once("installs.done")
    }

    var body: some Scene {
        WindowGroup(id: "main") {
            RootView()
                .environment(session)
                .task {
                    await session.restore()
                    Notifier.shared.start(session)
                }
                // Sidebar (200) and list (420) at their narrowest still leave the preview a readable width.
                .frame(minWidth: 1100, minHeight: 560)
        }
        .windowToolbarStyle(.unified)
        // Always present a window at launch, even when restored state has none (e.g. after a test-host run);
        // signed out, the small sign-in window takes its place.
        .defaultLaunchBehavior(session.needsSignIn ? .suppressed : .presented)
        .defaultSize(width: 1400, height: 820)
        .handlesExternalEvents(matching: ["*"])
        .commands {
            CommandGroup(replacing: .help) {
                Link("Privacy Policy", destination: URL(string: "https://conductor.evgenii.org/privacy")!)
            }
            SidebarCommands()
            ToolbarCommands()
            AppCommands(session: session)
        }

        WindowGroup("Board", id: "board", for: BoardTarget.self) { $target in
            if let target {
                BoardView(target: target).environment(session)
            } else {
                MainWindow.Empty()
            }
        }
        .defaultSize(width: 1400, height: 820)

        // A window of its own, not a sheet: the list and other issues stay usable while an issue is written.
        WindowGroup("New Issue", id: "create", for: CreateRequest.self) { $request in
            if let request {
                CreateIssueView(request: request, session: session).environment(session).interfaceZoom(fit: true)
            } else {
                MainWindow.Empty()
            }
        }
        .windowResizability(.contentSize)
        .defaultPosition(.center)

        // An issue's History tab, read-only, beside its page.
        WindowGroup("History", id: "history", for: IssueTarget.self) { $target in
            if let t = target {
                HistoryView(target: t).environment(session).interfaceZoom()
            } else {
                MainWindow.Empty()
            }
        }
        .defaultSize(width: 600, height: 480)

        // Deleted comments, attachments, links, work logs, parents, filters and status changes, with a way back.
        Window("Bin", id: "bin") {
            BinView().environment(session).interfaceZoom()
        }
        .defaultSize(width: 560, height: 420)
        // The Window menu's "Bin" is the app's own, beside "Issues"; SwiftUI's would be a second.
        .commandsRemoved()

        // Signed out: a card of its own, the size of the form, with the traffic lights and no title bar.
        Window("Conductor", id: "login") {
            LoginView().environment(session).interfaceZoom(fit: true)
        }
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentSize)
        .defaultPosition(.center)
        .restorationBehavior(.disabled)
        .defaultLaunchBehavior(session.needsSignIn && !Self.hostingTests ? .presented : .suppressed)
        // Not in the Window menu: SwiftUI listed the sign-in card there as "Conductor", a second main window.
        .commandsRemoved()

        // Settings › Add Account… opens a separate window so it stays in front of Settings (CON-272).
        // Add or Cancel closes it without touching the main window.
        Window("Add Account", id: "addAccount") {
            LoginView(isSheet: true).environment(session).interfaceZoom(fit: true)
        }
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentSize)
        .defaultPosition(.center)
        .restorationBehavior(.disabled)
        .commandsRemoved()

        Settings {
            SettingsView().environment(session).interfaceZoom(fit: true)
        }
    }
}

/// Where an issue or New Issue window may lie: inside its screen's visible frame, clear of the menu bar and the Dock,
/// whose part of the screen takes no clicks for the window (CON-306: Create under the Dock did nothing). Frames are
/// AppKit's, y up.
enum WindowFit {
    /// `frame` inside `visible`: below the menu bar; above the Dock by shrinking, keeping the top, down to `minHeight`,
    /// then by moving up. Taller than `visible`, the title bar stays reachable rather than the bottom; wider, the left
    /// edge with the window's buttons.
    static func fitted(_ frame: CGRect, in visible: CGRect, minHeight: CGFloat) -> CGRect {
        guard !visible.isEmpty else { return frame }
        var r = frame
        if r.maxX > visible.maxX { r.origin.x = visible.maxX - r.width }
        if r.minX < visible.minX { r.origin.x = visible.minX }
        if r.maxY > visible.maxY { r.origin.y = visible.maxY - r.height }
        if r.minY < visible.minY {
            let height = max(r.maxY - visible.minY, min(minHeight, r.height))
            r = CGRect(x: r.minX, y: r.maxY - height, width: r.width, height: height)
            if r.minY < visible.minY { r.origin.y = visible.minY }
        }
        if r.maxY > visible.maxY { r.origin.y = visible.maxY - r.height }
        return r
    }

    /// Whether a window at `frame` lies on one of `others`: their top-left corners within 2 pt.
    static func covers(_ frame: CGRect, _ others: [CGRect]) -> Bool {
        others.contains { abs($0.minX - frame.minX) < 2 && abs($0.maxY - frame.maxY) < 2 }
    }

    /// `frame`, fitted, stepped right and down by `step` off the windows it would lie on, as document windows cascade.
    /// A step that would leave `visible` starts over at its top left. Bounded: every spot may be taken.
    static func cascaded(
        _ frame: CGRect, from others: [CGRect], in visible: CGRect, step: CGFloat, minHeight: CGFloat
    ) -> CGRect {
        var r = fitted(frame, in: visible, minHeight: minHeight)
        for _ in 0...others.count + 1 {
            guard covers(r, others) else { break }
            var next = r.offsetBy(dx: step, dy: -step)
            if next.maxX > visible.maxX || next.minY < visible.minY {
                next.origin = CGPoint(x: visible.minX, y: visible.maxY - next.height)
            }
            r = fitted(next, in: visible, minHeight: minHeight)
        }
        return r
    }
}

/// Keeps a New Issue window on the screen's free area (`WindowFit`) when it opens and whenever it is resized other than
/// by the user: it grew downwards, under the Dock, after a clone filled it (CON-306). Moved, not shrunk: it is as tall
/// as its content. And cascaded off the other New Issue windows: SwiftUI opened every one of a ⌘N burst at the same
/// spot. A window the user moves stays there.
struct ScreenFit: NSViewRepresentable {
    func makeNSView(context: Context) -> Probe { Probe() }
    func updateNSView(_ view: Probe, context: Context) {}

    final class Probe: NSView {
        private var observer: (any NSObjectProtocol)?
        private weak var placed: NSWindow?

        override func viewDidMoveToWindow() {
            if let observer { NotificationCenter.default.removeObserver(observer) }
            observer = nil
            guard let window else { return }
            observer = NotificationCenter.default.addObserver(
                forName: NSWindow.didResizeNotification, object: window, queue: .main
            ) { [weak self] _ in MainActor.assumeIsolated { self?.fit(placing: false) } }
            guard placed !== window else { return }
            placed = window
            fit(placing: true)
            // Again after SwiftUI's own placement, later in this pass.
            DispatchQueue.main.async { [weak self] in self?.fit(placing: true) }
        }

        private func fit(placing: Bool) {
            guard let window, !window.inLiveResize, !window.styleMask.contains(.fullScreen),
                let visible = (window.screen ?? NSScreen.main)?.visibleFrame
            else { return }
            let frame: CGRect
            if placing {
                let others = NSApp.windows.filter {
                    $0 !== window && $0.isVisible && $0.identifier?.rawValue.hasPrefix("create") == true
                }
                let titleBar = window.frame.height - window.contentLayoutRect.height
                frame = WindowFit.cascaded(
                    window.frame, from: others.map(\.frame), in: visible, step: titleBar > 0 ? titleBar : 28,
                    minHeight: window.frame.height)
            } else {
                frame = WindowFit.fitted(window.frame, in: visible, minHeight: window.frame.height)
            }
            if frame != window.frame { window.setFrame(frame, display: true) }
        }
    }
}

/// Sidebar, the one list and a preview of the selected issue. Double-click opens an issue in a window of its own.
struct RootView: View {
    #if DEBUG
        @MainActor static var debugHooksRan = false
    #endif
    @Environment(Session.self) private var session
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismissWindow) private var dismissWindow
    @Environment(\.openSettings) private var openSettings
    @SceneStorage("filters") private var storedFilters = ""
    /// The previewed issue, so it comes back with the window after ⌘Q.
    @SceneStorage("selection") private var storedSelection = ""
    /// The window's first pass has its list, its rows and its issue: what the system stored for the window comes only
    /// once that pass is laid out, and stood behind a frame of the default list. In the defaults, which run once a
    /// window: from an `init`, every pass of the scene made this view a new one and ran the whole window again.
    @State private var filters = opening(IssueWindows.session) ?? ListFilters()
    @State private var main = MainWindow()
    @FocusState private var sidebarFocused: Bool
    @State private var listStore = openingStore()
    /// The list's selected rows. One opens its issue, several share a ticket preview.
    @State private var selection = openingSelection()
    @State private var folder: LocalFolder?
    @State private var outbox = OutboxSelection()
    private var showingFolder: Bool { folder != nil }
    @State private var draftSelection: DraftID?
    @State private var draftSearch = ""
    private var previewed: IssueTarget? { selection.count == 1 ? selection.first : nil }
    /// Each list's selection as the window left it, by the list (see `list`): back on a list, the window is as it
    /// was there (see `Returning`).
    @State private var left: [ListFilters: Set<IssueTarget>] = [:]
    /// The list of `f`, whatever is searched in it and in whichever order.
    private static func list(_ f: ListFilters) -> ListFilters {
        var f = f
        (f.text, f.sort) = ("", ListFilters.Sort())
        return f
    }
    /// The list toolbar's title item, measured: the list column is never narrower than its toolbar.
    @State private var listTitleWidth: CGFloat = 0
    @AppStorage(AppZoom.key, store: .conductor) private var zoom = 100
    @State private var splitScale: CGFloat = 1
    @State private var compactSearchWidth: CGFloat?
    private var toolbarBackground: Visibility {
        guard #available(macOS 26, *), !showingFolder, previewed != nil, compactSearchWidth != nil else {
            return .automatic
        }
        return .hidden
    }
    @State private var restored = false
    /// An issue has been previewed in this window, by the user or by the restore: from then on the stored
    /// selection is only written. SceneStorage echoes a value written seconds earlier as a change of its own, and
    /// acting on that put an older issue back under the arrows, and SwiftUI then merged the table's next moves
    /// into it ("2 Issues Selected" after ⌘R and ↓).
    @State private var previewedOnce = false

    private var currentProject: (Project, AccountState)? {
        guard !showingFolder, let id = filters.account, let st = session.state(id), let key = filters.project,
            let p = st.projects.first(where: { $0.key == key })
        else { return nil }
        return (p, st)
    }

    var body: some View {
        Group {
            let _ = LaunchProbe.tick("root.body")
            if session.isRestoring {
                ZStack {
                    Backdrop()
                    if let id = filters.account, let account = session.accounts.first(where: { $0.id == id }) {
                        AccountConnection(account: account)
                    } else {
                        ProgressView()
                    }
                }
            } else if !session.needsSignIn {
                let factor = min(AppZoom.scale(zoom), splitScale)
                let minimum = AppZoom.listWidth(title: showingFolder ? 0 : listTitleWidth, scale: factor)
                NavigationSplitView {
                    SidebarView(filters: $filters, focused: $sidebarFocused, folder: $folder)
                        .safeAreaPadding(.top, AppZoom.toolbarExtra(factor) / factor)
                        .interfaceZoom(factor)
                        .navigationSplitViewColumnWidth(min: 200 * factor, ideal: 240 * factor)
                } content: {
                    IssueListView(
                        filters: $filters, selection: $selection, titleWidth: $listTitleWidth, store: listStore,
                        sidebarFocused: $sidebarFocused,
                        compactSearchWidth: showingFolder || previewed == nil ? nil : compactSearchWidth,
                        main: main,
                        folder: folder.map {
                            FolderList(
                                kind: $0, folder: $folder, draft: $draftSelection, search: $draftSearch, outbox: outbox)
                        }
                    )
                    .id(ObjectIdentifier(listStore))
                    .interfaceZoom(factor)
                    // No narrower than 420: below that keys wrap and pills clip. Half a 1100-wide window
                    // on a 13" MacBook Air, after the sidebar. And never narrower than its toolbar: the
                    // title truncates only past `AppZoom.titleLimit`, so a long "sorted by" (German) would
                    // otherwise push the toolbar past the column and its divider off the split. Only here:
                    // the modifier is ignored deeper down.
                    // ponytail: 150 stands for the three buttons and the toolbar's insets; remeasure if they change.
                    .background(ZoomDividers(scale: factor, minimum: minimum))
                    .navigationSplitViewColumnWidth(min: minimum, ideal: max(minimum, 460 * factor))
                } detail: {
                    if folder == .outbox {
                        SettledMinimum {
                            OutboxDetail(selection: outbox) { item in
                                guard let id = Outbox.shared.edit(item) else { return }
                                folder = .drafts
                                draftSelection = IssueWindows.resumeIfOpen(id) ? nil : id
                                if case .create(let draft, _) = item.content {
                                    openWindow(id: "create", value: draft.request)
                                }
                            }.interfaceZoom(factor)
                        }
                    } else if folder == .drafts {
                        SettledMinimum {
                            DraftDetail(selection: $draftSelection).interfaceZoom(factor)
                        }
                    } else if let sel = previewed, filters.account == sel.accountID,
                        session.state(sel.accountID) == nil, session.keepsAccount(sel.accountID)
                    {
                        // The list already offers Retry for this account. Keep the saved selection visible beside it.
                        ContentUnavailableView {
                            Label {
                                Text(verbatim: sel.key)
                            } icon: {
                                Image(systemName: "doc.text")
                            }
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity).background(Backdrop())
                        .interfaceZoom(factor)
                        .focusedSceneValue(\.issueActions, nil)
                    } else if let sel = previewed {
                        // Nil-safe: SwiftUI reads the binding once more after Escape emptied the selection.
                        SettledMinimum {
                            IssueWindow(
                                target: Binding(
                                    get: { previewed ?? sel }, set: { if previewed != nil { selection = [$0] } }),
                                embedded: true
                            )
                            .environment(listStore)
                            .interfaceZoom(factor)
                        }
                        .onGeometryChange(for: CGFloat?.self) { proxy in
                            AppZoom.compactSearchWidth(preview: proxy.size.width, scale: factor)
                        } action: {
                            compactSearchWidth = $0
                        }
                    } else {
                        Group {
                            if selection.isEmpty {
                                ContentUnavailableView("No Issue Selected", systemImage: "doc.text")
                            } else {
                                SelectedIssuesView(selection: $selection, store: listStore)
                            }
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity).background(Backdrop())
                        .interfaceZoom(factor)
                        // Said, not left to the page's going: after a launch that brought the selection back, the
                        // menu bar and the single keys kept the page's actions and wrote to an issue no longer shown.
                        .focusedSceneValue(\.issueActions, nil)
                        // Without items of its own the column has no toolbar section, and the list's
                        // New Issue and Save Filter drift over here. Not customizable, like the issue page's:
                        // SwiftUI crashed applying saved customizations while the two swapped in one pass.
                        .toolbar {
                            // Where the issue page's Refresh sits, so it stays put as an issue is picked or let go.
                            ToolbarItem {
                                Button {
                                    listStore.requestRefresh()
                                } label: {
                                    Label("Refresh List", systemImage: "arrow.clockwise")
                                }
                                .help("Refresh List (⌘R)")
                                .toolbarIcon(factor)
                            }
                            ToolbarItem { EmptyView() }.glassTitle()
                        }
                    }
                }
                // AppKit fades the whole preview when its automatic toolbar backdrop
                // retreats after search. The preview already draws its own ToolbarBand.
                .toolbarBackgroundVisibility(toolbarBackground, for: .windowToolbar)
                .focusedSceneValue(\.refreshCommand, showingFolder ? nil : .list(listStore, preview: previewed != nil))
                .background { if factor > 1 { ZoomResolution(scale: factor) } }
                // Scale all three columns together while leaving the preview at least 380 points
                // beside the 200-point sidebar and the 420-point list.
                .onGeometryChange(for: CGFloat.self) { [zoom, listTitleWidth] in
                    zoom > 100 ? AppZoom.splitScale(width: $0.size.width, title: listTitleWidth) : 1
                } action: {
                    splitScale = $0
                }
                .background(
                    IssueKeyMonitor { e, issue in
                        if !showingFolder, let t = listStore.travelling, let on = IssueListStore.keyWhileTravelling(e) {
                            return keyWhileTravelling(e, on, at: t)
                        }
                        // A held arrow just let go: the page's actions are a pass behind the selection, another issue's
                        // or none yet. The key comes again until they are the selected issue's, a second at most.
                        let selected = showingFolder ? draftSelection?.target : previewed
                        if Shortcuts.waits(e, shown: issue?.target, selected: selected) {
                            if ProcessInfo.processInfo.systemUptime - e.timestamp < 1 {
                                DispatchQueue.main.asyncAfter(deadline: .now() + 0.01) {
                                    NSApp.postEvent(e, atStart: true)
                                }
                            }
                            return nil
                        }
                        let issue = issue?.target == selected ? issue : nil
                        return escape(e, issue: issue).flatMap {
                            Shortcuts.handle($0, issue: issue, session: session, openWindow: openWindow)
                        }
                    }
                )
                .onChange(of: session.draftsRequested, initial: true) { _, on in
                    guard on, main.isFront else { return }
                    session.draftsRequested = false
                    folder = Drafts.shared.count > 0 ? .drafts : nil
                }
                .onChange(of: session.outboxRequested, initial: true) { _, id in
                    guard let id, main.isFront else { return }
                    session.outboxRequested = nil
                    guard Outbox.shared.items.contains(where: { $0.id == id }) else { return }
                    folder = .outbox
                    draftSearch = ""
                    outbox.id = id
                }
                .onChange(of: folder) {
                    Composer.handOverTyping()
                    listStore.draftRequest = nil
                    if folder != .drafts { draftSelection = nil }
                    if folder != .outbox { outbox.id = nil }
                    draftSearch = ""
                }
                .onChange(of: session.createIssueRequested) { _, on in
                    guard on, main.isFront else { return }
                    session.createIssueRequested = false
                    openWindow(
                        id: "create",
                        value: CreateRequest(accountID: currentProject?.1.id, projectKey: currentProject?.0.key))
                }
            } else {
                Backdrop()
            }
        }
        // macOS 27 pins a Siri button beside the caret of every text view; hiding just the button has no effect there,
        // so Writing Tools goes off for the whole window (it reaches sheets through the environment).
        .writingToolsBehavior(.disabled)
        .background(MainWindow.Reader(main: main))
        .modifier(FirstSignInWelcome(main: main))
        // Every URL lands in this window rather than opening another main window per link.
        .handlesExternalEvents(preferring: ["*"], allowing: ["*"])
        .onAppear {
            BinUndo.openBin = { openWindow(id: "bin") }
            main.opened()
            restoreOnce()
        }
        .onChange(of: session.states.map(\.id)) { old, current in
            let remaining = Set(current)
            if !remaining.isSuperset(of: old) {
                // A unified query can stay identical across sign-out. Neither its cached
                // pages nor its in-flight loads may keep the removed account visible.
                listStore.stopLoading()
                listStore = IssueListStore()
                selection = selection.filter { remaining.contains($0.accountID) }
            }
            restoreOnce()
        }
        .onChange(of: session.accounts.map(\.id)) { old, current in
            for id in Set(old).subtracting(current) {
                left = left.filter { !$0.key.includes(id) }
                guard filters.includes(id) else { continue }
                var next = filters.excluding(id) ?? session.filters(for: .assigned) ?? ListFilters()
                next.text = ""
                filters = next
                storedSelection = ""
                remember(next)
            }
        }
        .onChange(of: session.isRestoring) { restoreOnce() }
        .onChange(of: filters) { old, new in
            // Another list: the preview would otherwise show an issue that is not in it. A list the window has been
            // on comes back as it was left, as a tab does: its issue in the preview, the list and the issue's page
            // where they stood (see `Returning`). A search typed or cleared is not another list: the open issue
            // stays, so Escape clears the search first and the selection next. Nor is another order: the same
            // issues, the selected one going to its new place, as in Mail.
            if Self.list(old) != Self.list(new) {
                // Not the issue of a key search: found or not, it goes with the search (CON-268).
                left[Self.list(old)] = old.isKey ? [] : selection
                // Nor an issue since moved to a window of its own, or of an account signed out.
                let back = (left[Self.list(new)] ?? []).filter {
                    session.state($0.accountID) != nil && IssueWindows.window(for: $0) == nil
                }
                Returning.list = !back.isEmpty
                Returning.page = back.count == 1 && back != selection ? back.first : nil
                Returning.selection = !back.isEmpty && back != selection
                selection = back
            }
            remember(new)
        }
        // A turn later, which a quit never reaches: the next launch opens on this list only with the window still up.
        .onDisappear {
            DispatchQueue.main.async {
                main.closed()
                MainWindow.keepForLaunch()
            }
        }
        // The window's stored list can arrive after its first appearance, behind the launch default; the writes
        // above always match `filters`, so a value that differs is the system's and wins.
        .onChange(of: previewed) { _, new in
            if new != nil { previewedOnce = true }
            storedSelection =
                new.flatMap { try? JSONEncoder().encode($0) }.flatMap { String(data: $0, encoding: .utf8) } ?? ""
            // For the next launch, which builds this page early. Here, not on the preview's disappear: ⌘Q runs that.
            main.preview = new
            MainWindow.keepForLaunch()
        }
        // The system's value can arrive late, as the list's; only until something has been previewed here.
        .onChange(of: storedSelection) { if !previewedOnce { restoreSelection() } }
        .onChange(of: storedFilters) { _, new in
            if let data = new.data(using: .utf8), let f = try? JSONDecoder().decode(ListFilters.self, from: data),
                f != filters, f.account.map(session.keepsAccount) ?? true
            {
                filters = f
            }
        }
        .onChange(of: session.navigationRequest) { _, req in
            if let req, main.isFront {
                folder = nil
                filters = req
                session.navigationRequest = nil
            }
        }
        // Signed out of every account (at launch with a restored window, or after the last sign-out): the sign-in
        // card takes over and this window goes.
        .onChange(of: session.needsSignIn, initial: true) { _, needsSignIn in
            guard needsSignIn else { return }
            openWindow(id: "login")
            dismissWindow(id: "main")
        }
        .onOpenURL { session.open(url: $0) }
        #if DEBUG
            .task {
                // CONDUCTOR_OPEN=KEY opens that issue in the first account; CONDUCTOR_SHOW=create|board:KEY opens a sheet or window.
                let env = ProcessInfo.processInfo.environment
                // Once per process: a new main window after closing one must not replay the launch request.
                guard env["CONDUCTOR_OPEN"] != nil || env["CONDUCTOR_SHOW"] != nil, !Self.debugHooksRan else { return }
                Self.debugHooksRan = true
                while !session.isSignedIn { try? await Task.sleep(for: .milliseconds(200)) }
                try? await Task.sleep(for: .seconds(1))
                if let key = env["CONDUCTOR_OPEN"], let st = session.state(forKey: key) {
                    IssueWindows.open(IssueTarget(accountID: st.id, key: key))
                }
                if env["CONDUCTOR_SHOW"] == "create" { session.createIssueRequested = true }
                if env["CONDUCTOR_SHOW"] == "settings" { openSettings() }
                if env["CONDUCTOR_SHOW"] == "login" { openWindow(id: "login") }
                if let show = env["CONDUCTOR_SHOW"], show.hasPrefix("board:"), let st = session.states.first {
                    openWindow(id: "board", value: BoardTarget(accountID: st.id, projectKey: String(show.dropFirst(6))))
                }
            }
        #endif
    }

    /// Another key while ↓ or ↑ is held: the selection goes to the row reached first. Escape then does what it does,
    /// and a key that acts on the selection comes again after it.
    private func keyWhileTravelling(_ e: NSEvent, _ on: IssueListStore.Travel, at t: IssueTarget) -> NSEvent? {
        listStore.travelling = nil
        selection = [t]
        if on == .escape { return escape(e, issue: nil) }
        if on == .again { DispatchQueue.main.async { NSApp.postEvent(e, atStart: true) } }
        return nil
    }

    /// Escape steps back along the preview's trail, then empties the preview column, wherever the focus is, unless
    /// something nearer has a use for it: a field being edited cancels that edit, a search with text clears it, and
    /// a comment draft stays as it is. With nothing to do it is used up all the same: passed on, the toolbar twitches.
    private func escape(_ e: NSEvent, issue issueActions: IssueActions?) -> NSEvent? {
        guard e.keyCode == 53, e.modifierFlags.intersection(.deviceIndependentFlagsMask).isEmpty else { return e }
        if issueActions?.isEditing == true { return e }
        // A popover closes before the preview does.
        if NSApp.keyWindow !== e.window || e.window?.showsPopover == true { return e }
        if showingFolder {
            if let window = e.window, window.firstResponder is NSTextView {
                return window.escapeEditor { draftSearch = "" } ? nil : e
            }
            if !draftSearch.isEmpty {
                draftSearch = ""
            } else if folder == .outbox, outbox.id != nil, !Outbox.shared.items.isEmpty {
                outbox.id = nil
            } else if draftSelection != nil, Drafts.shared.count > 0 {
                draftSelection = nil
            } else {
                folder = nil
            }
            return nil
        }
        if let window = e.window, window.firstResponder is NSTextView {
            return window.escapeEditor { filters.text = "" } ? nil : e
        }
        // The ladder: a search with text clears before the selection does, wherever the keyboard is.
        if !filters.text.isEmpty {
            filters.text = ""
            return nil
        }
        if let back = issueActions?.back { back() } else { selection = [] }
        return nil
    }

    /// Puts the previewed issue back, one turn of the run loop later: the list restored in the same pass clears
    /// the selection (see onChange(of: filters)), and this has to land after that.
    private func restoreSelection() {
        guard let data = storedSelection.data(using: .utf8),
            let t = try? JSONDecoder().decode(IssueTarget.self, from: data), t != previewed,
            filters.includes(t.accountID), session.keepsAccount(t.accountID)
        else { return }
        let destination = filters
        DispatchQueue.main.async {
            if filters == destination, selection.isEmpty, session.keepsAccount(t.accountID) { selection = [t] }
        }
    }

    private func remember(_ f: ListFilters) {
        let data = try? JSONEncoder().encode(f)
        storedFilters = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
        main.list = f
        MainWindow.keepForLaunch()
        session.lastFilters = f
    }

    /// The list a window opens on, `stored` being the system's for it: one it restored keeps its list; one opened with
    /// ⇧⌘0 continues the last list, as a launch does the window's at quit; else the "Open at launch" list.
    static func opening(_ session: Session?, stored: String = "") -> ListFilters? {
        guard let session else { return nil }
        let kept = try? JSONDecoder().decode(ListFilters.self, from: Data(stored.utf8))
        let smart = UserDefaults.conductor.string(forKey: "defaultSource").flatMap(Smart.init) ?? .assigned
        return [kept, session.lastFilters].compactMap { $0 }
            .first { $0.account.map(session.keepsAccount) ?? true } ?? session.filters(for: smart)
    }

    private static func openingStore() -> IssueListStore {
        let store = IssueListStore()
        if let session = IssueWindows.session, session.navigationRequest == nil, let f = opening(session) {
            store.reopen(f, accounts: session.states)
        }
        return store
    }

    private static func openingSelection() -> Set<IssueTarget> {
        guard let session = IssueWindows.session, let t = session.launchPreview, session.state(t.accountID) != nil
        else { return [] }
        return [t]
    }

    /// Puts the window back on the list it showed, once the accounts are known.
    private func restoreOnce() {
        guard !session.isRestoring, !session.needsSignIn else { return }
        if !restored {
            let opening = Self.opening(session, stored: storedFilters)
            guard session.isSignedIn || opening != nil else { return }
            restored = true
            session.launchPreview = nil
            if let opening, opening != filters { filters = opening }
            remember(filters)
            if session.navigationRequest == nil { listStore.reopen(filters, accounts: session.states) }
            restoreSelection()
        }
        // Requests made before this window existed, e.g. from Spotlight or a notification after the window was closed.
        if let req = session.navigationRequest, main.isFront {
            filters = req
            session.navigationRequest = nil
        }
        // An account that signed out takes its list with it.
        if let id = filters.account, !session.keepsAccount(id), let f = session.filters(for: .assigned) { filters = f }
    }
}

// PROBES: a Release build that keeps the frame probe, for timing what ships (qa/QA-SPEC-PERF.md).
#if DEBUG || PROBES
    /// With CONDUCTOR_FRAMES set: once a second, how many display-link ticks the main thread answered late (over
    /// one and a half refreshes apart, a dropped frame) and the longest gap, on stderr. For scroll tests; the screen
    /// recorder counts the window server's drops too.
    @MainActor final class FrameProbe: NSObject {
        static let shared = FrameProbe()
        private var link: CADisplayLink?
        private var last: CFTimeInterval = 0
        private var n = 0, late = 0, worst: CFTimeInterval = 0, second: CFTimeInterval = 0
        func start() {
            link = NSScreen.screens[0].displayLink(target: self, selector: #selector(tick))
            link?.add(to: .main, forMode: .common)
            // Each key and click with its time, so a STALL line can be laid to the action that caused it.
            NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .leftMouseDown, .leftMouseUp]) { e in
                self.input(e.type == .keyDown ? "key \(e.keyCode)" : e.type == .leftMouseDown ? "down" : "up")
                return e
            }
        }
        /// An action that is no key or click (a link opened), for the same INPUT line.
        func input(_ what: String) {
            guard link != nil else { return }
            FileHandle.standardError.write(
                String(format: "INPUT %@ at %.3f\n", what, CACurrentMediaTime()).data(using: .utf8)!)
        }
        @objc private func tick(_ l: CADisplayLink) {
            let now = CACurrentMediaTime()
            if last > 0 {
                let dt = now - last
                n += 1
                // Late: a refresh missed, whatever the display's rate (12.5 ms at 120 Hz, 25 ms at 60 Hz).
                let missed = dt > 1.5 * l.duration
                if missed { late += 1 }
                worst = max(worst, dt)
                // A gap a person sees: when the main thread came back, and how long it was away.
                // LATE: a shorter one, for summing what an action cost.
                if missed {
                    FileHandle.standardError.write(
                        String(format: "%@ %dms at %.3f\n", dt > 0.05 ? "STALL" : "LATE", Int(dt * 1000), now)
                            .data(using: .utf8)!)
                }
            }
            last = now
            if now - second > 1 {
                FileHandle.standardError.write(
                    "FRAMES \(n) late \(late) worst \(Int(worst * 1000))ms\n".data(using: .utf8)!)
                n = 0
                late = 0
                worst = 0
                second = now
            }
        }
    }

    extension ConductorApp {
        static let probe: Void = {
            if ProcessInfo.processInfo.environment["CONDUCTOR_FRAMES"] != nil { FrameProbe.shared.start() }
        }()
    }
#else
    extension ConductorApp { static let probe: Void = () }
#endif

/// Has the runtime build `V`'s body type and that type's own View conformance, as SwiftUI's first use of `V` would.
@inline(never) nonisolated func warmViewType<V: View>(_: V.Type) {
    warmedTypes.withLock { $0.append(bodyOf(V.Body.self)) }
}
@inline(never) private nonisolated func bodyOf<B: View>(_: B.Type) -> Any.Type { B.Body.self }
private nonisolated let warmedTypes = Mutex<[Any.Type]>([])
