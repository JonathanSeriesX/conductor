import SwiftUI
import XCTest

@testable import Conductor

@MainActor final class MainWindowTests: XCTestCase {
    private var windows: [NSWindow] = []
    private let defaults = ["lastList", "lastPreviewed", "toolbarDisplayMode"]

    override func tearDown() async throws {
        windows.forEach { $0.close() }
        windows = []
        defaults.forEach(UserDefaults.conductor.removeObject)
    }

    /// A window as SwiftUI names a main one, in front of the others, with a toolbar of its own.
    private func show(_ main: MainWindow) -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 300, height: 200), styleMask: [.titled], backing: .buffered,
            defer: false)
        window.isReleasedWhenClosed = false
        window.identifier = .init("main-test-\(windows.count)")
        window.contentView = NSHostingView(rootView: Color.clear.background(MainWindow.Reader(main: main)))
        window.toolbar = NSToolbar(identifier: main.toolbarID)
        window.orderFrontRegardless()
        windows.append(window)
        return window
    }

    /// CON-526: AppKit keeps toolbars of one id alike, and crashed once two windows' lists or issues differed.
    func testEveryMainWindowHasAToolbarOfItsOwn() {
        let first = MainWindow()
        var second: MainWindow? = MainWindow()
        let freed = second?.toolbarID
        XCTAssertNotEqual(first.toolbarID, freed)
        second = nil
        XCTAssertEqual(MainWindow().toolbarID, freed, "a closed window's toolbar id is taken again")
    }

    /// Each window answered a request made of the app: ⌘N opened as many New Issue windows as there were main ones.
    func testOnlyTheFrontWindowAnswersARequest() async {
        let (a, b) = (MainWindow(), MainWindow())
        let first = show(a)
        let second = show(b)
        await waitFor { a.window === first && b.window === second }
        XCTAssertEqual([a.isFront, b.isFront], [false, true])
        first.orderFrontRegardless()
        XCTAssertEqual([a.isFront, b.isFront], [true, false])
        XCTAssertTrue(MainWindow().isFront, "a window just opening for the request")
    }

    func testAToolbarsLookIsSharedAndKeptForNewWindows() async throws {
        let (a, b, c) = (MainWindow(), MainWindow(), MainWindow())
        let first = show(a)
        let second = show(b)
        await waitFor { a.window === first && b.window === second }
        try await Task.sleep(for: .milliseconds(50))
        first.toolbar?.displayMode = .iconAndLabel
        XCTAssertEqual(second.toolbar?.displayMode, .iconAndLabel)
        let third = show(c)
        await waitFor("the new window kept its own look") { third.toolbar?.displayMode == .iconAndLabel }
        second.toolbar?.displayMode = .iconOnly
        XCTAssertEqual([first, third].map { $0.toolbar?.displayMode }, [.iconOnly, .iconOnly])
    }

    /// Of several windows the next launch cannot tell whose list and issue it kept.
    func testTheNextLaunchOpensOnALoneWindowsList() {
        let (a, b) = (MainWindow(), MainWindow())
        let target = IssueTarget(accountID: UUID(), key: "QA-1")
        MainWindow.open.removeAllObjects()  // other tests' windows
        a.opened()
        (a.list, a.preview) = (ListFilters(project: "A"), target)
        func kept() throws -> ListFilters? {
            MainWindow.keepForLaunch()
            return try Session.storedList.map { try JSONDecoder().decode(ListFilters.self, from: $0) }
        }
        XCTAssertEqual(try kept(), a.list)
        b.opened()
        (b.list, b.preview) = (ListFilters(project: "B"), nil)
        XCTAssertNil(try kept())
        XCTAssertNil(IssueDetailStore.lastPreviewed)
        b.closed()
        XCTAssertEqual(try kept(), a.list)
        XCTAssertEqual(IssueDetailStore.lastPreviewed, target)
        a.closed()
        XCTAssertNil(try kept())
    }

    /// CON-588: a command that changed while the View menu was open took Enter Full Screen out of it.
    func testAnOpenMenuSetAnewKeepsTheSystemsCommands() throws {
        let sidebar = #selector(NSSplitViewController.toggleSidebar(_:))
        let menu = try XCTUnwrap(
            NSApp.mainMenu?.items.compactMap(\.submenu).first { $0.items.contains { $0.action == sidebar } })
        // As AppKit adds them when the menu opens, which it does not in the test host.
        let tabBar = NSMenuItem(
            title: "Show Tab Bar", action: #selector(NSWindow.toggleTabBar(_:)), keyEquivalent: "")
        let fullScreen = NSMenuItem(
            title: "Enter Full Screen", action: #selector(NSWindow.toggleFullScreen(_:)), keyEquivalent: "")
        menu.insertItem(tabBar, at: 0)
        menu.addItem(fullScreen)
        defer { for item in [tabBar, fullScreen] where item.menu === menu { menu.removeItem(item) } }
        let before = menu.items

        // As SwiftUI sets its own commands, in the mode an open menu runs in.
        let appKit = Bundle(for: NSMenuItem.self)
        nonisolated(unsafe) let (open, commands) = (menu, before.filter { Bundle(for: type(of: $0)) != appKit })
        RunLoop.main.perform(inModes: [.eventTracking]) { MainActor.assumeIsolated { open.items = commands } }
        RunLoop.main.run(mode: .eventTracking, before: .now + 1)
        XCTAssertEqual(menu.items, before)

        let shown = menu.items.filter { !$0.isHidden }
        XCTAssertEqual(shown.first, tabBar)
        XCTAssertEqual(shown.last, fullScreen)
        XCTAssertFalse(shown.contains { $0.title.isEmpty && !$0.isSeparatorItem }, "an empty row")
        XCTAssertFalse(zip(shown, shown.dropFirst()).contains { $0.isSeparatorItem && $1.isSeparatorItem })
    }

    /// CON-470: a shortcut two menu items share runs whichever AppKit finds first.
    func testEveryMenuShortcutHasOneCommand() throws {
        func items(_ menu: NSMenu) -> [NSMenuItem] {
            menu.items.flatMap { [$0] + ($0.submenu.map(items) ?? []) }
        }
        var commands: [String: [String]] = [:]
        for item in items(try XCTUnwrap(NSApp.mainMenu)) where !item.keyEquivalent.isEmpty && !item.isHidden {
            // An uppercase key is the same as one with Shift.
            let key = item.keyEquivalent
            let shifted = key != key.lowercased()
            let modifiers = item.keyEquivalentModifierMask.union(shifted ? .shift : [])
            let marks = [
                (NSEvent.ModifierFlags.control, "⌃"), (.option, "⌥"), (.shift, "⇧"), (.command, "⌘"),
                (.function, "fn"),
            ].filter { modifiers.contains($0.0) }.map(\.1).joined()
            commands[marks + key.uppercased(), default: []].append(item.title)
        }
        XCTAssertEqual(commands.filter { $0.value.count > 1 }, [:])
        for (key, title) in [
            "⌘N": "New Issue…", "⌥⌘N": "New Window", "⌘T": "New Tab", "⌘D": "Clone Issue…", "⇧⌘N": "Create Subtask…",
        ] {
            XCTAssertEqual(commands[key], [NSLocalizedString(title, comment: "")], key)
        }
    }
}
