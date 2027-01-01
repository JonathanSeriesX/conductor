import Combine
import SwiftUI
import Synchronization

/// One main window or tab among several. Each has a list, a selection and a toolbar of its own; what is asked of the
/// app as a whole (Find, the Go menu, an issue to write) is for the one in front.
@MainActor final class MainWindow {
    fileprivate(set) weak var window: NSWindow?
    private var becameKey: AnyCancellable?
    /// AppKit keeps the toolbars of one id alike, item by item and by index. With one id for every main window, an
    /// issue picked in one took Refresh out of the others, and the next change of a list crashed (CON-526).
    let toolbarID: String
    private let number: Int
    private nonisolated static let taken = Mutex<Set<Int>>([])

    init() {
        number = Self.taken.withLock { taken in
            let free = (1...).first { !taken.contains($0) }!
            taken.insert(free)
            return free
        }
        toolbarID = number == 1 ? "list" : "list-\(number)"
    }
    deinit { _ = Self.taken.withLock { $0.remove(number) } }

    static func isMain(_ window: NSWindow) -> Bool { window.identifier?.rawValue.hasPrefix("main") == true }

    /// The frontmost main window, the tab in front where it has tabs; a minimized one only when no other is open.
    static var front: NSWindow? {
        NSApp.windows.filter { isMain($0) && ($0.isVisible || $0.isMiniaturized) }
            .min { ($0.isMiniaturized ? 1 : 0, $0.orderedIndex) < ($1.isMiniaturized ? 1 : 0, $1.orderedIndex) }
    }

    /// Whether a request made of the app is this window's to answer. One with no window yet is just opening for it.
    var isFront: Bool { window == nil || Self.front == nil || window === Self.front }

    // MARK: The toolbar's look

    private var toolbar: NSKeyValueObservation?
    private var look: NSKeyValueObservation?

    /// Icon Only or Icon and Text, from a toolbar's context menu, for every main window and the next launch. AppKit
    /// keeps it alike for toolbars of one id; these have one each.
    private static var displayMode: NSToolbar.DisplayMode? {
        get {
            (UserDefaults.conductor.object(forKey: "toolbarDisplayMode") as? UInt).flatMap(NSToolbar.DisplayMode.init)
        }
        set { UserDefaults.conductor.set(newValue?.rawValue, forKey: "toolbarDisplayMode") }
    }

    fileprivate func moved(to window: NSWindow?) {
        guard window !== self.window || toolbar == nil else { return }
        self.window = window
        // A new window or tab goes on with the list of the one it is opened from, not the last one changed.
        becameKey = window.map {
            NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification, object: $0).sink {
                [weak self] _ in
                MainActor.assumeIsolated { if let list = self?.list { IssueWindows.session?.lastFilters = list } }
            }
        }
        toolbar = window?.observe(\.toolbar, options: .initial) { [weak self] _, _ in
            MainActor.assumeIsolated { self?.followToolbar() }
        }
    }

    private func followToolbar() {
        look = nil
        guard let bar = window?.toolbar else { return }
        if let mode = Self.displayMode { bar.displayMode = mode }
        // A turn later: SwiftUI gives a new toolbar its own look first, which is nobody's choice.
        DispatchQueue.main.async { [weak self, weak bar] in
            guard let self, let bar, bar === self.window?.toolbar else { return }
            if let mode = Self.displayMode, bar.displayMode != mode { bar.displayMode = mode }
            look = bar.observe(\.displayMode) { bar, _ in
                MainActor.assumeIsolated {
                    guard bar.displayMode != Self.displayMode else { return }
                    Self.displayMode = bar.displayMode
                    for w in NSApp.windows where Self.isMain(w) { w.toolbar?.displayMode = bar.displayMode }
                }
            }
        }
    }

    // MARK: The next launch

    /// The window's list and previewed issue.
    var list: ListFilters?
    var preview: IssueTarget?
    static let open = NSHashTable<MainWindow>.weakObjects()

    func opened() { Self.open.add(self) }
    func closed() { Self.open.remove(self) }

    /// What the next launch draws before the system hands a window its own state back. Of several windows it could not
    /// tell whose that is, and a window left without an issue came up with another's: only a lone one's is kept.
    static func keepForLaunch() {
        let all = open.allObjects
        let lone = all.count == 1 ? all[0] : nil
        Session.storedList = lone?.list.flatMap { try? JSONEncoder().encode($0) }
        IssueDetailStore.lastPreviewed = lone?.preview
    }

    // MARK: Tabs

    /// A main window in the front one's tabs, as the tab bar's + makes it: SwiftUI has the window there when the action
    /// returns, and the button (AppKit's) then puts it in the tabs.
    static func newTab(_ openWindow: OpenWindowAction) {
        showMain(openWindow)
        guard let host = front else { return }
        let before = Set(NSApp.windows)
        host.tryToPerform(#selector(NSResponder.newWindowForTab(_:)), with: nil)
        guard let tab = NSApp.windows.first(where: { isMain($0) && !before.contains($0) }) else { return }
        host.addTabbedWindow(tab, ordered: .above)
        tab.makeKeyAndOrderFront(nil)
    }

    /// The + of a board's, a New Issue's or a history's tab bar makes a window of nothing in particular: it goes again.
    struct Empty: View {
        @Environment(\.dismiss) private var dismiss
        var body: some View { Color.clear.onAppear { dismiss() } }
    }

    /// Tells a main window's view which window it is in.
    struct Reader: NSViewRepresentable {
        let main: MainWindow
        func makeNSView(context: Context) -> Probe { Probe() }
        func updateNSView(_ view: Probe, context: Context) {
            view.main = main
            main.moved(to: view.window)
        }
    }

    final class Probe: NSView {
        fileprivate weak var main: MainWindow?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            main?.moved(to: window)
        }
    }
}
